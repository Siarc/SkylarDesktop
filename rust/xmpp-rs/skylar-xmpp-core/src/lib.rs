//! Skylar's XMPP client logic, built on tokio-xmpp.
//!
//! This crate holds everything about talking XMPP and nothing about any one
//! app platform: no Flutter, UniFFI or JNI types. Each app reaches it through
//! a thin binding layer (the desktop app through flutter_rust_bridge in
//! `skylar_bridge`; Android and iOS later through UniFFI) that only forwards
//! calls and events.
//!
//! Scope for now: sign in (password or per-device token, over STARTTLS or
//! direct TLS with optional pinned keys), keep the connection alive
//! (XEP-0198 resumption, our own reconnect with backoff and jitter, stop on
//! a rejected password or token, "reconnect now", an "unstable" signal),
//! answer every server request (ping, disco#info, errors for the rest),
//! general IQ requests with timeouts, an outbox that re-sends unacked
//! messages after a fresh session or a restart, presence, plain chat
//! messages with receipts (XEP-0184), read markers (XEP-0333) and typing
//! (XEP-0085), generic custom payloads (the carrier for the Skylar
//! encrypted envelope) and call signals; contacts (roster with versioning,
//! subscriptions, presence per device, last activity, vCard-temp profiles
//! and avatar hashes, blocking), multi-device and history (carbons, MAM
//! with RSM paging, stanza and origin ids, client state indication),
//! corrections, retractions, replies and reactions, HTTP upload slots,
//! service discovery and entity capabilities; group chats (XEP-0045 rooms
//! with automatic rejoin, occupants, room archives, configuration,
//! affiliations, mediated and direct invitations, XEP-0402 bookmarks).
//! Encryption is not part of this crate: it lives in the Skylar encryption
//! core, and XMPP only carries its payloads.
//!
//! Structure: `session.rs` is the public handle; `worker.rs` the connection
//! task; `connection.rs` transports, TLS and the reconnect policy;
//! `router.rs` incoming IQs and the feature modules (new protocol features
//! plug in there); `iq.rs` outgoing IQs; `outbox.rs`, `health.rs`,
//! `payload.rs` and `message.rs` the rest. One module per protocol area:
//! `roster.rs`, `presence.rs`, `vcard.rs`, `blocking.rs`, `carbons.rs`,
//! `mam.rs`, `edits.rs` (corrections, retractions, replies, reactions),
//! `disco.rs`, `upload.rs`, `muc.rs` (group chats) and `bookmarks.rs`.
//!
//! ```no_run
//! # async fn demo() -> anyhow::Result<()> {
//! use skylar_xmpp_core::{XmppConfig, XmppSession};
//!
//! let session = XmppSession::new(XmppConfig {
//!     jid: "alice@localhost".into(),
//!     password: "secret".into(),
//!     token: None,    // or Some(device token): X-OAUTH2 login
//!     resource: None, // or Some(device id): bind exactly this resource
//!     host: "192.168.1.10".into(),
//!     port: 5222,
//!     allow_plaintext: false,
//!     connect_timeout_secs: 20,
//!     ..XmppConfig::default()
//! });
//! session.restore_outbox(vec![])?; // unsent messages from the last run
//! session.start(|event| println!("{event:?}"))?; // starts connecting
//! let id = session.send_message("bob@localhost", "hi")?;
//! let rtt_ms = session.ping().await?;
//! session.close();
//! # Ok(()) }
//! ```

mod backoff;
mod blocking;
mod bookmarks;
mod carbons;
mod connection;
mod disco;
mod edits;
#[cfg(test)]
mod fixture_tests;
mod health;
mod iq;
#[cfg(test)]
mod live_tests;
#[cfg(test)]
mod live_stress_tests;
mod mam;
mod message;
mod muc;
mod outbox;
mod payload;
mod presence;
mod roster;
mod router;
mod session;
mod tls;
mod upload;
mod vcard;
mod worker;

