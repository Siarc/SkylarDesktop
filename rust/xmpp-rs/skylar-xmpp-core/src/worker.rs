//! The connection task: owns the stanza stream, runs commands from the
//! session handle, routes server traffic to the feature modules and turns it
//! into events.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use futures_util::{FutureExt, StreamExt};
use tokio::sync::{mpsc, oneshot};
use tokio_xmpp::jid::{BareJid, Jid};
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::chatstates::ChatState;
use tokio_xmpp::parsers::iq::Iq;
use tokio_xmpp::parsers::message::Message;
use tokio_xmpp::parsers::ns;
use tokio_xmpp::parsers::presence::{Presence, Type as PresenceType};
use tokio_xmpp::parsers::stream_error::{DefinedCondition, StreamError};
use tokio_xmpp::parsers::stream_features::StreamFeatures;
use tokio_xmpp::sasl::common::Secret as SaslSecret;
use tokio_xmpp::stanzastream::{Event, StanzaStage, StanzaState, StanzaStream, StreamEvent};
use tokio_xmpp::xmlstream::Timeouts;
use tokio_xmpp::Stanza;

use crate::backoff::Jitter;
use crate::carbons::{self, Carbon};
use crate::connection::{Connector, Dialer, Link, LinkEvent, Security};
use crate::health::{Health, HealthChange, ACK_LAG};
use crate::iq::{IqError, IqKind, IqResult, IqTracker, Own, DEFAULT_IQ_TIMEOUT};
use crate::mam::{self, MamPage};
use crate::message::{
    call_signal, chat_message, displayed_marker, handle_message, outgoing_chat, Context, Dedup, Source,
};
use crate::muc::{self, JoinResult, MucState};
use crate::outbox::{Outbox, OutboxEntry};
use crate::payload::{payload_message, PayloadOptions, PayloadRegistry};
use crate::presence::{handle_presence, own_presence, OwnPresence, PresenceShow};
use crate::roster::RosterState;
use crate::router::{default_router, is_from_account, Effects, OnlineInfo, Router};
use crate::{tls, XmppConfig, XmppEvent, XmppEventKind};

/// Outgoing and incoming stanza queue depth of the stanza stream.
const QUEUE_DEPTH: usize = 1024;
/// How often timeouts and the unstable signal are checked.
const TICK: Duration = Duration::from_millis(500);
/// "Reconnect now" while online first checks the link with a ping this short.
const PROBE_TIMEOUT: Duration = Duration::from_secs(5);

pub(crate) enum Command {
    Send { id: String, to: Jid, body: String },
    Payload { id: String, to: Jid, payload: Element, options: PayloadOptions },
    CallSignal { id: String, to: Jid, payload: String },
    ChatState { to: Jid, state: ChatState },
    Displayed { to: Jid, id: String },
    Iq {
        to: Option<Jid>,
        kind: IqKind,
        payload: Element,
        timeout: Option<Duration>,
        reply: oneshot::Sender<IqResult>,
    },
    /// A prebuilt chat message (corrections, retractions, replies,
    /// reactions), kept in the outbox when `outbox`.
    Outgoing { id: String, message: Message, outbox: bool },
    /// Our presence: show, status message, priority.
    SetPresence { show: PresenceShow, status: Option<String>, priority: i8 },
    /// A subscription stanza to a contact.
    Subscription { to: BareJid, kind: PresenceType },
    /// Directed presence to one contact: our current presence when
    /// `available`, else unavailable (used around blocking, XEP-0191).
    DirectedPresence { to: BareJid, available: bool },
    /// Re-send our presence to everyone.
    RefreshPresence,
    /// XEP-0352: the app is in the foreground (`true`) or background.
    ClientState(bool),
    /// We set our avatar: its XEP-0153 hash goes into our presence.
    AvatarHash(String),
    /// An archive query; the reply is the page with its messages.
    Mam {
        archive: Option<Jid>,
        query_id: String,
        query: Element,
        reply: oneshot::Sender<Result<MamPage, IqError>>,
    },
    RegisterPayload(String),
    UnregisterPayload(String),
    RestoreOutbox(Vec<OutboxEntry>),
    /// Join a room (or rejoin after a failed attempt); `reply` gets the
    /// outcome once our self-presence or an error arrives.
    Join {
        room: BareJid,
        nick: String,
        password: Option<String>,
        reply: Option<oneshot::Sender<JoinResult>>,
    },
    /// Leave a room; it is not rejoined.
    Leave { room: BareJid },
    /// Change our nick in a room.
    ChangeNick { room: BareJid, nick: String },
    /// `force` cuts the link without probing it first (tests).
    ReconnectNow { force: bool },
    /// Swap the secret used for later reconnects (tests: a password changed
    /// or a token revoked while online).
    #[cfg(test)]
    SetSecret(SaslSecret),
    Close,
}

/// State shared with the session handle.
#[derive(Default)]
pub(crate) struct Shared {
    pub outbox: Mutex<Vec<OutboxEntry>>,
    /// The roster, kept by `roster::RosterFeature`.
    pub roster: Mutex<RosterState>,
    /// The rooms we are in or joining (`muc.rs`).
    pub rooms: Mutex<MucState>,
}

/// The secret a session signs in with.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Secret {
    Password(String),
    /// SASL X-OAUTH2 only; never sent through PLAIN or SCRAM.
    Token(String),
}

/// Turns the config into the JID to sign in as (bare, or full when a
/// resource is set, so exactly that resource is bound) and the secret.
/// Errors are user-facing `ConnectFailed` texts.
pub(crate) fn login(config: &XmppConfig) -> Result<(Jid, Secret), String> {
    let bare = BareJid::new(&config.jid).map_err(|e| format!("Invalid account '{}': {e}", config.jid))?;
    let jid = match config.resource.as_deref() {
        None => Jid::from(bare),
        Some(resource) => Jid::from(
            bare.with_resource_str(resource)
                .map_err(|e| format!("Invalid resource '{resource}': {e}"))?,
        ),
    };
    let secret = match &config.token {
        Some(token) if token.is_empty() => return Err("The sign-in token is empty".into()),
        Some(token) => Secret::Token(token.clone()),
        None => Secret::Password(config.password.clone()),
    };
    Ok((jid, secret))
}

/// How the transport is secured, from the config.
pub(crate) fn security(config: &XmppConfig) -> Result<Security, String> {
    let pins = tls::parse_pins(&config.tls_pins)?;
    match (config.allow_plaintext, config.direct_tls) {
        (true, true) => Err("allow_plaintext and direct_tls cannot both be set".into()),
        (true, false) if !pins.is_empty() => Err("Certificate pins need TLS, but allow_plaintext is set".into()),
        (true, false) => Ok(Security::Plaintext),
        (false, direct) => {
            let config = tls::client_config(&pins, direct)?;
            Ok(if direct {
                Security::DirectTls(config)
            } else {
                Security::StartTls(config)
            })
        }
    }
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or_default()
}

/// Reports from stanza-token watchers and probes.
enum Tracked {
    Acked { id: String, outboxed: bool },
    Failed { id: String, outboxed: bool },
    ProbeFailed,
    /// The reply to a feature's own IQ request.
    FeatureReply { feature: usize, tag: u32, result: IqResult },
    /// An archive query finished.
    MamDone { query_id: String, result: IqResult },
}

/// An archive query waiting for its `<fin/>`.
struct MamCollector {
    /// Results must come from this archive (`None`: our own account).
    archive: Option<Jid>,
    messages: Vec<XmppEvent>,
    reply: oneshot::Sender<Result<MamPage, IqError>>,
}

/// What the server offered in its stream features (kept across resumes).
#[derive(Debug, Clone, Copy, Default)]
struct ServerFeatures {
    roster_versioning: bool,
    csi: bool,
}

impl ServerFeatures {
    fn from(features: &StreamFeatures) -> Self {
        let has = |name: &str, ns: &str| features.others.iter().any(|e| e.is(name, ns));
        ServerFeatures {
            roster_versioning: has("ver", "urn:xmpp:features:rosterver"),
            csi: has("csi", ns::CSI),
        }
    }
}

/// Why the loop ended.
#[derive(PartialEq, Eq)]
enum Exit {
    Closed,
    Failed,
}

type Emit = Arc<dyn Fn(XmppEvent) + Send + Sync>;