pub use bookmarks::Bookmark;
pub use disco::{DiscoIdentity, DiscoInfo, DiscoItem};
pub use iq::{IqError, IqKind, DEFAULT_IQ_TIMEOUT};
pub use mam::{MamPage, MamQuery};
pub use muc::{JoinedRoom, Occupant, RoomConfig, RoomMember};
pub use outbox::OutboxEntry;
pub use payload::{PayloadOptions, StoreHint, MAX_PAYLOAD_BYTES};
pub use presence::{LastActivity, PresenceShow};
pub use roster::RosterItem;
pub use session::XmppSession;
pub use upload::{UploadHeader, UploadService, UploadSlot};
pub use vcard::VCard;

/// How to reach and sign in to the server.
///
/// Two ways to sign in: with the account `password` (the dev server today),
/// or with a per-device OAuth `token` that Skylar's server issues at phone
/// sign-in (SASL X-OAUTH2; revocable per device). Flat fields rather than
/// enums, so every binding layer maps them directly.
#[derive(Clone, Default)]
pub struct XmppConfig {
    /// Account, e.g. `alice@localhost` (bare JID, no resource).
    pub jid: String,
    /// Account password. Ignored when `token` is set.
    pub password: String,
    /// Per-device ejabberd OAuth token ("device pass"). When set, sign in
    /// with SASL X-OAUTH2 and only that; `password` is ignored.
    pub token: Option<String>,
    /// Resource to bind, e.g. the device id. When set, the session binds
    /// exactly this resource (a full JID `jid/resource`); when `None`, the
    /// server picks one.
    pub resource: Option<String>,
    /// Host or IP to connect to. Separate from the JID domain: the dev server
    /// uses domain `localhost` but is reached on the Mac's LAN IP.
    pub host: String,
    pub port: u16,
    /// Plain TCP without TLS. Only for the local dev server, which has a
    /// self-signed certificate. Never enable against a real server.
    pub allow_plaintext: bool,
    /// Give up if the first sign-in has not completed within this time.
    pub connect_timeout_secs: u32,
    /// TLS from the first byte (XEP-0368, usually port 5223) instead of
    /// STARTTLS. Cannot be combined with `allow_plaintext`.
    pub direct_tls: bool,
    /// Pinned server keys: SHA-256 of the certificate's SubjectPublicKeyInfo,
    /// base64 (optionally `sha256/…`) or hex. When not empty, the server
    /// certificate is accepted only if its key matches one of them, and the
    /// OS trust store is not used (a self-signed certificate works). Give
    /// the current and the next key to allow rotation. Needs TLS.
    pub tls_pins: Vec<String>,
    /// Time to wait for an IQ reply; 0 means [`DEFAULT_IQ_TIMEOUT`] (15 s).
    pub iq_timeout_secs: u32,
    /// Namespaces whose message payloads arrive as `Payload` events from the
    /// first moment of the session (more with `register_payload_namespace`).
    pub payload_namespaces: Vec<String>,
}

/// Never prints the password or token.
impl std::fmt::Debug for XmppConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let hidden = |set: bool| if set { "<hidden>" } else { "<none>" };
        f.debug_struct("XmppConfig")
            .field("jid", &self.jid)
            .field("password", &hidden(!self.password.is_empty()))
            .field("token", &hidden(self.token.is_some()))
            .field("resource", &self.resource)
            .field("host", &self.host)
            .field("port", &self.port)
            .field("allow_plaintext", &self.allow_plaintext)
            .field("connect_timeout_secs", &self.connect_timeout_secs)
            .field("direct_tls", &self.direct_tls)
            .field("tls_pins", &self.tls_pins)
            .field("iq_timeout_secs", &self.iq_timeout_secs)
            .field("payload_namespaces", &self.payload_namespaces)
            .finish()
    }
}