struct Worker {
    emit: Emit,
    shared: Arc<Shared>,
    stream: Option<StanzaStream>,
    link: Arc<Link>,
    /// Read by the connect tasks; swapped by tests.
    #[cfg_attr(not(test), allow(dead_code))]
    secret: Arc<Mutex<SaslSecret>>,
    router: Router,
    iq: IqTracker,
    iq_timeout: Duration,
    outbox: Outbox,
    health: Health,
    dedup: Dedup,
    payloads: PayloadRegistry,
    tracked_tx: mpsc::UnboundedSender<Tracked>,
    own: Own,
    online: bool,
    ever_online: bool,
    last_error: Option<String>,
    presence: OwnPresence,
    /// XEP-0352 state the app asked for.
    client_active: bool,
    server: ServerFeatures,
    /// Last avatar hash seen per bare JID (XEP-0153).
    avatars: HashMap<String, String>,
    mam: HashMap<String, MamCollector>,
    /// Joins waiting for our self-presence, with their deadline.
    joins: HashMap<BareJid, Vec<(oneshot::Sender<JoinResult>, Instant)>>,
    /// When the link was last probed because acks or replies lagged.
    lag_probe_at: Option<Instant>,
}

impl Worker {
    fn emit(&self, event: XmppEvent) {
        (self.emit)(event)
    }

    fn outbox_changed(&self) {
        *self.shared.outbox.lock().unwrap_or_else(|p| p.into_inner()) = self.outbox.snapshot();
        self.emit(XmppEvent::new(XmppEventKind::OutboxChanged));
    }

    /// Queues a stanza we do not track.
    async fn send_untracked(&mut self, stanza: Stanza) {
        if let Some(stream) = &self.stream {
            let _ = stream.send(Box::new(stanza)).await;
        }
    }

    /// Queues a message and reports its server ack (or failure) by id.
    async fn send_tracked(&mut self, id: String, message: Message, outboxed: bool) {
        let Some(stream) = &self.stream else {
            if !outboxed {
                self.emit(XmppEvent::with_id(XmppEventKind::SendFailed, id));
            }
            return;
        };
        let mut token = stream.send(Box::new(message.into())).await;
        if outboxed {
            let sent_at = self.online.then(Instant::now);
            self.outbox.sent(&id, token.clone(), sent_at);
        }
        let tx = self.tracked_tx.clone();
        tokio::spawn(async move {
            let report = match token.wait_for(StanzaStage::Acked).await {
                Some(StanzaState::Acked { .. }) => Tracked::Acked { id, outboxed },
                Some(StanzaState::Failed { .. }) | Some(StanzaState::Dropped) => Tracked::Failed { id, outboxed },
                // Tracking ended (a lossy reconnect): the outbox re-sends.
                _ => return,
            };
            let _ = tx.send(report);
        });
    }

    /// Adds a message to the outbox and sends it.
    async fn send_outboxed(&mut self, id: String, message: Message) {
        self.outbox
            .add(OutboxEntry::new(id.clone(), &message, now_ms()), None, None);
        self.send_tracked(id, message, true).await;
        self.outbox_changed();
    }

    /// Sends what the outbox holds for a fresh session.
    async fn resend(&mut self, restored_only: bool) {
        let plan = self.outbox.take_resend(restored_only);
        if plan.send.is_empty() && plan.give_up.is_empty() {
            return;
        }
        for id in plan.give_up {
            self.emit(XmppEvent::with_id(XmppEventKind::SendFailed, id));
        }
        for (id, message) in plan.send {
            log::info!("re-sending unacked message {id}");
            self.send_tracked(id, message, true).await;
        }
        self.outbox_changed();
    }

    /// Sends, requests and emits what a feature asked for.
    async fn apply(&mut self, fx: Effects) {
        for stanza in fx.stanzas {
            self.send_untracked(stanza).await;
        }
        for request in fx.requests {
            let (iq, rx) = self.start_iq(request.to, request.kind, request.payload, None);
            self.send_untracked(iq.into()).await;
            let tx = self.tracked_tx.clone();
            let (feature, tag) = (request.feature, request.tag);
            tokio::spawn(async move {
                let result = rx.await.unwrap_or(Err(IqError::Closed));
                let _ = tx.send(Tracked::FeatureReply { feature, tag, result });
            });
        }
        for event in fx.events {
            self.emit(event);
        }
    }

    /// Our presence as it stands, with caps for the current features.
    fn own_presence(&self) -> Stanza {
        own_presence(&self.presence, self.router.caps(self.payloads.namespaces())).into()
    }

    /// Re-sends our presence after a change (only while online; a fresh
    /// session sends it anyway).
    async fn presence_changed(&mut self) {
        if self.online {
            let p = self.own_presence();
            self.send_untracked(p).await;
        }
    }

    async fn send_client_state(&mut self) {
        if !self.server.csi {
            log::info!("the server does not offer client state indication");
            return;
        }
        if let Some(stream) = &self.stream {
            stream.send_client_state(self.client_active).await;
        }
    }

    /// Incoming message: an archive result, a carbon copy, a bookmark
    /// notification, a room notice or invitation, or a live one.
    async fn message(&mut self, m: Message) {
        if let Some(archived) = mam::unwrap_result(&m) {
            self.archived(&m, archived);
            return;
        }
        if let Some(events) = crate::bookmarks::handle_notification(&m, &self.own.bare) {
            for event in events {
                self.emit(event);
            }
            return;
        }
        let notice = muc::handle_room_notice(&mut muc::lock(&self.shared), &m);
        if let Some(events) = notice {
            for event in events {
                self.emit(event);
            }
            return;
        }
        let own = self.own.bare.clone();
        let (inner, ctx) = match carbons::unwrap(&m, &own) {
            Carbon::Forged => return,
            Carbon::Copy(direction, inner, stamp_ms) => (
                *inner,
                Context {
                    own: &own,
                    source: Source::Carbon(direction),
                    stamp_ms,
                },
            ),
            Carbon::None => (m, Context::live(&own)),
        };
        for (reply, event) in handle_message(inner, &ctx, &self.payloads, Some(&mut self.dedup)) {
            if let Some(reply) = reply {
                self.send_untracked(reply.into()).await;
            }
            if let Some(mut event) = event {
                if event.groupchat {
                    muc::annotate(&muc::lock(&self.shared), &own, &mut event, true);
                    // Our own typing, reflected by the room, is not news.
                    if event.outgoing && event.kind == XmppEventKind::ChatState {
                        continue;
                    }
                }
                self.emit(event);
            }
        }
    }

    /// A message to the bare JID of a room we know goes as `groupchat`; we
    /// remember its id to recognise the room's reflection.
    fn route(&self, message: &mut Message) {
        let Some(to) = message.to.as_ref() else { return };
        let mut state = muc::lock(&self.shared);
        if !state.is_room(to) {
            return;
        }
        // Mediated invitations and declines (XEP-0045 §7.8.2) are normal
        // messages to the room; as groupchat the room would just reflect
        // them to the occupants instead of forwarding them.
        if message.payloads.iter().any(|p| p.is("x", muc::MUC_USER)) {
            return;
        }
        let room = to.to_bare();
        muc::to_groupchat(message);
        if let (Some(id), Some(rs)) = (muc::outgoing_origin_id(message), state.rooms.get_mut(&room)) {
            rs.remember_sent(&id);
        }
    }

    /// Sends join presence for `room` if online (otherwise the rejoin after
    /// the next fresh session sends it).
    async fn join(
        &mut self,
        room: BareJid,
        nick: String,
        password: Option<String>,
        reply: Option<oneshot::Sender<JoinResult>>,
    ) {
        let presence = match muc::join_presence(&room, &nick, password.as_deref()) {
            Ok(p) => p,
            Err(e) => {
                if let Some(reply) = reply {
                    let _ = reply.send(Err(IqError::Invalid(e)));
                }
                return;
            }
        };
        let already = {
            let mut state = muc::lock(&self.shared);
            let rs = state.rooms.entry(room.clone()).or_default();
            rs.leaving = false;
            if rs.joined && rs.nick == nick {
                Some(rs.info(&room))
            } else {
                rs.nick = nick;
                rs.password = password;
                rs.joined = false;
                None
            }
        };
        if let Some(mut info) = already {
            info.created = false;
            if let Some(reply) = reply {
                let _ = reply.send(Ok(info));
            }
            return;
        }
        if let Some(reply) = reply {
            let deadline = Instant::now() + self.iq_timeout;
            self.joins.entry(room.clone()).or_default().push((reply, deadline));
        }
        if self.online {
            self.send_untracked(presence.into()).await;
        }
    }

    async fn leave(&mut self, room: BareJid) {
        let nick = {
            let mut state = muc::lock(&self.shared);
            let Some(rs) = state.rooms.get_mut(&room) else { return };
            if self.online && rs.joined {
                rs.leaving = true;
                Some(rs.nick.clone())
            } else {
                state.rooms.remove(&room);
                None
            }
        };
        self.finish_joins(
            &room,
            Err(IqError::Stanza {
                error_type: "cancel".into(),
                condition: "gone".into(),
                text: Some("left".into()),
            }),
        );
        match nick {
            Some(nick) => self.send_untracked(muc::leave_presence(&room, &nick).into()).await,
            None => {
                let mut e = XmppEvent::new(XmppEventKind::RoomLeft);
                e.room = Some(room.to_string());
                e.text = Some("left".into());
                self.emit(e);
            }
        }
    }

    fn finish_joins(&mut self, room: &BareJid, result: JoinResult) {
        for (reply, _) in self.joins.remove(room).unwrap_or_default() {
            let _ = reply.send(result.clone());
        }
    }

    /// An archive result: kept for its query if it comes from the archive
    /// that query asked; anything else is dropped.
    fn archived(&mut self, wrapper: &Message, archived: mam::Archived) {
        let Some(collector) = archived.query_id.as_ref().and_then(|q| self.mam.get_mut(q)) else {
            log::warn!("dropping an archive result for no query of ours");
            return;
        };
        let from_archive = match &collector.archive {
            None => is_from_account(wrapper.from.as_ref(), &self.own.bare),
            Some(archive) => wrapper.from.as_ref().is_some_and(|f| f.to_bare() == archive.to_bare()),
        };
        if !from_archive {
            log::warn!("dropping an archive result from {:?}", wrapper.from);
            return;
        }
        let ctx = Context {
            own: &self.own.bare,
            source: Source::Archive { id: archived.id },
            stamp_ms: archived.stamp_ms,
        };
        let events = handle_message(archived.message, &ctx, &self.payloads, None);
        let state = muc::lock(&self.shared);
        collector.messages.extend(events.into_iter().filter_map(|(_, e)| e).map(|mut e| {
            muc::annotate(&state, &self.own.bare, &mut e, false);
            e
        }));
    }

    fn start_iq(
        &mut self,
        to: Option<Jid>,
        kind: IqKind,
        payload: Element,
        timeout: Option<Duration>,
    ) -> (Iq, oneshot::Receiver<IqResult>) {
        self.iq
            .request(to, kind, payload, timeout.unwrap_or(self.iq_timeout), Instant::now())
    }

    async fn command(&mut self, command: Command) -> Option<Exit> {
        match command {
            Command::Close => return Some(Exit::Closed),
            Command::Send { id, to, body } => {
                let mut message = outgoing_chat(id.clone(), to, body);
                self.route(&mut message);
                self.send_outboxed(id, message).await
            }
            Command::Payload { id, to, payload, options } => {
                let mut message = payload_message(id.clone(), to, payload, &options);
                self.route(&mut message);
                if options.outbox {
                    self.send_outboxed(id, message).await;
                } else {
                    self.send_tracked(id, message, false).await;
                }
            }
            // Time-critical: not kept in the outbox (a late ring is useless).
            Command::CallSignal { id, to, payload } => {
                self.send_tracked(id.clone(), call_signal(id, to, payload), false).await
            }
            Command::ChatState { to, state } => {
                let mut message = chat_message(to).with_payload(state);
                self.route(&mut message);
                self.send_untracked(message.into()).await
            }
            // No read markers in groups.
            Command::Displayed { to, .. } if muc::lock(&self.shared).is_room(&to) => {}
            Command::Displayed { to, id } => self.send_untracked(displayed_marker(to, id).into()).await,
            Command::Iq { to, kind, payload, timeout, reply } => {
                let (iq, rx) = self.start_iq(to, kind, payload, timeout);
                self.send_untracked(iq.into()).await;
                tokio::spawn(async move {
                    let result = rx.await.unwrap_or(Err(IqError::Closed));
                    let _ = reply.send(result);
                });
            }
            Command::Outgoing { id, mut message, outbox } => {
                self.route(&mut message);
                if outbox {
                    self.send_outboxed(id, message).await;
                } else {
                    self.send_tracked(id, message, false).await;
                }
            }
            Command::SetPresence { show, status, priority } => {
                self.presence.show = show;
                self.presence.status = status;
                self.presence.priority = priority;
                self.presence_changed().await;
            }
            Command::Subscription { to, kind } => {
                self.send_untracked(crate::presence::subscription(to, kind).into()).await
            }
            Command::RefreshPresence => self.presence_changed().await,
            Command::DirectedPresence { to, available } => {
                if self.online {
                    let p = if available {
                        own_presence(&self.presence, self.router.caps(self.payloads.namespaces()))
                    } else {
                        Presence::new(PresenceType::Unavailable)
                    };
                    self.send_untracked(p.with_to(Jid::from(to)).into()).await
                }
            }
            Command::ClientState(active) => {
                self.client_active = active;
                if self.online {
                    self.send_client_state().await;
                }
            }
            Command::AvatarHash(hash) => {
                self.presence.avatar_hash = Some(hash);
                self.presence_changed().await;
            }
            Command::Mam { archive, query_id, query, reply } => {
                let (iq, rx) = self.start_iq(archive.clone(), IqKind::Set, query, None);
                self.mam.insert(
                    query_id.clone(),
                    MamCollector {
                        archive,
                        messages: Vec::new(),
                        reply,
                    },
                );
                self.send_untracked(iq.into()).await;
                let tx = self.tracked_tx.clone();
                tokio::spawn(async move {
                    let result = rx.await.unwrap_or(Err(IqError::Closed));
                    let _ = tx.send(Tracked::MamDone { query_id, result });
                });
            }
            Command::RegisterPayload(ns) => {
                if let Err(e) = self.payloads.register(&ns) {
                    log::warn!("{e}");
                }
                // Our caps changed.
                self.presence_changed().await;
            }
            Command::UnregisterPayload(ns) => {
                self.payloads.unregister(&ns);
                self.presence_changed().await;
            }
            Command::RestoreOutbox(entries) => {
                if self.outbox.restore(entries) > 0 {
                    self.outbox_changed();
                    if self.online {
                        self.resend(true).await;
                    }
                }
            }
            Command::Join { room, nick, password, reply } => self.join(room, nick, password, reply).await,
            Command::Leave { room } => self.leave(room).await,
            Command::ChangeNick { room, nick } => {
                let joined = muc::lock(&self.shared).rooms.get(&room).is_some_and(|r| r.joined);
                if self.online && joined {
                    match muc::nick_presence(&room, &nick) {
                        Ok(p) => self.send_untracked(p.into()).await,
                        Err(e) => log::warn!("{e}"),
                    }
                }
            }
            Command::ReconnectNow { force } => self.reconnect_now(force).await,
            #[cfg(test)]
            Command::SetSecret(secret) => *self.secret.lock().unwrap() = secret,
        }
        None
    }

    async fn reconnect_now(&mut self, force: bool) {
        if !self.online {
            // Skip the wait, and cut an attempt or a stream still being
            // negotiated: it may be on the route that just went away, and
            // would otherwise hang until the read timeout (over a minute).
            log::info!("reconnect now: skipping the wait and restarting the attempt");
            self.link.kill();
        } else if force {
            log::info!("reconnect now: cutting the link");
            self.link.kill();
        } else {
            // Online as far as we know: check the link quickly, and only cut
            // it if it does not answer (the OS often reports changes that
            // leave the current route working).
            self.probe_link().await;
        }
    }

    /// Pings the server; a ping without an answer within [`PROBE_TIMEOUT`]
    /// cuts the link, so the session reconnects (and resumes) at once
    /// instead of waiting for the stream's read timeout (over a minute).
    async fn probe_link(&mut self) {
        let domain = Jid::from(self.own.bare.domain().to_owned());
        let (iq, rx) = self.start_iq(
            Some(domain),
            IqKind::Get,
            crate::router::ping_payload(),
            Some(PROBE_TIMEOUT),
        );
        self.send_untracked(iq.into()).await;
        let tx = self.tracked_tx.clone();
        tokio::spawn(async move {
            if let Ok(Err(IqError::Timeout)) = rx.await {
                let _ = tx.send(Tracked::ProbeFailed);
            }
        });
    }

    async fn online(&mut self, bound: Option<Jid>, resumed: bool) {
        self.online = true;
        self.lag_probe_at = None;
        self.ever_online = true;
        self.last_error = None;
        if let Some(bound) = bound {
            self.own.full = Some(bound);
        }
        let now = Instant::now();
        self.outbox.restart_clocks(now);
        self.iq.restart_clocks(now);
        if !resumed {
            // Initial presence: without it the server delivers no messages
            // or contact presence to this resource. With our caps (XEP-0115)
            // and the show/status the app set.
            let p = self.own_presence();
            self.send_untracked(p).await;
        }
        // The server forgets the client state on a fresh session; after a
        // resume, the state may have changed while we were away.
        if resumed || !self.client_active {
            self.send_client_state().await;
        }
        let fx = self.router.on_online(OnlineInfo {
            resumed,
            roster_versioning: self.server.roster_versioning,
        });
        let mut e = XmppEvent::new(XmppEventKind::Online);
        e.jid = self.own.full.as_ref().map(ToString::to_string);
        e.resumed = resumed;
        self.emit(e);
        self.apply(fx).await;
        if !resumed {
            self.resend(false).await;
        }
    }