/// What happened. Each kind documents which [`XmppEvent`] fields it sets;
/// the rest keep their defaults.
///
/// Every message-derived event (`Message`, `Payload`, `CallSignal`,
/// `Correction`, `Retraction`, `Reaction`, `Delivered`, `Displayed`,
/// `ChatState`) also carries, when known: `origin_id` and `stanza_id`
/// (XEP-0359; the stanza id only when our own server assigned it), `to`,
/// `timestamp_ms` (XEP-0203 delay: offline storage, archive, carbons),
/// `carbon` and `outgoing` (XEP-0280 copies from our other devices).
///
/// Group messages (`Message`, `Payload`, `Correction`, `Retraction`,
/// `Reaction`, `ChatState` from a room) set `groupchat`, `room` (the
/// room's bare JID), `nick` (the sender's nick, also the resource of
/// `jid`) and `real_jid` (the sender's bare JID, when known); `stanza_id`
/// is then the room's archive id and `outgoing` marks our own message
/// reflected by the room (matched by origin id) or found in its archive.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum XmppEventKind {
    /// Connecting, or reconnecting after the link dropped. `text`, when set,
    /// says why the last attempt failed and when the next one follows.
    Connecting,
    /// Signed in. `jid` is the full bound JID (its resource is
    /// `XmppConfig::resource` when that was set), `resumed` tells whether a
    /// dropped stream was resumed (XEP-0198) rather than started fresh.
    /// After a fresh session, catch up with `XmppSession::catch_up` from the
    /// last stanza id seen.
    Online,
    /// The first sign-in did not complete within `connect_timeout_secs`, or
    /// the config is invalid; `text` says why. The session has stopped.
    ConnectFailed,
    /// A chat message with a body arrived. `jid` is the sender, `id` the
    /// message id, `text` the body. A reply (XEP-0461) sets `ref_id` (the
    /// message replied to) and `ref_jid` (its author, when given); its
    /// fallback quote is removed from `text`.
    Message,
    /// The server confirmed it stored our message `id` (XEP-0198 ack).
    Acked,
    /// The recipient's client confirmed delivery of our message `id`
    /// (XEP-0184).
    Delivered,
    /// The recipient displayed our message `id` and everything before it
    /// (XEP-0333). With `outgoing`, one of our other devices displayed the
    /// contact's (`to`) messages up to `id`.
    Displayed,
    /// The contact `jid` changed typing state; `text` is `composing`,
    /// `paused`, `active`, `inactive` or `gone` (XEP-0085).
    ChatState,
    /// Our message `id` could not be delivered: sending failed locally, the
    /// server bounced it (`type="error"`), or the outbox gave up on it.
    SendFailed,
    /// A contact's (or one of our own other devices') presence changed.
    /// `jid` is the full JID of the device, `available` whether it is
    /// online, `show` `chat`/`away`/`dnd`/`xa` (`None` for plain available),
    /// `text` the status message, `priority` its priority.
    Presence,
    /// The session ended (after `close()`, `ConnectFailed`, `AuthFailed` or
    /// `Replaced`).
    /// Always the last event.
    Closed,
    /// A call signal (ring, accept, decline, cancel, hang-up) arrived from
    /// `jid`. `id` is the message id, `text` the signal's payload exactly as
    /// the sender passed it to `send_call_signal`. The payload is opaque to
    /// this crate; the app defines and parses it.
    CallSignal,
    /// The server rejected the password or token, on the first sign-in or
    /// on any later reconnect (revoked device, changed password). `text`
    /// says why. The session stops instead of retrying; sign in again with
    /// new credentials.
    AuthFailed,
    /// The connection is unstable: `text` says why (server acks or replies
    /// late, or repeated drops). The session keeps going.
    Unstable,
    /// The connection is stable again after `Unstable`.
    Stable,
    /// A custom payload in a registered namespace arrived: `jid` is the
    /// sender, `id` the message id, `namespace` the payload's namespace and
    /// `text` the payload element as XML.
    Payload,
    /// The outbox (unacked outgoing messages) changed; read it with
    /// `XmppSession::outbox()` to persist it.
    OutboxChanged,
    /// The roster was fetched after a fresh sign-in; read it with
    /// `XmppSession::roster()`. `text` is the roster version, if the server
    /// versions rosters.
    RosterLoaded,
    /// One roster item was added, changed or removed (a roster push from
    /// the server, RFC 6121 §2.1.6). `jid` is the contact, `text` its name,
    /// `subscription` `none`/`to`/`from`/`both`, or `remove` when it was
    /// removed, `pending` our subscription request is unanswered, `items`
    /// its groups.
    RosterItem,
    /// `jid` asks to see our presence (`subscribe`); answer with
    /// `approve_subscription` or `deny_subscription`. `text` is the
    /// request's status message, if any.
    SubscriptionRequest,
    /// `jid` approved our subscription request (`subscribed`).
    Subscribed,
    /// `jid` denied our subscription request or cancelled our subscription
    /// (`unsubscribed`).
    Unsubscribed,
    /// `jid` stopped seeing our presence (`unsubscribe`).
    Unsubscribe,
    /// The avatar of `jid` (bare) changed (XEP-0153): `text` is the new
    /// SHA-1 of the photo in hex, or empty when the avatar was removed.
    /// Fetch it with `XmppSession::get_vcard`.
    AvatarChanged,
    /// Our blocklist gained `items` (XEP-0191 push, also from our own other
    /// devices).
    Blocked,
    /// `items` left our blocklist; empty `items` means everything was
    /// unblocked.
    Unblocked,
    /// A message was corrected (XEP-0308): `ref_id` is the id of the
    /// message replaced, `text` the new body, `id` this message's id.
    Correction,
    /// A message was retracted (XEP-0424): `ref_id` is its id.
    Retraction,
    /// The sender's reactions to message `ref_id` (XEP-0444): `items` holds
    /// all of them (an empty list removes their reactions).
    Reaction,
    /// Another session signed in with the same account and resource and
    /// the server closed ours (`<conflict/>` stream error, RFC 6120
    /// §4.9.3.3): usually the same device id running twice. `text` is the
    /// server's reason, if any. The session stops instead of reconnecting,
    /// so the two copies do not keep replacing each other; `Closed`
    /// follows. Start a new session only when the user asks.
    Replaced,
    /// We are in `room` (our self-presence arrived, XEP-0045 §7.2.3):
    /// after `join_room`, `create_room`, or the automatic rejoin after a
    /// fresh session. `nick` is our nick, `affiliation` and `role` ours,
    /// `items` the status codes (`201`: the room was created by this join),
    /// `text` the subject if already known. Catch up with
    /// `XmppSession::room_catch_up` after a rejoin.
    RoomJoined,
    /// Joining `room` failed, or a nick change was refused (then we stay
    /// in under the old nick). `nick` is the nick tried, `text` the error
    /// condition (`conflict`: nick taken; `registration-required`:
    /// members-only and we are not a member; `forbidden`: banned;
    /// `item-not-found`, `not-allowed`, `service-unavailable`...),
    /// `reason` the server's text.
    RoomJoinFailed,
    /// We are no longer in `room`. `text` says why: `left` (we left),
    /// `kicked`, `banned`, `affiliation` (removed from a members-only room),
    /// `members-only` (the room became members-only), `destroyed`,
    /// `shutdown` or `error`. `reason` is the reason given, `to` who did
    /// it (nick or JID, if the room says), `ref_jid` the alternative room
    /// of a destroyed one. The room is not rejoined.
    RoomLeft,
    /// Someone in `room` came, changed or went. `jid` is their occupant JID
    /// (`room/nick`), `nick`, `real_jid` their bare JID (rooms are
    /// non-anonymous), `affiliation`, `role`, `show`, `available` whether
    /// they are in the room, `items` status codes (`303`: nick change, with
    /// the new nick in `text`; `307` kicked; `301` banned; `110` ourselves),
    /// `reason` a kick or ban reason. Also sent for ourselves.
    Occupant,
    /// The subject of `room` is `text` (empty: none), set by `nick`.
    RoomSubject,
    /// An invitation to `room` from `jid` (bare). `namespace` says which
    /// kind: `jabber:x:conference` (XEP-0249, direct) or
    /// `http://jabber.org/protocol/muc#user` (XEP-0045, through the room).
    /// `reason` is the inviter's message.
    RoomInvite,
    /// `jid` declined our invitation to `room`; `reason` says why.
    RoomInviteDeclined,
    /// `room` changed its configuration or logging; `items` holds the
    /// status codes (`104`, `170`-`173`).
    RoomConfigChanged,
    /// The affiliation of `real_jid` in `room` changed to `affiliation`
    /// (a member added or removed while not in the room).
    RoomAffiliation,
    /// A bookmark (XEP-0402) was added or changed on one of our devices:
    /// `room`, `text` its name, `nick`, `autojoin`.
    Bookmark,
    /// The bookmark of `room` was removed (`room` empty: all of them).
    BookmarkRemoved,
}