    async fn stream_event(&mut self, event: Event) -> Option<Exit> {
        match event {
            Event::Stream(StreamEvent::Error(error)) => return self.stream_error(error),
            Event::Stream(StreamEvent::Reset { bound_jid, features }) => {
                self.server = ServerFeatures::from(&features);
                self.online(Some(bound_jid), false).await
            }
            Event::Stream(StreamEvent::Resumed) => self.online(None, true).await,
            Event::Stream(StreamEvent::Suspended) => {
                log::info!("xmpp link lost");
                self.online = false;
                self.health.link_lost(Instant::now());
                self.emit(XmppEvent::new(XmppEventKind::Connecting));
            }
            Event::Stanza(Stanza::Iq(iq)) => {
                if let Some((reply, fx)) = self.router.handle(&iq, &self.own.bare, self.payloads.namespaces()) {
                    self.send_untracked(reply.into()).await;
                    self.apply(fx).await;
                } else {
                    self.iq.handle_reply(iq, &self.own);
                }
            }
            Event::Stanza(Stanza::Message(m)) => self.message(m).await,
            Event::Stanza(Stanza::Presence(p)) => {
                let room = muc::handle_presence(&mut muc::lock(&self.shared), &p);
                match room {
                    Some(outcome) => {
                        if let Some((room, result)) = outcome.join {
                            self.finish_joins(&room, result);
                        }
                        for event in outcome.events {
                            self.emit(event);
                        }
                    }
                    None => {
                        for event in handle_presence(&p, &mut self.avatars) {
                            self.emit(event);
                        }
                    }
                }
            }
        }
        None
    }

    /// The server ended the stream with a stream error. `<conflict/>`:
    /// another session took our resource; stop rather than take it back
    /// (two copies with one device id would replace each other forever).
    /// Anything else (e.g. `system-shutdown`): reconnect as usual.
    fn stream_error(&mut self, error: StreamError) -> Option<Exit> {
        let text = error.get_best_text(vec!["en"]).map(|(_, t)| t.clone()).filter(|t| !t.is_empty());
        if error.condition == DefinedCondition::Conflict {
            log::warn!("xmpp session replaced by another one with the same resource: {text:?}");
            self.link.stop();
            self.emit(XmppEvent::with_text(
                XmppEventKind::Replaced,
                text.unwrap_or_else(|| "Another session signed in with the same device".into()),
            ));
            return Some(Exit::Failed);
        }
        log::info!("xmpp server ended the stream: {error}");
        self.last_error = Some(format!("the server ended the stream: {error}"));
        None
    }

    async fn tracked(&mut self, report: Tracked) {
        match report {
            Tracked::FeatureReply { feature, tag, result } => {
                let fx = self.router.on_reply(feature, tag, result);
                self.apply(fx).await;
            }
            Tracked::MamDone { query_id, result } => {
                let Some(collector) = self.mam.remove(&query_id) else { return };
                let page = result.and_then(|fin| {
                    let mut page = MamPage {
                        query_id,
                        messages: collector.messages,
                        ..MamPage::default()
                    };
                    mam::apply_fin(&mut page, fin).map_err(IqError::BadReply)?;
                    Ok(page)
                });
                let _ = collector.reply.send(page);
            }
            Tracked::Acked { id, outboxed } => {
                if !outboxed || self.outbox.acked(&id) {
                    self.emit(XmppEvent::with_id(XmppEventKind::Acked, id));
                    if outboxed {
                        self.outbox_changed();
                    }
                }
            }
            // Outboxed messages stay for the next fresh session.
            Tracked::Failed { id, outboxed } => {
                if !outboxed {
                    self.emit(XmppEvent::with_id(XmppEventKind::SendFailed, id));
                }
            }
            Tracked::ProbeFailed => {
                if self.online {
                    log::info!("the link did not answer a ping; reconnecting");
                    self.link.kill();
                }
            }
        }
    }

    async fn tick(&mut self) {
        let now = Instant::now();
        self.iq.expire(now);
        // Joins without an answer in time. The room stays remembered and is
        // joined again after the next fresh session.
        for waiters in self.joins.values_mut() {
            let (expired, kept): (Vec<_>, Vec<_>) = waiters.drain(..).partition(|(_, d)| *d <= now);
            *waiters = kept;
            for (reply, _) in expired {
                let _ = reply.send(Err(IqError::Timeout));
            }
        }
        self.joins.retain(|_, w| !w.is_empty());
        let oldest = match (self.outbox.oldest_unacked(), self.iq.oldest()) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (a, b) => a.or(b),
        };
        match self.health.evaluate(now, self.online, oldest) {
            Some(HealthChange::Unstable(reason)) => self.emit(XmppEvent::with_text(XmppEventKind::Unstable, reason)),
            Some(HealthChange::Stable) => self.emit(XmppEvent::new(XmppEventKind::Stable)),
            None => {}
        }
        // Acks or replies lag: probe the link once per lag period, and cut
        // it if even a ping gets no answer (a blackholed route).
        let lagging = oldest.is_some_and(|t| now.saturating_duration_since(t) >= ACK_LAG);
        let due = self
            .lag_probe_at
            .is_none_or(|at| now.saturating_duration_since(at) >= ACK_LAG + PROBE_TIMEOUT);
        if self.online && lagging && due {
            log::info!("acks lag for {} s: probing the link", ACK_LAG.as_secs());
            self.lag_probe_at = Some(now);
            self.probe_link().await;
        }
    }

    async fn shutdown(&mut self, exit: &Exit) {
        self.link.stop();
        if let Some(stream) = self.stream.take() {
            if *exit == Exit::Closed && self.online {
                let bye: Stanza = Presence::new(PresenceType::Unavailable).into();
                let _ = stream.send(Box::new(bye)).await;
            }
            let _ = tokio::time::timeout(Duration::from_secs(5), stream.close()).await;
        }
        self.iq.fail_all(IqError::Closed);
        for (_, waiters) in self.joins.drain() {
            for (reply, _) in waiters {
                let _ = reply.send(Err(IqError::Closed));
            }
        }
    }
}

pub(crate) async fn run(
    config: XmppConfig,
    mut rx: mpsc::UnboundedReceiver<Command>,
    shared: Arc<Shared>,
    emit: impl Fn(XmppEvent) + Send + Sync + 'static,
) {
    let emit: Emit = Arc::new(emit);
    let fail = |text: String| {
        emit(XmppEvent::with_text(XmppEventKind::ConnectFailed, text));
        emit(XmppEvent::new(XmppEventKind::Closed));
    };

    let (jid, secret) = match login(&config) {
        Ok(login) => login,
        Err(text) => return fail(text),
    };
    let security = match security(&config) {
        Ok(s) => s,
        Err(text) => return fail(text),
    };
    let mut payloads = PayloadRegistry::default();
    for ns in &config.payload_namespaces {
        if let Err(text) = payloads.register(ns) {
            return fail(text);
        }
    }
    let credential = match secret {
        Secret::Password(_) => "password",
        Secret::Token(_) => "token",
    };
    let secret = Arc::new(Mutex::new(match secret {
        Secret::Password(p) => SaslSecret::password_plain(p),
        Secret::Token(t) => SaslSecret::oauth2_token(t),
    }));

    let link = Link::new(Jitter::from_clock());
    let (link_tx, mut link_rx) = mpsc::unbounded_channel();
    let (tracked_tx, mut tracked_rx) = mpsc::unbounded_channel();
    let dialer = Dialer {
        connector: Connector {
            host: config.host.clone(),
            port: config.port,
            security,
            link: link.clone(),
        },
        jid: jid.clone(),
        secret: secret.clone(),
        // Notice a dead link within about a minute instead of the default ten.
        timeouts: Timeouts::tight(),
    };

    let mut w = Worker {
        emit: emit.clone(),
        router: default_router(shared.clone()),
        shared,
        stream: None,
        link: link.clone(),
        secret,
        iq: IqTracker::new(),
        iq_timeout: match config.iq_timeout_secs {
            0 => DEFAULT_IQ_TIMEOUT,
            s => Duration::from_secs(s as u64),
        },
        outbox: Outbox::default(),
        health: Health::default(),
        dedup: Dedup::default(),
        payloads,
        tracked_tx,
        own: Own {
            bare: jid.to_bare(),
            full: None,
        },
        online: false,
        ever_online: false,
        last_error: None,
        presence: OwnPresence::default(),
        client_active: true,
        server: ServerFeatures::default(),
        avatars: HashMap::new(),
        mam: HashMap::new(),
        joins: HashMap::new(),
        lag_probe_at: None,
    };

    // Commands queued before start (a restored outbox, early sends) are
    // taken first, so restored messages are in place before the first
    // session starts.
    let mut early = Vec::new();
    while let Ok(command) = rx.try_recv() {
        early.push(command);
    }

    w.emit(XmppEvent::new(XmppEventKind::Connecting));
    w.stream = Some(StanzaStream::new(dialer.reconnector(link_tx), QUEUE_DEPTH));

    let mut exit = None;
    for command in early {
        if let Some(e) = w.command(command).await {
            exit = Some(e);
            break;
        }
    }

    // The first sign-in is bounded by the deadline; later reconnects retry
    // until they succeed, the credentials are rejected, or close().
    let deadline = tokio::time::sleep(Duration::from_secs(config.connect_timeout_secs.max(1) as u64));
    tokio::pin!(deadline);
    let mut tick = tokio::time::interval(TICK);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    while exit.is_none() {
        let Some(stream) = w.stream.as_mut() else { break };
        tokio::select! {
            _ = &mut deadline, if !w.ever_online => {
                let why = w.last_error.as_deref().map(|e| format!(" Last error: {e}.")).unwrap_or_default();
                (w.emit)(XmppEvent::with_text(XmppEventKind::ConnectFailed, format!(
                    "Could not sign in to {}:{} within {} s. Check host, port, account and {credential}.{why}",
                    config.host, config.port, config.connect_timeout_secs
                )));
                exit = Some(Exit::Failed);
            }
            event = stream.next() => match event {
                Some(event) => exit = w.stream_event(event).await,
                None => {
                    // The stanza stream ended on its own (its connector gave up).
                    w.stream = None;
                    exit = Some(Exit::Failed);
                }
            },
            Some(event) = link_rx.recv() => match event {
                LinkEvent::Retrying { error, wait } => {
                    if !w.online {
                        w.emit(XmppEvent::with_text(
                            XmppEventKind::Connecting,
                            format!("{error}; retrying in {} s", wait.as_secs_f32().ceil() as u64),
                        ));
                    }
                    w.last_error = Some(error);
                }
                LinkEvent::AuthFailed { reason, slot } => {
                    log::warn!("xmpp sign-in rejected: {reason}");
                    w.emit(XmppEvent::with_text(XmppEventKind::AuthFailed, reason));
                    // Stop before dropping the slot: the stanza stream ends
                    // then, and must not be written to afterwards.
                    w.link.stop();
                    w.stream = None;
                    drop(slot);
                    exit = Some(Exit::Failed);
                }
                LinkEvent::Round { go } => {
                    // Whatever the stream queued before asking to reconnect
                    // (a stream error saying why it ended) decides whether
                    // to reconnect at all.
                    while exit.is_none() {
                        let Some(stream) = w.stream.as_mut() else { break };
                        match stream.next().now_or_never() {
                            Some(Some(event)) => exit = w.stream_event(event).await,
                            _ => break,
                        }
                    }
                    let _ = go.send(exit.is_none() && !w.link.is_stopped());
                }
            },
            Some(report) = tracked_rx.recv() => w.tracked(report).await,
            command = rx.recv() => match command {
                None => exit = Some(Exit::Closed),
                Some(command) => exit = w.command(command).await,
            },
            _ = tick.tick() => w.tick().await,
        }
    }

    let exit = exit.unwrap_or(Exit::Failed);
    w.shutdown(&exit).await;
    emit(XmppEvent::new(XmppEventKind::Closed));
}

#[cfg(test)]
mod tests {
    //! Unit tests, plus live tests against the dev server (docker ejabberd):
    //!   SKYLAR_XMPP_HOST=<dev host> SKYLAR_XMPP_PASSWORD=<dev password> cargo test -p skylar-xmpp-core -- --ignored --nocapture
    use super::*;

    fn host() -> String {
        std::env::var("SKYLAR_XMPP_HOST").unwrap_or_else(|_| "127.0.0.1".into())
    }

    fn config(jid: &str, password: &str) -> XmppConfig {
        XmppConfig {
            jid: jid.into(),
            password: password.into(),
            host: host(),
            port: 5222,
            allow_plaintext: true,
            connect_timeout_secs: 10,
            ..XmppConfig::default()
        }
    }

    type Session = (mpsc::UnboundedSender<Command>, mpsc::UnboundedReceiver<XmppEvent>, Arc<Shared>);

    fn start(cfg: XmppConfig) -> Session {
        let (tx, rx) = mpsc::unbounded_channel();
        let (etx, erx) = mpsc::unbounded_channel();
        let shared = Arc::new(Shared::default());
        tokio::spawn(run(cfg, rx, shared.clone(), move |e| {
            let _ = etx.send(e);
        }));
        (tx, erx, shared)
    }

    async fn wait_for(rx: &mut mpsc::UnboundedReceiver<XmppEvent>, kind: XmppEventKind) -> XmppEvent {
        wait_for_in(rx, kind, Duration::from_secs(15)).await
    }

    async fn wait_for_in(
        rx: &mut mpsc::UnboundedReceiver<XmppEvent>,
        kind: XmppEventKind,
        within: Duration,
    ) -> XmppEvent {
        tokio::time::timeout(within, async {
            loop {
                let e = rx.recv().await.expect("session ended");
                if e.kind == kind {
                    return e;
                }
            }
        })
        .await
        .unwrap_or_else(|_| panic!("no {kind:?} event"))
    }

    async fn iq(tx: &mpsc::UnboundedSender<Command>, to: Option<&str>, kind: IqKind, xml: &str) -> IqResult {
        let (reply, rx) = oneshot::channel();
        tx.send(Command::Iq {
            to: to.map(|t| Jid::new(t).unwrap()),
            kind,
            payload: xml.parse().unwrap(),
            timeout: None,
            reply,
        })
        .unwrap();
        rx.await.unwrap()
    }

    async fn ping(tx: &mpsc::UnboundedSender<Command>) -> IqResult {
        iq(tx, Some("localhost"), IqKind::Get, "<ping xmlns='urn:xmpp:ping'/>").await
    }

    #[test]
    fn password_login_signs_in_with_the_bare_jid() {
        let (jid, secret) = login(&config("alice@localhost", "pw")).unwrap();
        assert_eq!(jid.to_string(), "alice@localhost");
        assert!(jid.resource().is_none());
        assert_eq!(secret, Secret::Password("pw".into()));
    }

    #[test]
    fn token_login_ignores_the_password() {
        let mut cfg = config("alice@localhost", "pw");
        cfg.token = Some("device-pass".into());
        let (jid, secret) = login(&cfg).unwrap();
        assert_eq!(jid.to_string(), "alice@localhost");
        assert_eq!(secret, Secret::Token("device-pass".into()));
    }

    #[test]
    fn resource_makes_a_full_jid() {
        let mut cfg = config("alice@localhost", "");
        cfg.token = Some("device-pass".into());
        cfg.resource = Some("dev-7f3a".into());
        let (jid, _) = login(&cfg).unwrap();
        assert_eq!(jid.to_string(), "alice@localhost/dev-7f3a");
        assert_eq!(jid.resource().map(|r| r.as_str()), Some("dev-7f3a"));

        // Also with a password.
        let mut cfg = config("alice@localhost", "pw");
        cfg.resource = Some("laptop".into());
        let (jid, secret) = login(&cfg).unwrap();
        assert_eq!(jid.to_string(), "alice@localhost/laptop");
        assert_eq!(secret, Secret::Password("pw".into()));
    }

    #[test]
    fn rejects_bad_login_config() {
        let mut cfg = config("alice@localhost", "pw");
        cfg.token = Some(String::new());
        assert!(login(&cfg).unwrap_err().contains("token is empty"));

        let mut cfg = config("alice@localhost", "pw");
        cfg.resource = Some(String::new());
        assert!(login(&cfg).unwrap_err().contains("Invalid resource"));

        // The account must be bare: the resource goes in `resource`.
        let cfg = config("alice@localhost/phone", "pw");
        assert!(login(&cfg).unwrap_err().contains("Invalid account"));
        let cfg = config("not a jid@@", "pw");
        assert!(login(&cfg).unwrap_err().contains("Invalid account"));
    }