/// Flat event struct (rather than an enum with data) so every binding layer
/// can map it without generated enum code. Which fields are set depends on
/// the kind (see [`XmppEventKind`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XmppEvent {
    pub kind: XmppEventKind,
    pub jid: Option<String>,
    pub id: Option<String>,
    pub text: Option<String>,
    pub resumed: bool,
    pub available: bool,
    /// The payload namespace (`Payload` events only).
    pub namespace: Option<String>,
    /// The message's recipient: for our own messages (`outgoing`), the
    /// contact it went to.
    pub to: Option<String>,
    /// XEP-0359 stanza id assigned by our own server (the archive id); use
    /// it to deduplicate and as the catch-up point for MAM.
    pub stanza_id: Option<String>,
    /// XEP-0359 origin id: the sender's own id for the message.
    pub origin_id: Option<String>,
    /// A copy from another of our devices (XEP-0280 carbon).
    pub carbon: bool,
    /// Sent by our own account (a sent carbon, or our message in the
    /// archive) rather than received.
    pub outgoing: bool,
    /// When the message was originally sent, in Unix milliseconds
    /// (XEP-0203), for delayed messages: offline storage, archive, carbons.
    pub timestamp_ms: Option<u64>,
    /// The message this one refers to: corrected, retracted, reacted to or
    /// replied to.
    pub ref_id: Option<String>,
    /// The author of the message replied to (XEP-0461), when given.
    pub ref_jid: Option<String>,
    /// Reaction emojis, roster groups or blocked JIDs, by kind.
    pub items: Vec<String>,
    /// Presence `show`: `chat`, `away`, `dnd` or `xa`.
    pub show: Option<String>,
    /// Presence priority.
    pub priority: i32,
    /// Roster subscription: `none`, `to`, `from`, `both` or `remove`.
    pub subscription: Option<String>,
    /// Roster: our subscription request to this contact is pending.
    pub pending: bool,
    /// The room (bare JID) of a group event.
    pub room: Option<String>,
    /// A nick in a room: the sender of a group message, an occupant, ours.
    pub nick: Option<String>,
    /// The real bare JID behind a nick.
    pub real_jid: Option<String>,
    /// Room affiliation: `owner`, `admin`, `member`, `outcast`, `none`.
    pub affiliation: Option<String>,
    /// Room role: `moderator`, `participant`, `visitor`, `none`.
    pub role: Option<String>,
    /// A message sent to a room (type `groupchat`).
    pub groupchat: bool,
    /// The reason given for a kick, ban, invitation, decline or error.
    pub reason: Option<String>,
    /// Bookmark: join the room automatically.
    pub autojoin: bool,
}

impl XmppEvent {
    pub fn new(kind: XmppEventKind) -> Self {
        Self {
            kind,
            jid: None,
            id: None,
            text: None,
            resumed: false,
            available: false,
            namespace: None,
            to: None,
            stanza_id: None,
            origin_id: None,
            carbon: false,
            outgoing: false,
            timestamp_ms: None,
            ref_id: None,
            ref_jid: None,
            items: Vec::new(),
            show: None,
            priority: 0,
            subscription: None,
            pending: false,
            room: None,
            nick: None,
            real_jid: None,
            affiliation: None,
            role: None,
            groupchat: false,
            reason: None,
            autojoin: false,
        }
    }

    pub(crate) fn with_text(kind: XmppEventKind, text: impl Into<String>) -> Self {
        let mut e = Self::new(kind);
        e.text = Some(text.into());
        e
    }

    pub(crate) fn with_id(kind: XmppEventKind, id: impl Into<String>) -> Self {
        let mut e = Self::new(kind);
        e.id = Some(id.into());
        e
    }

    pub(crate) fn with_jid(kind: XmppEventKind, jid: impl Into<String>) -> Self {
        let mut e = Self::new(kind);
        e.jid = Some(jid.into());
        e
    }
}