    #[test]
    fn security_follows_the_config() {
        let mut cfg = config("alice@localhost", "pw");
        assert!(matches!(security(&cfg), Ok(Security::Plaintext)));
        cfg.allow_plaintext = false;
        assert!(matches!(security(&cfg), Ok(Security::StartTls(_))));
        cfg.direct_tls = true;
        assert!(matches!(security(&cfg), Ok(Security::DirectTls(_))));
        cfg.tls_pins = vec!["H3K41lmTIoPOlM9IQgRDs9avGnIdRuOi4oLo2OabmBI=".into()];
        assert!(matches!(security(&cfg), Ok(Security::DirectTls(_))));
        cfg.tls_pins = vec!["not a pin".into()];
        assert!(security(&cfg).unwrap_err().contains("Invalid certificate pin"));
        cfg.tls_pins.clear();
        cfg.allow_plaintext = true;
        assert!(security(&cfg).unwrap_err().contains("cannot both"));
        cfg.direct_tls = false;
        cfg.tls_pins = vec!["H3K41lmTIoPOlM9IQgRDs9avGnIdRuOi4oLo2OabmBI=".into()];
        assert!(security(&cfg).unwrap_err().contains("need TLS"));
    }

    #[test]
    fn debug_hides_password_and_token() {
        let mut cfg = config("alice@localhost", "hunter2");
        cfg.token = Some("device-pass".into());
        let printed = format!("{cfg:?}");
        assert!(!printed.contains("hunter2"));
        assert!(!printed.contains("device-pass"));
        assert!(printed.contains("alice@localhost"));
    }

    #[tokio::test]
    async fn bad_config_fails_without_connecting() {
        let mut cfg = config("alice@localhost", "pw");
        cfg.token = Some(String::new());
        let (_tx, mut events, _) = start(cfg);
        let failed = wait_for(&mut events, XmppEventKind::ConnectFailed).await;
        assert!(failed.text.unwrap().contains("token is empty"));
        wait_for(&mut events, XmppEventKind::Closed).await;

        let mut cfg = config("alice@localhost", "pw");
        cfg.payload_namespaces = vec!["jabber:client".into()];
        let (_tx, mut events, _) = start(cfg);
        assert!(wait_for(&mut events, XmppEventKind::ConnectFailed).await.text.unwrap().contains("reserved"));
    }

    #[tokio::test]
    async fn unreachable_server_fails_at_the_deadline_with_the_last_error() {
        let mut cfg = config("alice@localhost", "pw");
        cfg.host = "127.0.0.1".into();
        cfg.port = 1; // nothing listens here
        cfg.connect_timeout_secs = 3;
        let (_tx, mut events, _) = start(cfg);
        let retry = wait_for(&mut events, XmppEventKind::Connecting).await;
        assert!(retry.text.is_none(), "first Connecting has no error");
        let retry = wait_for(&mut events, XmppEventKind::Connecting).await;
        assert!(retry.text.unwrap().contains("retrying in"));
        let failed = wait_for_in(&mut events, XmppEventKind::ConnectFailed, Duration::from_secs(10)).await;
        let text = failed.text.unwrap();
        assert!(text.contains("Last error"), "{text}");
        wait_for(&mut events, XmppEventKind::Closed).await;
    }

    #[tokio::test]
    async fn close_while_connecting_ends_cleanly() {
        let mut cfg = config("alice@localhost", "pw");
        cfg.host = "127.0.0.1".into();
        cfg.port = 1;
        cfg.connect_timeout_secs = 30;
        let (tx, mut events, _) = start(cfg);
        wait_for(&mut events, XmppEventKind::Connecting).await;
        // Wait for a backoff sleep to be in progress, then close.
        wait_for(&mut events, XmppEventKind::Connecting).await;
        tx.send(Command::Close).unwrap();
        wait_for_in(&mut events, XmppEventKind::Closed, Duration::from_secs(8)).await;
    }

    #[tokio::test]
    async fn iq_requests_fail_with_closed_when_the_session_ends() {
        let mut cfg = config("alice@localhost", "pw");
        cfg.host = "127.0.0.1".into();
        cfg.port = 1;
        let (tx, mut events, _) = start(cfg);
        wait_for(&mut events, XmppEventKind::Connecting).await;
        let pending = tokio::spawn({
            let tx = tx.clone();
            async move { ping(&tx).await }
        });
        tokio::time::sleep(Duration::from_millis(200)).await;
        tx.send(Command::Close).unwrap();
        assert_eq!(pending.await.unwrap(), Err(IqError::Closed));
    }

    #[tokio::test]
    async fn restored_outbox_is_visible_before_connecting() {
        let mut cfg = config("alice@localhost", "pw");
        cfg.host = "127.0.0.1".into();
        cfg.port = 1;
        let (tx, mut events, shared) = start(cfg.clone());
        let m = outgoing_chat("r1".into(), Jid::new("bob@localhost").unwrap(), "from last run".into());
        tx.send(Command::RestoreOutbox(vec![OutboxEntry::new("r1".into(), &m, 1)])).unwrap();
        wait_for(&mut events, XmppEventKind::OutboxChanged).await;
        let outbox = shared.outbox.lock().unwrap().clone();
        assert_eq!(outbox.len(), 1);
        assert_eq!(outbox[0].id, "r1");
        // A message sent while offline joins the outbox at once.
        tx.send(Command::Send {
            id: "s1".into(),
            to: Jid::new("bob@localhost").unwrap(),
            body: "queued".into(),
        })
        .unwrap();
        wait_for(&mut events, XmppEventKind::OutboxChanged).await;
        assert_eq!(shared.outbox.lock().unwrap().len(), 2);
        tx.send(Command::Close).unwrap();
    }

    #[tokio::test]
    async fn messages_to_a_known_room_go_as_groupchat() {
        let mut cfg = config("alice@localhost", "pw");
        cfg.host = "127.0.0.1".into();
        cfg.port = 1;
        let (tx, mut events, shared) = start(cfg);
        let room = BareJid::new("team@conference.localhost").unwrap();
        // Offline: the join is remembered and sent after the next sign-in.
        tx.send(Command::Join {
            room: room.clone(),
            nick: "alice".into(),
            password: None,
            reply: None,
        })
        .unwrap();
        tx.send(Command::Send {
            id: "g1".into(),
            to: Jid::from(room.clone()),
            body: "hi all".into(),
        })
        .unwrap();
        tx.send(Command::Send {
            id: "c1".into(),
            to: Jid::new("bob@localhost").unwrap(),
            body: "hi bob".into(),
        })
        .unwrap();
        wait_for(&mut events, XmppEventKind::OutboxChanged).await;
        wait_for(&mut events, XmppEventKind::OutboxChanged).await;
        let outbox = shared.outbox.lock().unwrap().clone();
        let group = outbox.iter().find(|e| e.id == "g1").unwrap();
        assert!(group.stanza.contains("type=\"groupchat\"") || group.stanza.contains("type='groupchat'"), "{}", group.stanza);
        assert!(!group.stanza.contains("urn:xmpp:receipts"));
        let chat = outbox.iter().find(|e| e.id == "c1").unwrap();
        assert!(chat.stanza.contains("chat") && chat.stanza.contains("urn:xmpp:receipts"));
        assert_eq!(muc::lock(&shared).rooms().len(), 1);
        // Leaving while offline forgets the room at once.
        tx.send(Command::Leave { room }).unwrap();
        let left = wait_for(&mut events, XmppEventKind::RoomLeft).await;
        assert_eq!(left.text.as_deref(), Some("left"));
        assert!(muc::lock(&shared).rooms().is_empty());
        tx.send(Command::Close).unwrap();
    }

    // --- live tests (dev server) --------------------------------------------

    /// Token login as the app will do it after phone sign-in. Needs a fresh
    /// token (never commit one; the test passes without running when unset):
    ///   export SKYLAR_TEST_OAUTH_USER=alice@localhost
    ///   export SKYLAR_TEST_OAUTH_TOKEN=$(docker exec commsdk-xmpp-1 \
    ///       ejabberdctl oauth_issue_token alice@localhost 600 sasl_auth | cut -f1)
    #[tokio::test]
    #[ignore = "needs the local dev XMPP server and SKYLAR_TEST_OAUTH_TOKEN"]
    async fn token_login_binds_the_requested_resource() {
        let user = std::env::var("SKYLAR_TEST_OAUTH_USER").unwrap_or_else(|_| "alice@localhost".into());
        let Ok(token) = std::env::var("SKYLAR_TEST_OAUTH_TOKEN") else {
            println!("skipped: SKYLAR_TEST_OAUTH_TOKEN is not set");
            return;
        };
        let resource = format!("skylar-test-{}", std::process::id());
        let mut cfg = config(&user, "");
        cfg.token = Some(token);
        cfg.resource = Some(resource.clone());
        let (tx, mut events, _) = start(cfg);

        let online = wait_for(&mut events, XmppEventKind::Online).await;
        let bound = Jid::new(online.jid.as_deref().unwrap()).unwrap();
        println!("token login online as {bound}");
        assert_eq!(bound.to_bare().to_string(), user);
        assert_eq!(bound.resource().map(|r| r.as_str()), Some(resource.as_str()));

        ping(&tx).await.unwrap();
        tx.send(Command::Close).unwrap();
        wait_for(&mut events, XmppEventKind::Closed).await;
    }

    /// A device token revoked on the server while the session is online:
    /// the next reconnect is rejected and the session stops with AuthFailed.
    /// Needs a fresh token as above (it is revoked by the test) and docker
    /// access to the ejabberd container (`SKYLAR_XMPP_CONTAINER`, default
    /// `commsdk-xmpp-1`).
    #[tokio::test]
    #[ignore = "needs the local dev XMPP server, SKYLAR_TEST_OAUTH_TOKEN and docker"]
    async fn revoked_token_stops_the_session() {
        let user = std::env::var("SKYLAR_TEST_OAUTH_USER").unwrap_or_else(|_| "alice@localhost".into());
        let (Ok(token), Ok(_)) = (
            std::env::var("SKYLAR_TEST_OAUTH_TOKEN"),
            std::env::var("SKYLAR_TEST_OAUTH_REVOKE"),
        ) else {
            println!("skipped: set SKYLAR_TEST_OAUTH_TOKEN and SKYLAR_TEST_OAUTH_REVOKE=1");
            return;
        };
        let container = std::env::var("SKYLAR_XMPP_CONTAINER").unwrap_or_else(|_| "commsdk-xmpp-1".into());
        let mut cfg = config(&user, "");
        cfg.token = Some(token.clone());
        let (tx, mut events, _) = start(cfg);
        wait_for(&mut events, XmppEventKind::Online).await;

        let status = std::process::Command::new("docker")
            .args(["exec", &container, "ejabberdctl", "oauth_revoke_token", &token])
            .stdout(std::process::Stdio::null())
            .status()
            .expect("docker runs");
        assert!(status.success(), "token revoked");

        // The link drops (here: cut on purpose, like a network change).
        tx.send(Command::ReconnectNow { force: true }).unwrap();
        let failed = wait_for_in(&mut events, XmppEventKind::AuthFailed, Duration::from_secs(10)).await;
        println!("{}", failed.text.unwrap());
        wait_for(&mut events, XmppEventKind::Closed).await;
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn wrong_token_is_reported_as_auth_failed() {
        let mut cfg = config("alice@localhost", &crate::live_tests::dev_password());
        cfg.token = Some("not-a-real-token".into());
        let (_tx, mut events, _) = start(cfg);
        let failed = wait_for_in(&mut events, XmppEventKind::AuthFailed, Duration::from_secs(5)).await;
        println!("{}", failed.text.as_deref().unwrap());
        wait_for(&mut events, XmppEventKind::Closed).await;
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn wrong_password_is_reported_at_once_and_not_retried() {
        let mut cfg = config("alice@localhost", "wrong-password");
        cfg.connect_timeout_secs = 30;
        let started = Instant::now();
        let (_tx, mut events, _) = start(cfg);
        let failed = wait_for_in(&mut events, XmppEventKind::AuthFailed, Duration::from_secs(5)).await;
        println!("AuthFailed after {:?}: {}", started.elapsed(), failed.text.unwrap());
        // The session ends instead of retrying until the deadline.
        loop {
            let e = events.recv().await.expect("Closed comes last");
            assert_ne!(e.kind, XmppEventKind::Online);
            assert_ne!(e.kind, XmppEventKind::ConnectFailed);
            if e.kind == XmppEventKind::Closed {
                break;
            }
        }
        assert!(started.elapsed() < Duration::from_secs(10));
    }

    /// A password changed (or a device token revoked) while online: the next
    /// reconnect is rejected and the session stops with AuthFailed instead
    /// of reconnecting forever (upstream issue #163).
    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn credentials_rejected_on_a_later_reconnect_stop_the_session() {
        let (tx, mut events, _) = start(config("alice@localhost", &crate::live_tests::dev_password()));
        wait_for(&mut events, XmppEventKind::Online).await;
        tx.send(Command::SetSecret(SaslSecret::password_plain("revoked"))).unwrap();
        tx.send(Command::ReconnectNow { force: true }).unwrap();
        wait_for(&mut events, XmppEventKind::Connecting).await;
        let failed = wait_for_in(&mut events, XmppEventKind::AuthFailed, Duration::from_secs(10)).await;
        println!("{}", failed.text.unwrap());
        wait_for(&mut events, XmppEventKind::Closed).await;
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn signs_in_pings_and_exchanges_a_message() {
        let (alice, mut alice_events, _) = start(config("alice@localhost", &crate::live_tests::dev_password()));
        let (bob, mut bob_events, _) = start(config("bob@localhost", &crate::live_tests::dev_password()));

        let online = wait_for(&mut alice_events, XmppEventKind::Online).await;
        println!("alice online as {:?}", online.jid);
        wait_for(&mut bob_events, XmppEventKind::Online).await;

        ping(&alice).await.unwrap();

        let id = format!("test-{}", std::process::id());
        let text = format!("hello from skylar-xmpp-core test {}", std::process::id());
        alice
            .send(Command::Send {
                id: id.clone(),
                to: Jid::new("bob@localhost").unwrap(),
                body: text.clone(),
            })
            .unwrap();
        loop {
            let m = wait_for(&mut bob_events, XmppEventKind::Message).await;
            if m.text.as_deref() == Some(text.as_str()) {
                assert!(m.jid.unwrap().starts_with("alice@localhost"));
                assert_eq!(m.id.as_deref(), Some(id.as_str()));
                break;
            }
        }
        // Server ack, then bob's client auto-sends a delivery receipt.
        let acked = wait_for(&mut alice_events, XmppEventKind::Acked).await;
        assert_eq!(acked.id.as_deref(), Some(id.as_str()));
        let delivered = wait_for(&mut alice_events, XmppEventKind::Delivered).await;
        assert_eq!(delivered.id.as_deref(), Some(id.as_str()));

        bob.send(Command::ChatState {
            to: Jid::new("alice@localhost").unwrap(),
            state: ChatState::Composing,
        })
        .unwrap();
        let typing = wait_for(&mut alice_events, XmppEventKind::ChatState).await;
        assert_eq!(typing.text.as_deref(), Some("composing"));

        bob.send(Command::Displayed {
            to: Jid::new("alice@localhost").unwrap(),
            id: id.clone(),
        })
        .unwrap();
        let read = wait_for(&mut alice_events, XmppEventKind::Displayed).await;
        assert_eq!(read.id.as_deref(), Some(id.as_str()));

        let payload = format!(r#"{{"t":"call_inv","room":"call-test-{}"}}"#, std::process::id());
        alice
            .send(Command::CallSignal {
                id: "call-1".into(),
                to: Jid::new("bob@localhost").unwrap(),
                payload: payload.clone(),
            })
            .unwrap();
        loop {
            let signal = wait_for(&mut bob_events, XmppEventKind::CallSignal).await;
            if signal.text.as_deref() == Some(payload.as_str()) {
                assert!(signal.jid.unwrap().starts_with("alice@localhost"));
                break;
            }
        }

        alice.send(Command::Close).unwrap();
        bob.send(Command::Close).unwrap();
        wait_for(&mut alice_events, XmppEventKind::Closed).await;
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn custom_payload_reaches_a_registered_namespace() {
        let mut bob_cfg = config("bob@localhost", &crate::live_tests::dev_password());
        bob_cfg.payload_namespaces = vec!["urn:skylar:test:0".into()];
        let (alice, mut alice_events, _) = start(config("alice@localhost", &crate::live_tests::dev_password()));
        let (bob, mut bob_events, _) = start(bob_cfg);
        wait_for(&mut alice_events, XmppEventKind::Online).await;
        wait_for(&mut bob_events, XmppEventKind::Online).await;

        let id = format!("p-{}", std::process::id());
        let xml = format!("<env xmlns='urn:skylar:test:0' n='{id}'><ct>AAEC</ct></env>");
        alice
            .send(Command::Payload {
                id: id.clone(),
                to: Jid::new("bob@localhost").unwrap(),
                payload: crate::payload::parse_payload(&xml).unwrap(),
                options: PayloadOptions {
                    store_hint: crate::StoreHint::Store,
                    outbox: true,
                    fallback_body: Some("This message is end-to-end encrypted.".into()),
                    encryption_name: Some("Skylar".into()),
                },
            })
            .unwrap();
        let got = loop {
            let e = wait_for(&mut bob_events, XmppEventKind::Payload).await;
            if e.id.as_deref() == Some(id.as_str()) {
                break e;
            }
        };
        assert_eq!(got.namespace.as_deref(), Some("urn:skylar:test:0"));
        let el: Element = got.text.unwrap().parse().unwrap();
        assert_eq!(el.attr("n"), Some(id.as_str()));
        assert_eq!(el.get_child("ct", "urn:skylar:test:0").unwrap().text(), "AAEC");
        let acked = wait_for(&mut alice_events, XmppEventKind::Acked).await;
        assert_eq!(acked.id.as_deref(), Some(id.as_str()));
        alice.send(Command::Close).unwrap();
        bob.send(Command::Close).unwrap();
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn answers_disco_info_and_unknown_requests() {
        let mut bob_cfg = config("bob@localhost", &crate::live_tests::dev_password());
        bob_cfg.resource = Some(format!("disco-{}", std::process::id()));
        let (alice, mut alice_events, _) = start(config("alice@localhost", &crate::live_tests::dev_password()));
        let (bob, mut bob_events, _) = start(bob_cfg);
        wait_for(&mut alice_events, XmppEventKind::Online).await;
        let bob_jid = wait_for(&mut bob_events, XmppEventKind::Online).await.jid.unwrap();

        // Ask bob's client (through the server) what it supports.
        let info = iq(&alice, Some(&bob_jid), IqKind::Get, "<query xmlns='http://jabber.org/protocol/disco#info'/>")
            .await
            .unwrap()
            .expect("disco#info result");
        let info = tokio_xmpp::parsers::disco::DiscoInfoResult::try_from(info).unwrap();
        println!("bob supports {:?}", info.features);
        assert_eq!(info.identities[0].category, "client");
        assert_eq!(info.identities[0].type_, "pc");
        assert!(info.features.contains("urn:xmpp:ping"));
        assert!(info.features.contains("urn:xmpp:receipts"));

        // Bob's client answers pings...
        iq(&alice, Some(&bob_jid), IqKind::Get, "<ping xmlns='urn:xmpp:ping'/>").await.unwrap();
        // ...and refuses what it does not know, instead of staying silent.
        let err = iq(&alice, Some(&bob_jid), IqKind::Get, "<query xmlns='jabber:iq:version'/>").await.unwrap_err();
        assert!(matches!(&err, IqError::Stanza { condition, .. } if condition == "service-unavailable"), "{err:?}");

        // The server's own disco#info works through the same API.
        let server = iq(&alice, Some("localhost"), IqKind::Get, "<query xmlns='http://jabber.org/protocol/disco#info'/>")
            .await
            .unwrap();
        assert!(server.is_some());
        alice.send(Command::Close).unwrap();
        bob.send(Command::Close).unwrap();
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn iq_to_a_missing_entity_is_a_typed_error() {
        let (tx, mut events, _) = start(config("alice@localhost", &crate::live_tests::dev_password()));
        wait_for(&mut events, XmppEventKind::Online).await;
        let err = iq(&tx, Some("nobody@localhost/none"), IqKind::Get, "<ping xmlns='urn:xmpp:ping'/>")
            .await
            .unwrap_err();
        println!("{err}");
        assert!(matches!(err, IqError::Stanza { .. }));
        tx.send(Command::Close).unwrap();
    }

    /// Reconnect now on a live link: the stream is cut and resumed
    /// (XEP-0198), nothing is lost, and the probe path leaves a healthy link
    /// alone.
    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn reconnect_now_resumes_the_stream() {
        let (tx, mut events, _) = start(config("alice@localhost", &crate::live_tests::dev_password()));
        let first = wait_for(&mut events, XmppEventKind::Online).await;
        assert!(!first.resumed);

        // Probe: the link answers, so nothing happens.
        tx.send(Command::ReconnectNow { force: false }).unwrap();
        tokio::time::sleep(Duration::from_secs(1)).await;
        ping(&tx).await.unwrap();

        tx.send(Command::ReconnectNow { force: true }).unwrap();
        wait_for(&mut events, XmppEventKind::Connecting).await;
        let started = Instant::now();
        let again = wait_for(&mut events, XmppEventKind::Online).await;
        println!("back online after {:?}, resumed={}", started.elapsed(), again.resumed);
        assert!(again.resumed, "XEP-0198 resumption");
        assert!(started.elapsed() < Duration::from_secs(5), "no backoff wait");
        ping(&tx).await.unwrap();
        tx.send(Command::Close).unwrap();
        wait_for(&mut events, XmppEventKind::Closed).await;
    }

    /// Messages restored from a previous run are sent on the first session,
    /// keep their id, and leave the outbox once acked.
    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn restored_outbox_is_sent_after_sign_in() {
        let (bob, mut bob_events, _) = start(config("bob@localhost", &crate::live_tests::dev_password()));
        wait_for(&mut bob_events, XmppEventKind::Online).await;

        let id = format!("restored-{}", std::process::id());
        let text = format!("sent from the outbox {}", std::process::id());
        let m = outgoing_chat(id.clone(), Jid::new("bob@localhost").unwrap(), text.clone());
        let entry = OutboxEntry::new(id.clone(), &m, now_ms());

        let (alice, mut alice_events, shared) = start(config("alice@localhost", &crate::live_tests::dev_password()));
        alice.send(Command::RestoreOutbox(vec![entry])).unwrap();
        wait_for(&mut alice_events, XmppEventKind::Online).await;
        let acked = wait_for(&mut alice_events, XmppEventKind::Acked).await;
        assert_eq!(acked.id.as_deref(), Some(id.as_str()));
        assert!(shared.outbox.lock().unwrap().is_empty());
        loop {
            let got = wait_for(&mut bob_events, XmppEventKind::Message).await;
            if got.text.as_deref() == Some(text.as_str()) {
                assert_eq!(got.id.as_deref(), Some(id.as_str()));
                break;
            }
        }
        alice.send(Command::Close).unwrap();
        bob.send(Command::Close).unwrap();
    }

    /// Direct TLS (XEP-0368) on 5223 with the dev server's self-signed
    /// certificate accepted through its pinned key. The pin is read from the
    /// server first (trust on first use, test only); a wrong pin must fail.
    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn direct_tls_with_pinned_key() {
        let port: u16 = std::env::var("SKYLAR_XMPP_TLS_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or(5223);
        let pin = crate::tls::tests_support::fetch_pin(&host(), port, "localhost").await;
        println!("dev server pin: {pin}");

        let mut cfg = config("alice@localhost", &crate::live_tests::dev_password());
        cfg.allow_plaintext = false;
        cfg.direct_tls = true;
        cfg.port = port;
        cfg.tls_pins = vec![pin];
        let (tx, mut events, _) = start(cfg.clone());
        wait_for(&mut events, XmppEventKind::Online).await;
        ping(&tx).await.unwrap();
        tx.send(Command::Close).unwrap();
        wait_for(&mut events, XmppEventKind::Closed).await;

        // A wrong pin: never online; the error names the pin mismatch.
        cfg.tls_pins = vec!["H3K41lmTIoPOlM9IQgRDs9avGnIdRuOi4oLo2OabmBI=".into()];
        cfg.connect_timeout_secs = 4;
        let (_tx, mut events, _) = start(cfg.clone());
        let failed = wait_for(&mut events, XmppEventKind::ConnectFailed).await;
        let text = failed.text.unwrap();
        println!("{text}");
        assert!(text.contains("pinned"), "{text}");

        // Without pins the self-signed certificate is not trusted.
        cfg.tls_pins.clear();
        let (_tx, mut events, _) = start(cfg);
        let failed = wait_for(&mut events, XmppEventKind::ConnectFailed).await;
        println!("{}", failed.text.unwrap());
    }

    /// STARTTLS on 5222 with the pinned key. The dev ejabberd does not offer
    /// STARTTLS on 5222 today; then the session must refuse to sign in in
    /// plain text (never send the password unencrypted) and say why.
    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn starttls_with_pinned_key() {
        let tls_port: u16 = std::env::var("SKYLAR_XMPP_TLS_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or(5223);
        let pin = crate::tls::tests_support::fetch_pin(&host(), tls_port, "localhost").await;
        let mut cfg = config("alice@localhost", &crate::live_tests::dev_password());
        cfg.allow_plaintext = false;
        cfg.tls_pins = vec![pin];
        cfg.connect_timeout_secs = 4;
        let (tx, mut events, _) = start(cfg);
        let outcome = loop {
            let e = events.recv().await.expect("session ended");
            if matches!(e.kind, XmppEventKind::Online | XmppEventKind::ConnectFailed) {
                break e;
            }
        };
        if outcome.kind == XmppEventKind::Online {
            ping(&tx).await.unwrap();
            tx.send(Command::Close).unwrap();
        } else {
            let text = outcome.text.unwrap();
            println!("server offers no STARTTLS: {text}");
            assert!(text.contains("no TLS available"), "{text}");
        }
        wait_for(&mut events, XmppEventKind::Closed).await;
    }
}
