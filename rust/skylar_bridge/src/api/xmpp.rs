//! Dart binding for the XMPP client. All XMPP logic lives in
//! `skylar-xmpp-core` (rust/xmpp-rs/skylar-xmpp-core), which Android and iOS
//! share; this file only forwards calls and events across flutter_rust_bridge.
//! Keep the types here field-for-field equal to the core's, so the Dart API
//! stays stable when the core changes inside.
//!
//! Dart usage:
//!   final session = XmppSession(config: ...);
//!   session.restoreOutbox(entries: saved);   // optional, before events()
//!   session.events().listen(...);            // starts connecting
//!   await session.ping();
//!   session.reconnectNow();                  // on an OS network change
//!   session.close();

use std::time::Duration;

use flutter_rust_bridge::frb;
use skylar_xmpp_core as core;

use crate::frb_generated::StreamSink;

/// How to reach and sign in to the server.
///
/// Sign in with the account `password` (dev server), or with the per-device
/// OAuth `token` Skylar's server issues at phone sign-in (SASL X-OAUTH2).
pub struct XmppConfig {
    /// Account, e.g. `alice@localhost` (bare JID, no resource).
    pub jid: String,
    /// Account password. Ignored when `token` is set.
    pub password: String,
    /// Per-device ejabberd OAuth token ("device pass"). When set, sign in
    /// with SASL X-OAUTH2 only; `password` is ignored.
    pub token: Option<String>,
    /// Resource to bind, e.g. the device id. When set, the session binds
    /// exactly this resource; when null, the server picks one.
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
    /// Pinned server keys (SHA-256 of the certificate's SubjectPublicKeyInfo,
    /// base64 or hex). When not empty, only a certificate with one of these
    /// keys is accepted and the OS trust store is not used.
    pub tls_pins: Vec<String>,
    /// Time to wait for an IQ reply; 0 means 15 s.
    pub iq_timeout_secs: u32,
    /// Namespaces whose message payloads arrive as `payload` events from the
    /// first moment of the session.
    pub payload_namespaces: Vec<String>,
}

impl From<XmppConfig> for core::XmppConfig {
    fn from(c: XmppConfig) -> Self {
        core::XmppConfig {
            jid: c.jid,
            password: c.password,
            token: c.token,
            resource: c.resource,
            host: c.host,
            port: c.port,
            allow_plaintext: c.allow_plaintext,
            connect_timeout_secs: c.connect_timeout_secs,
            direct_tls: c.direct_tls,
            tls_pins: c.tls_pins,
            iq_timeout_secs: c.iq_timeout_secs,
            payload_namespaces: c.payload_namespaces,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum XmppEventKind {
    /// Connecting, or reconnecting after the link dropped. `text`, when set,
    /// says why the last attempt failed and when the next one follows.
    Connecting,
    /// Signed in. `jid` is the full bound JID (its resource is
    /// `XmppConfig::resource` when that was set), `resumed` tells whether a
    /// dropped stream was resumed (XEP-0198) rather than started fresh.
    Online,
    /// The first sign-in did not complete in time, or the config is invalid;
    /// `text` says why. The session has stopped.
    ConnectFailed,
    /// A chat message with a body arrived. `jid` is the sender, `id` the
    /// message id, `text` the body.
    Message,
    /// The server confirmed it stored our message `id` (XEP-0198 ack).
    Acked,
    /// The recipient's client confirmed delivery of our message `id`
    /// (XEP-0184).
    Delivered,
    /// The recipient displayed our message `id` and everything before it
    /// (XEP-0333).
    Displayed,
    /// The contact `jid` changed typing state; `text` is `composing`,
    /// `paused`, `active`, `inactive` or `gone` (XEP-0085).
    ChatState,
    /// Our message `id` could not be delivered: sending failed locally, the
    /// server bounced it, or the outbox gave up on it.
    SendFailed,
    /// A contact's presence changed. `jid` is the contact.
    Presence,
    /// The session ended (after `close()`, `ConnectFailed`, `AuthFailed` or
    /// `Replaced`). Always the last event.
    Closed,
    /// A call signal arrived from `jid`; `text` is its payload, exactly as
    /// sent with `send_call_signal`.
    CallSignal,
    /// The server rejected the password or token, at the first sign-in or
    /// any later reconnect (revoked device). `text` says why. The session
    /// stops; sign in again with new credentials.
    AuthFailed,
    /// The connection is unstable (`text` says why); the session goes on.
    Unstable,
    /// Stable again after `Unstable`.
    Stable,
    /// A custom payload in a registered namespace: `jid` sender, `id`
    /// message id, `namespace`, and `text` the element as XML.
    Payload,
    /// The outbox changed; read `outbox()` to persist it.
    OutboxChanged,
    /// The roster was fetched after a fresh sign-in; read it with
    /// `roster()`. `text` is the roster version, if the server versions
    /// rosters.
    RosterLoaded,
    /// One roster item was added, changed or removed (roster push). `jid` is
    /// the contact, `text` its name, `subscription` `none`/`to`/`from`/
    /// `both`, or `remove` when it was removed, `pending` our subscription
    /// request is unanswered, `items` its groups.
    RosterItem,
    /// `jid` asks to see our presence; answer with `approve_subscription`
    /// or `deny_subscription`. `text` is the request's status message.
    SubscriptionRequest,
    /// `jid` approved our subscription request.
    Subscribed,
    /// `jid` denied our subscription request or cancelled our subscription.
    Unsubscribed,
    /// `jid` stopped seeing our presence.
    Unsubscribe,
    /// The avatar of `jid` (bare) changed (XEP-0153): `text` is the new
    /// SHA-1 of the photo in hex, or empty when it was removed. Fetch it
    /// with `get_vcard`.
    AvatarChanged,
    /// Our blocklist gained `items` (also from our other devices).
    Blocked,
    /// `items` left our blocklist; empty `items` means everyone.
    Unblocked,
    /// A message was corrected (XEP-0308): `ref_id` is the id of the
    /// message replaced, `text` the new body, `id` this message's id.
    Correction,
    /// A message was retracted (XEP-0424): `ref_id` is its id.
    Retraction,
    /// The sender's reactions to message `ref_id` (XEP-0444): `items` holds
    /// all of them (an empty list removes their reactions).
    Reaction,
    /// Another session signed in with the same account and resource (the
    /// same device id running twice) and the server closed ours. `text` is
    /// the server's reason, if any. The session stops instead of taking the
    /// resource back; `Closed` follows.
    Replaced,
    /// We are in `room` (self-presence): after `join_room`, `create_room`
    /// or the automatic rejoin after a fresh session. `nick`,
    /// `affiliation`, `role` are ours; `items` the status codes (`201`:
    /// created by this join); `text` the subject if known. Catch up with
    /// `room_catch_up` after a rejoin.
    RoomJoined,
    /// Joining `room` (or a nick change) failed: `text` is the condition
    /// (`conflict`, `registration-required`, `forbidden`...), `nick` the
    /// nick tried, `reason` the server's text.
    RoomJoinFailed,
    /// We are no longer in `room`: `text` is `left`, `kicked`, `banned`,
    /// `affiliation`, `members-only`, `destroyed`, `shutdown` or `error`;
    /// `reason` the reason, `to` the actor, `ref_jid` a destroyed room's
    /// replacement.
    RoomLeft,
    /// Someone in `room` came, changed or went: `jid` (`room/nick`),
    /// `nick`, `real_jid`, `affiliation`, `role`, `show`, `available`,
    /// `items` status codes (`303` nick change with the new nick in
    /// `text`), `reason`.
    Occupant,
    /// The subject of `room` is `text`, set by `nick`.
    RoomSubject,
    /// An invitation to `room` from `jid`; `namespace` is
    /// `jabber:x:conference` (direct) or `http://jabber.org/protocol/muc#user`
    /// (through the room); `reason` the inviter's message.
    RoomInvite,
    /// `jid` declined our invitation to `room`.
    RoomInviteDeclined,
    /// `room` changed its configuration; `items` the status codes.
    RoomConfigChanged,
    /// The affiliation of `real_jid` in `room` is now `affiliation`.
    RoomAffiliation,
    /// A bookmark was added or changed: `room`, `text` (name), `nick`,
    /// `autojoin`.
    Bookmark,
    /// The bookmark of `room` was removed (no `room`: all of them).
    BookmarkRemoved,
}

impl From<core::XmppEventKind> for XmppEventKind {
    fn from(k: core::XmppEventKind) -> Self {
        use core::XmppEventKind as K;
        match k {
            K::Connecting => Self::Connecting,
            K::Online => Self::Online,
            K::ConnectFailed => Self::ConnectFailed,
            K::Message => Self::Message,
            K::Acked => Self::Acked,
            K::Delivered => Self::Delivered,
            K::Displayed => Self::Displayed,
            K::ChatState => Self::ChatState,
            K::SendFailed => Self::SendFailed,
            K::Presence => Self::Presence,
            K::Closed => Self::Closed,
            K::CallSignal => Self::CallSignal,
            K::AuthFailed => Self::AuthFailed,
            K::Unstable => Self::Unstable,
            K::Stable => Self::Stable,
            K::Payload => Self::Payload,
            K::OutboxChanged => Self::OutboxChanged,
            K::RosterLoaded => Self::RosterLoaded,
            K::RosterItem => Self::RosterItem,
            K::SubscriptionRequest => Self::SubscriptionRequest,
            K::Subscribed => Self::Subscribed,
            K::Unsubscribed => Self::Unsubscribed,
            K::Unsubscribe => Self::Unsubscribe,
            K::AvatarChanged => Self::AvatarChanged,
            K::Blocked => Self::Blocked,
            K::Unblocked => Self::Unblocked,
            K::Correction => Self::Correction,
            K::Retraction => Self::Retraction,
            K::Reaction => Self::Reaction,
            K::Replaced => Self::Replaced,
            K::RoomJoined => Self::RoomJoined,
            K::RoomJoinFailed => Self::RoomJoinFailed,
            K::RoomLeft => Self::RoomLeft,
            K::Occupant => Self::Occupant,
            K::RoomSubject => Self::RoomSubject,
            K::RoomInvite => Self::RoomInvite,
            K::RoomInviteDeclined => Self::RoomInviteDeclined,
            K::RoomConfigChanged => Self::RoomConfigChanged,
            K::RoomAffiliation => Self::RoomAffiliation,
            K::Bookmark => Self::Bookmark,
            K::BookmarkRemoved => Self::BookmarkRemoved,
        }
    }
}

/// Flat event struct (rather than an enum with data) so the Dart side needs
/// no code generation beyond flutter_rust_bridge.
#[frb]
#[derive(Debug, Clone)]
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
    /// it to deduplicate and as the catch-up point for `catch_up`.
    pub stanza_id: Option<String>,
    /// XEP-0359 origin id: the sender's own id for the message.
    pub origin_id: Option<String>,
    /// A copy from another of our devices (XEP-0280 carbon).
    #[frb(default = false)]
    pub carbon: bool,
    /// Sent by our own account (a sent carbon, or our message in the
    /// archive) rather than received.
    #[frb(default = false)]
    pub outgoing: bool,
    /// When a delayed message (offline storage, archive, carbon) was
    /// originally sent, in Unix milliseconds (XEP-0203).
    pub timestamp_ms: Option<u64>,
    /// The message this one refers to: corrected, retracted, reacted to or
    /// replied to.
    pub ref_id: Option<String>,
    /// The author of the message replied to (XEP-0461), when given.
    pub ref_jid: Option<String>,
    /// Reaction emojis, roster groups or blocked JIDs, by kind.
    #[frb(default = "const []")]
    pub items: Vec<String>,
    /// Presence `show`: `chat`, `away`, `dnd` or `xa`.
    pub show: Option<String>,
    /// Presence priority.
    #[frb(default = 0)]
    pub priority: i32,
    /// Roster subscription: `none`, `to`, `from`, `both` or `remove`.
    pub subscription: Option<String>,
    /// Roster: our subscription request to this contact is pending.
    #[frb(default = false)]
    pub pending: bool,
    /// The room (bare JID) of a group event.
    pub room: Option<String>,
    /// A nick in a room: a group message's sender, an occupant, ours.
    pub nick: Option<String>,
    /// The real bare JID behind a nick.
    pub real_jid: Option<String>,
    /// Room affiliation: `owner`, `admin`, `member`, `outcast`, `none`.
    pub affiliation: Option<String>,
    /// Room role: `moderator`, `participant`, `visitor`, `none`.
    pub role: Option<String>,
    /// A group message (type `groupchat`): `room`, `nick` and `real_jid`
    /// are set, `stanza_id` is the room's archive id, `outgoing` marks
    /// our own reflected message.
    #[frb(default = false)]
    pub groupchat: bool,
    /// The reason given for a kick, ban, invitation, decline or error.
    pub reason: Option<String>,
    /// Bookmark: join the room automatically.
    #[frb(default = false)]
    pub autojoin: bool,
}

impl From<core::XmppEvent> for XmppEvent {
    fn from(e: core::XmppEvent) -> Self {
        XmppEvent {
            kind: e.kind.into(),
            jid: e.jid,
            id: e.id,
            text: e.text,
            resumed: e.resumed,
            available: e.available,
            namespace: e.namespace,
            to: e.to,
            stanza_id: e.stanza_id,
            origin_id: e.origin_id,
            carbon: e.carbon,
            outgoing: e.outgoing,
            timestamp_ms: e.timestamp_ms,
            ref_id: e.ref_id,
            ref_jid: e.ref_jid,
            items: e.items,
            show: e.show,
            priority: e.priority,
            subscription: e.subscription,
            pending: e.pending,
            room: e.room,
            nick: e.nick,
            real_jid: e.real_jid,
            affiliation: e.affiliation,
            role: e.role,
            groupchat: e.groupchat,
            reason: e.reason,
            autojoin: e.autojoin,
        }
    }
}

/// A room we are in or joining.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JoinedRoom {
    /// The room's bare JID.
    pub room: String,
    /// Our nick.
    pub nick: String,
    /// Our affiliation: `owner`, `admin`, `member`, `none`.
    pub affiliation: String,
    /// Our role: `moderator`, `participant`, `visitor`.
    pub role: String,
    /// The join created the room.
    pub created: bool,
    pub subject: Option<String>,
    /// The join completed (false while joining or rejoining).
    pub joined: bool,
}

impl From<core::JoinedRoom> for JoinedRoom {
    fn from(r: core::JoinedRoom) -> Self {
        JoinedRoom {
            room: r.room,
            nick: r.nick,
            affiliation: r.affiliation,
            role: r.role,
            created: r.created,
            subject: r.subject,
            joined: r.joined,
        }
    }
}

/// Someone in a room.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Occupant {
    pub nick: String,
    /// `room/nick`.
    pub jid: String,
    /// Their real bare JID.
    pub real_jid: Option<String>,
    pub affiliation: String,
    pub role: String,
    pub show: Option<String>,
}

impl From<core::Occupant> for Occupant {
    fn from(o: core::Occupant) -> Self {
        Occupant {
            nick: o.nick,
            jid: o.jid,
            real_jid: o.real_jid,
            affiliation: o.affiliation,
            role: o.role,
            show: o.show,
        }
    }
}

/// An entry of a room's affiliation list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RoomMember {
    /// Bare JID.
    pub jid: String,
    /// `owner`, `admin`, `member` or `outcast`.
    pub affiliation: String,
    pub nick: Option<String>,
}

impl From<core::RoomMember> for RoomMember {
    fn from(m: core::RoomMember) -> Self {
        RoomMember {
            jid: m.jid,
            affiliation: m.affiliation,
            nick: m.nick,
        }
    }
}

/// Room settings. `None` leaves a setting unchanged when writing and means
/// "not offered" when reading.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RoomConfig {
    pub name: Option<String>,
    pub description: Option<String>,
    pub persistent: Option<bool>,
    pub members_only: Option<bool>,
    /// Everyone sees real JIDs.
    pub non_anonymous: Option<bool>,
    /// The room keeps an archive (MAM).
    pub archiving: Option<bool>,
    pub allow_invites: Option<bool>,
    /// Listed in the room directory.
    pub public: Option<bool>,
    pub change_subject: Option<bool>,
    /// `Some("")` removes the password.
    pub password: Option<String>,
}

impl RoomConfig {
    /// The settings Skylar groups use: persistent, members-only,
    /// non-anonymous, archived, unlisted, invites and subject by owners.
    #[frb(sync)]
    pub fn skylar_group(name: Option<String>) -> RoomConfig {
        core::RoomConfig::skylar_group(name).into()
    }
}

impl From<core::RoomConfig> for RoomConfig {
    fn from(c: core::RoomConfig) -> Self {
        RoomConfig {
            name: c.name,
            description: c.description,
            persistent: c.persistent,
            members_only: c.members_only,
            non_anonymous: c.non_anonymous,
            archiving: c.archiving,
            allow_invites: c.allow_invites,
            public: c.public,
            change_subject: c.change_subject,
            password: c.password,
        }
    }
}

impl From<RoomConfig> for core::RoomConfig {
    fn from(c: RoomConfig) -> Self {
        core::RoomConfig {
            name: c.name,
            description: c.description,
            persistent: c.persistent,
            members_only: c.members_only,
            non_anonymous: c.non_anonymous,
            archiving: c.archiving,
            allow_invites: c.allow_invites,
            public: c.public,
            change_subject: c.change_subject,
            password: c.password,
        }
    }
}

/// A bookmarked room (XEP-0402).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Bookmark {
    /// The room's bare JID.
    pub jid: String,
    pub name: Option<String>,
    pub nick: Option<String>,
    pub autojoin: bool,
    pub password: Option<String>,
}

impl From<core::Bookmark> for Bookmark {
    fn from(b: core::Bookmark) -> Self {
        Bookmark {
            jid: b.jid,
            name: b.name,
            nick: b.nick,
            autojoin: b.autojoin,
            password: b.password,
        }
    }
}

impl From<Bookmark> for core::Bookmark {
    fn from(b: Bookmark) -> Self {
        core::Bookmark {
            jid: b.jid,
            name: b.name,
            nick: b.nick,
            autojoin: b.autojoin,
            password: b.password,
        }
    }
}

/// One roster contact (RFC 6121).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RosterItem {
    /// The contact's bare JID.
    pub jid: String,
    pub name: Option<String>,
    /// `none`, `to` (we see them), `from` (they see us) or `both`.
    pub subscription: String,
    /// Our subscription request is unanswered.
    pub pending: bool,
    pub groups: Vec<String>,
    /// Pre-approved: they may subscribe without asking.
    pub approved: bool,
}

impl From<core::RosterItem> for RosterItem {
    fn from(i: core::RosterItem) -> Self {
        RosterItem {
            jid: i.jid,
            name: i.name,
            subscription: i.subscription,
            pending: i.pending,
            groups: i.groups,
            approved: i.approved,
        }
    }
}

/// Our availability, as contacts see it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PresenceShow {
    Available,
    /// Free to chat.
    Chat,
    Away,
    /// Do not disturb.
    Dnd,
    /// Away for a long time.
    Xa,
    /// Offline for contacts while still signed in.
    Unavailable,
}

impl From<PresenceShow> for core::PresenceShow {
    fn from(s: PresenceShow) -> Self {
        match s {
            PresenceShow::Available => core::PresenceShow::Available,
            PresenceShow::Chat => core::PresenceShow::Chat,
            PresenceShow::Away => core::PresenceShow::Away,
            PresenceShow::Dnd => core::PresenceShow::Dnd,
            PresenceShow::Xa => core::PresenceShow::Xa,
            PresenceShow::Unavailable => core::PresenceShow::Unavailable,
        }
    }
}

/// XEP-0012 answer: seconds since the contact went offline (bare JID) or
/// the device's idle time (full JID), with the last status message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LastActivity {
    pub seconds: u64,
    pub status: Option<String>,
}

impl From<core::LastActivity> for LastActivity {
    fn from(l: core::LastActivity) -> Self {
        LastActivity {
            seconds: l.seconds,
            status: l.status,
        }
    }
}

/// The vCard-temp fields Skylar uses (XEP-0054); others are kept on update.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VCard {
    pub full_name: Option<String>,
    pub nickname: Option<String>,
    /// MIME type of `photo`, e.g. `image/jpeg`.
    pub photo_type: Option<String>,
    /// The avatar image (at most 48 KiB); empty or null removes it.
    pub photo: Option<Vec<u8>>,
}

impl From<core::VCard> for VCard {
    fn from(c: core::VCard) -> Self {
        VCard {
            full_name: c.full_name,
            nickname: c.nickname,
            photo_type: c.photo_type,
            photo: c.photo,
        }
    }
}

impl From<VCard> for core::VCard {
    fn from(c: VCard) -> Self {
        core::VCard {
            full_name: c.full_name,
            nickname: c.nickname,
            photo_type: c.photo_type,
            photo: c.photo,
        }
    }
}

/// One archive (XEP-0313) query; RSM paging with `after`/`before`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MamQuery {
    /// Only messages with this contact (bare JID); null for everything.
    pub with: Option<String>,
    /// Only messages from this time on (Unix milliseconds).
    pub start_ms: Option<u64>,
    /// Only messages up to this time (Unix milliseconds).
    pub end_ms: Option<u64>,
    /// The page after this archive id (the previous page's `last`).
    pub after: Option<String>,
    /// The page before this archive id; an empty string asks for the
    /// newest page.
    pub before: Option<String>,
    /// Page size; 0 means 50, at most 250.
    pub max: u32,
}

impl From<MamQuery> for core::MamQuery {
    fn from(q: MamQuery) -> Self {
        core::MamQuery {
            with: q.with,
            start_ms: q.start_ms,
            end_ms: q.end_ms,
            after: q.after,
            before: q.before,
            max: q.max,
        }
    }
}

/// One page of archived messages, oldest first. The messages are ordinary
/// events (`Message`, `Payload`, `Correction`, ...) with `stanza_id` and
/// `timestamp_ms` set.
#[derive(Debug, Clone)]
pub struct MamPage {
    pub query_id: String,
    /// The archive has nothing more in this direction.
    pub complete: bool,
    /// Archive id of the first and last result, for the next page.
    pub first: Option<String>,
    pub last: Option<String>,
    /// Total number of matching messages, when the server says.
    pub count: Option<u32>,
    pub messages: Vec<XmppEvent>,
}

impl From<core::MamPage> for MamPage {
    fn from(p: core::MamPage) -> Self {
        MamPage {
            query_id: p.query_id,
            complete: p.complete,
            first: p.first,
            last: p.last,
            count: p.count,
            messages: p.messages.into_iter().map(Into::into).collect(),
        }
    }
}

/// One disco#info identity, e.g. `server`/`im` or `store`/`file`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoIdentity {
    pub category: String,
    pub kind: String,
    pub name: Option<String>,
}

/// What an entity is and supports (XEP-0030).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoInfo {
    pub identities: Vec<DiscoIdentity>,
    pub features: Vec<String>,
    /// Data form fields (XEP-0128) as `FORM_TYPE#var=value`.
    pub extensions: Vec<String>,
}

impl From<core::DiscoInfo> for DiscoInfo {
    fn from(i: core::DiscoInfo) -> Self {
        DiscoInfo {
            identities: i
                .identities
                .into_iter()
                .map(|d| DiscoIdentity {
                    category: d.category,
                    kind: d.kind,
                    name: d.name,
                })
                .collect(),
            features: i.features,
            extensions: i.extensions,
        }
    }
}

/// One disco#items entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoItem {
    pub jid: String,
    pub node: Option<String>,
    pub name: Option<String>,
}

impl From<core::DiscoItem> for DiscoItem {
    fn from(i: core::DiscoItem) -> Self {
        DiscoItem {
            jid: i.jid,
            node: i.node,
            name: i.name,
        }
    }
}

/// The server's HTTP upload service (XEP-0363).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UploadService {
    pub jid: String,
    /// Largest file it accepts, in bytes, when it says.
    pub max_file_size: Option<u64>,
}

impl From<core::UploadService> for UploadService {
    fn from(s: core::UploadService) -> Self {
        UploadService {
            jid: s.jid,
            max_file_size: s.max_file_size,
        }
    }
}

/// A header to send with the upload PUT.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UploadHeader {
    pub name: String,
    pub value: String,
}

/// Where to PUT a file and where it can be fetched afterwards.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UploadSlot {
    pub put_url: String,
    pub headers: Vec<UploadHeader>,
    pub get_url: String,
}

impl From<core::UploadSlot> for UploadSlot {
    fn from(s: core::UploadSlot) -> Self {
        UploadSlot {
            put_url: s.put_url,
            headers: s
                .headers
                .into_iter()
                .map(|h| UploadHeader {
                    name: h.name,
                    value: h.value,
                })
                .collect(),
            get_url: s.get_url,
        }
    }
}

/// One unacknowledged outgoing message, to persist across restarts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboxEntry {
    pub id: String,
    pub to: String,
    /// The complete `<message/>` stanza as XML.
    pub stanza: String,
    /// When it was first queued, in Unix milliseconds.
    pub created_ms: u64,
    pub attempts: u32,
}

impl From<core::OutboxEntry> for OutboxEntry {
    fn from(e: core::OutboxEntry) -> Self {
        OutboxEntry {
            id: e.id,
            to: e.to,
            stanza: e.stanza,
            created_ms: e.created_ms,
            attempts: e.attempts,
        }
    }
}

impl From<OutboxEntry> for core::OutboxEntry {
    fn from(e: OutboxEntry) -> Self {
        core::OutboxEntry {
            id: e.id,
            to: e.to,
            stanza: e.stanza,
            created_ms: e.created_ms,
            attempts: e.attempts,
        }
    }
}

/// XEP-0334 message processing hint for a payload message.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StoreHint {
    /// The server's own rules.
    None,
    /// Store even without a body (offline storage and archive).
    Store,
    /// Never store; online resources only.
    NoStore,
    /// Offline delivery, but not in the archive.
    NoPermanentStore,
}

impl From<StoreHint> for core::StoreHint {
    fn from(h: StoreHint) -> Self {
        match h {
            StoreHint::None => core::StoreHint::None,
            StoreHint::Store => core::StoreHint::Store,
            StoreHint::NoStore => core::StoreHint::NoStore,
            StoreHint::NoPermanentStore => core::StoreHint::NoPermanentStore,
        }
    }
}

/// How to send a custom payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PayloadOptions {
    pub store_hint: StoreHint,
    /// Keep it in the outbox until the server acks it (re-sent after a
    /// fresh session or a restart). Off for time-critical signals.
    pub outbox: bool,
    /// A fixed plain `<body>` for clients that don't understand the
    /// payload; it must say nothing about the content.
    pub fallback_body: Option<String>,
    /// Adds an XEP-0380 `<encryption>` element with this name and the
    /// payload's namespace.
    pub encryption_name: Option<String>,
}

impl From<PayloadOptions> for core::PayloadOptions {
    fn from(o: PayloadOptions) -> Self {
        core::PayloadOptions {
            store_hint: o.store_hint.into(),
            outbox: o.outbox,
            fallback_body: o.fallback_body,
            encryption_name: o.encryption_name,
        }
    }
}

/// `get` reads, `set` changes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IqKind {
    Get,
    Set,
}

impl From<IqKind> for core::IqKind {
    fn from(k: IqKind) -> Self {
        match k {
            IqKind::Get => core::IqKind::Get,
            IqKind::Set => core::IqKind::Set,
        }
    }
}

/// One signed-in XMPP connection.
#[flutter_rust_bridge::frb(opaque)]
pub struct XmppSession {
    inner: core::XmppSession,
}

impl XmppSession {
    #[flutter_rust_bridge::frb(sync)]
    pub fn new(config: XmppConfig) -> XmppSession {
        XmppSession {
            inner: core::XmppSession::new(config.into()),
        }
    }

    /// Starts connecting and streams session events. Call once.
    pub fn events(&self, sink: StreamSink<XmppEvent>) -> anyhow::Result<()> {
        self.inner.start(move |event| {
            let _ = sink.add(event.into());
        })
    }

    /// Sends a plain (unencrypted) chat message and returns its id. Dev and
    /// testing only until the Skylar envelope exists. Progress arrives as
    /// `Acked`, `Delivered` and `Displayed` events carrying this id.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_message(&self, to: String, body: String) -> anyhow::Result<String> {
        self.inner.send_message(&to, &body)
    }

    /// Sends a custom payload (one namespaced XML element) to a bare or full
    /// JID and returns the message id. Throws if the XML is invalid or uses
    /// a namespace the core manages.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_payload(&self, to: String, xml: String, options: PayloadOptions) -> anyhow::Result<String> {
        self.inner.send_payload(&to, &xml, options.into())
    }

    /// Delivers payloads in `ns` as `Payload` events from now on.
    #[flutter_rust_bridge::frb(sync)]
    pub fn register_payload_namespace(&self, ns: String) -> anyhow::Result<()> {
        self.inner.register_payload_namespace(&ns)
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn unregister_payload_namespace(&self, ns: String) -> anyhow::Result<()> {
        self.inner.unregister_payload_namespace(&ns)
    }

    /// Sends a call signal (ring, accept, decline, cancel, hang-up) and
    /// returns its message id. `payload` arrives unchanged as the `text` of a
    /// `CallSignal` event. Plain text for now: must not carry secrets.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_call_signal(&self, to: String, payload: String) -> anyhow::Result<String> {
        self.inner.send_call_signal(&to, &payload)
    }

    /// Typing notification (XEP-0085). `state`: composing, paused, active,
    /// inactive or gone.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_chat_state(&self, to: String, state: String) -> anyhow::Result<()> {
        self.inner.send_chat_state(&to, &state)
    }

    /// Read marker (XEP-0333): tells `to` that message `id` and everything
    /// before it was displayed.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_displayed(&self, to: String, id: String) -> anyhow::Result<()> {
        self.inner.send_displayed(&to, &id)
    }

    /// IQ request; returns the result payload as XML (null when empty).
    /// Throws on an error reply, a timeout (`timeout_ms`, default 15 s) or a
    /// closed session. `to: null` addresses our own account.
    pub async fn send_iq(
        &self,
        to: Option<String>,
        kind: IqKind,
        payload_xml: String,
        timeout_ms: Option<u32>,
    ) -> anyhow::Result<Option<String>> {
        let timeout = timeout_ms.map(|ms| Duration::from_millis(ms as u64));
        Ok(self
            .inner
            .send_iq(to.as_deref(), kind.into(), &payload_xml, timeout)
            .await?)
    }

    /// XEP-0199 ping to the server. Returns the round trip in milliseconds.
    pub async fn ping(&self) -> anyhow::Result<u64> {
        Ok(self.inner.ping().await?)
    }

    /// Call when the OS reports a network change: retries at once when
    /// offline; when online, checks the link and reconnects if it is dead.
    #[flutter_rust_bridge::frb(sync)]
    pub fn reconnect_now(&self) -> anyhow::Result<()> {
        self.inner.reconnect_now()
    }

    /// Unacked outgoing messages, to persist (see `OutboxChanged`).
    #[flutter_rust_bridge::frb(sync)]
    pub fn outbox(&self) -> Vec<OutboxEntry> {
        self.inner.outbox().into_iter().map(Into::into).collect()
    }

    /// Hands back unacked messages from a previous run (before `events()`,
    /// or later).
    #[flutter_rust_bridge::frb(sync)]
    pub fn restore_outbox(&self, entries: Vec<OutboxEntry>) -> anyhow::Result<()> {
        self.inner
            .restore_outbox(entries.into_iter().map(Into::into).collect())
    }

    // --- Roster and subscriptions -------------------------------------------

    /// The roster as last fetched (after `RosterLoaded`) and updated by
    /// pushes.
    #[flutter_rust_bridge::frb(sync)]
    pub fn roster(&self) -> Vec<RosterItem> {
        self.inner.roster().into_iter().map(Into::into).collect()
    }

    /// Adds `jid` to the roster or updates its name and groups.
    pub async fn set_roster_item(&self, jid: String, name: Option<String>, groups: Vec<String>) -> anyhow::Result<()> {
        Ok(self.inner.set_roster_item(&jid, name.as_deref(), &groups).await?)
    }

    /// Removes `jid` from the roster, cancelling both subscriptions.
    pub async fn remove_roster_item(&self, jid: String) -> anyhow::Result<()> {
        Ok(self.inner.remove_roster_item(&jid).await?)
    }

    /// Asks to see `jid`'s presence.
    #[flutter_rust_bridge::frb(sync)]
    pub fn subscribe(&self, jid: String) -> anyhow::Result<()> {
        self.inner.subscribe(&jid)
    }

    /// Stops seeing `jid`'s presence.
    #[flutter_rust_bridge::frb(sync)]
    pub fn unsubscribe(&self, jid: String) -> anyhow::Result<()> {
        self.inner.unsubscribe(&jid)
    }

    /// Lets `jid` see our presence (answers a `SubscriptionRequest`).
    #[flutter_rust_bridge::frb(sync)]
    pub fn approve_subscription(&self, jid: String) -> anyhow::Result<()> {
        self.inner.approve_subscription(&jid)
    }

    /// Refuses a `SubscriptionRequest`, or stops `jid` seeing our presence.
    #[flutter_rust_bridge::frb(sync)]
    pub fn deny_subscription(&self, jid: String) -> anyhow::Result<()> {
        self.inner.deny_subscription(&jid)
    }

    // --- Presence -------------------------------------------------------------

    /// Our presence: `show`, a status message and the priority (-128..127).
    #[flutter_rust_bridge::frb(sync)]
    pub fn set_presence(&self, show: PresenceShow, status: Option<String>, priority: i32) -> anyhow::Result<()> {
        self.inner.set_presence(show.into(), status.as_deref(), priority)
    }

    /// XEP-0352: whether the app is in use (false when backgrounded or the
    /// window is hidden).
    #[flutter_rust_bridge::frb(sync)]
    pub fn set_client_active(&self, active: bool) -> anyhow::Result<()> {
        self.inner.set_client_active(active)
    }

    /// XEP-0012 last activity of `jid`.
    pub async fn last_activity(&self, jid: String) -> anyhow::Result<LastActivity> {
        Ok(self.inner.last_activity(&jid).await?.into())
    }

    // --- Profiles -------------------------------------------------------------

    /// The vCard of `jid` (bare), or ours with null.
    pub async fn get_vcard(&self, jid: Option<String>) -> anyhow::Result<VCard> {
        Ok(self.inner.get_vcard(jid.as_deref()).await?.into())
    }

    /// Updates our name, nickname and avatar; other vCard fields are kept.
    pub async fn set_vcard(&self, card: VCard) -> anyhow::Result<()> {
        Ok(self.inner.set_vcard(card.into()).await?)
    }

    // --- Blocking -------------------------------------------------------------

    pub async fn blocklist(&self) -> anyhow::Result<Vec<String>> {
        Ok(self.inner.blocklist().await?)
    }

    pub async fn block(&self, jids: Vec<String>) -> anyhow::Result<()> {
        Ok(self.inner.block(&jids).await?)
    }

    /// Unblocks `jids`; an empty list unblocks everyone.
    pub async fn unblock(&self, jids: Vec<String>) -> anyhow::Result<()> {
        Ok(self.inner.unblock(&jids).await?)
    }

    // --- Archive ----------------------------------------------------------------

    /// One page of our message archive.
    pub async fn mam_query(&self, query: MamQuery) -> anyhow::Result<MamPage> {
        Ok(self.inner.mam_query(query.into()).await?.into())
    }

    /// Every archived message after `after_id` (the last stored
    /// `stanza_id`), up to `limit` (0: 1,000); without `after_id`, the
    /// newest `limit`. `complete` is false when the limit cut it short.
    pub async fn catch_up(&self, after_id: Option<String>, limit: u32) -> anyhow::Result<MamPage> {
        Ok(self.inner.catch_up(after_id.as_deref(), limit).await?.into())
    }

    // --- Corrections, retractions, replies, reactions --------------------------

    /// XEP-0308: replaces the text of our message `replaces`. Returns the
    /// correction's id.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_correction(&self, to: String, replaces: String, body: String) -> anyhow::Result<String> {
        self.inner.send_correction(&to, &replaces, &body)
    }

    /// XEP-0424: retracts our message `target`.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_retraction(&self, to: String, target: String) -> anyhow::Result<String> {
        self.inner.send_retraction(&to, &target)
    }

    /// XEP-0461: a message replying to `reply_to`, written by
    /// `reply_to_jid` when known.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_reply(
        &self,
        to: String,
        body: String,
        reply_to: String,
        reply_to_jid: Option<String>,
    ) -> anyhow::Result<String> {
        self.inner.send_reply(&to, &body, &reply_to, reply_to_jid.as_deref())
    }

    /// XEP-0444: our complete set of reactions to `target` (empty removes
    /// them).
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_reaction(&self, to: String, target: String, emojis: Vec<String>) -> anyhow::Result<String> {
        self.inner.send_reaction(&to, &target, &emojis)
    }

    // --- Discovery and upload ------------------------------------------------------

    /// What `jid` (our server with null) is and supports.
    pub async fn disco_info(&self, jid: Option<String>, node: Option<String>) -> anyhow::Result<DiscoInfo> {
        Ok(self.inner.disco_info(jid.as_deref(), node.as_deref()).await?.into())
    }

    /// The items of `jid` (our server with null).
    pub async fn disco_items(&self, jid: Option<String>, node: Option<String>) -> anyhow::Result<Vec<DiscoItem>> {
        Ok(self
            .inner
            .disco_items(jid.as_deref(), node.as_deref())
            .await?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// The server's HTTP upload service, or null.
    pub async fn upload_service(&self) -> anyhow::Result<Option<UploadService>> {
        Ok(self.inner.upload_service().await?.map(Into::into))
    }

    /// Requests an upload slot; the app then PUTs the (encrypted) file to
    /// `put_url` with the slot's headers and shares `get_url`.
    pub async fn request_upload_slot(
        &self,
        filename: String,
        size: u64,
        content_type: Option<String>,
    ) -> anyhow::Result<UploadSlot> {
        Ok(self
            .inner
            .request_upload_slot(&filename, size, content_type.as_deref())
            .await?
            .into())
    }

    // --- Group chats -----------------------------------------------------------

    /// The server's group chat service (e.g. `conference.example.com`).
    pub async fn muc_service(&self) -> anyhow::Result<Option<String>> {
        Ok(self.inner.muc_service().await?)
    }

    /// Joins `room` as `nick` and waits for the room to confirm. No history
    /// on join (use `room_catch_up`); rejoined automatically after a fresh
    /// session until left.
    pub async fn join_room(&self, room: String, nick: String, password: Option<String>) -> anyhow::Result<JoinedRoom> {
        Ok(self.inner.join_room(&room, &nick, password.as_deref()).await?.into())
    }

    /// Leaves `room`; it is not rejoined. `RoomLeft` follows.
    pub fn leave_room(&self, room: String) -> anyhow::Result<()> {
        self.inner.leave_room(&room)
    }

    pub fn change_room_nick(&self, room: String, nick: String) -> anyhow::Result<()> {
        self.inner.change_room_nick(&room, &nick)
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn joined_rooms(&self) -> Vec<JoinedRoom> {
        self.inner.joined_rooms().into_iter().map(Into::into).collect()
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn room_occupants(&self, room: String) -> Vec<Occupant> {
        self.inner.room_occupants(&room).into_iter().map(Into::into).collect()
    }

    /// Creates and joins `room`, then applies `config` (empty: an instant
    /// room). Fails with `conflict` if the room exists.
    pub async fn create_room(&self, room: String, nick: String, config: RoomConfig) -> anyhow::Result<JoinedRoom> {
        Ok(self.inner.create_room(&room, &nick, config.into()).await?.into())
    }

    pub async fn room_config(&self, room: String) -> anyhow::Result<RoomConfig> {
        Ok(self.inner.room_config(&room).await?.into())
    }

    pub async fn set_room_config(&self, room: String, config: RoomConfig) -> anyhow::Result<()> {
        Ok(self.inner.set_room_config(&room, config.into()).await?)
    }

    pub async fn destroy_room(&self, room: String, reason: Option<String>) -> anyhow::Result<()> {
        Ok(self.inner.destroy_room(&room, reason.as_deref()).await?)
    }

    pub async fn room_affiliations(&self, room: String, affiliation: String) -> anyhow::Result<Vec<RoomMember>> {
        Ok(self
            .inner
            .room_affiliations(&room, &affiliation)
            .await?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Owners, admins and members of `room`.
    pub async fn room_members(&self, room: String) -> anyhow::Result<Vec<RoomMember>> {
        Ok(self.inner.room_members(&room).await?.into_iter().map(Into::into).collect())
    }

    pub async fn set_room_affiliation(
        &self,
        room: String,
        jid: String,
        affiliation: String,
        reason: Option<String>,
    ) -> anyhow::Result<()> {
        Ok(self
            .inner
            .set_room_affiliation(&room, &jid, &affiliation, reason.as_deref())
            .await?)
    }

    pub async fn set_room_role(&self, room: String, nick: String, role: String, reason: Option<String>) -> anyhow::Result<()> {
        Ok(self.inner.set_room_role(&room, &nick, &role, reason.as_deref()).await?)
    }

    pub fn set_room_subject(&self, room: String, subject: String) -> anyhow::Result<String> {
        self.inner.set_room_subject(&room, &subject)
    }

    /// Invites `jid` through the room (XEP-0045).
    pub fn invite_to_room(&self, room: String, jid: String, reason: Option<String>) -> anyhow::Result<String> {
        self.inner.invite_to_room(&room, &jid, reason.as_deref())
    }

    /// Invites `to` directly (XEP-0249), stored if offline.
    pub fn send_direct_invite(&self, to: String, room: String, reason: Option<String>) -> anyhow::Result<String> {
        self.inner.send_direct_invite(&to, &room, reason.as_deref())
    }

    pub fn decline_room_invite(&self, room: String, inviter: String, reason: Option<String>) -> anyhow::Result<()> {
        self.inner.decline_room_invite(&room, &inviter, reason.as_deref())
    }

    /// One page of `room`'s archive.
    pub async fn room_mam_query(&self, room: String, query: MamQuery) -> anyhow::Result<MamPage> {
        Ok(self.inner.room_mam_query(&room, query.into()).await?.into())
    }

    /// Catch-up of `room` after `after_id`, like `catch_up`.
    pub async fn room_catch_up(&self, room: String, after_id: Option<String>, limit: u32) -> anyhow::Result<MamPage> {
        Ok(self.inner.room_catch_up(&room, after_id.as_deref(), limit).await?.into())
    }

    // --- Bookmarks ---------------------------------------------------------------

    pub async fn bookmarks(&self) -> anyhow::Result<Vec<Bookmark>> {
        Ok(self.inner.bookmarks().await?.into_iter().map(Into::into).collect())
    }

    pub async fn set_bookmark(&self, bookmark: Bookmark) -> anyhow::Result<()> {
        Ok(self.inner.set_bookmark(bookmark.into()).await?)
    }

    pub async fn remove_bookmark(&self, room: String) -> anyhow::Result<()> {
        Ok(self.inner.remove_bookmark(&room).await?)
    }

    /// Sends unavailable presence, closes the stream and ends the session.
    #[flutter_rust_bridge::frb(sync)]
    pub fn close(&self) {
        self.inner.close();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(token: Option<&str>, resource: Option<&str>) -> XmppConfig {
        XmppConfig {
            jid: "alice@localhost".into(),
            password: "pw".into(),
            token: token.map(Into::into),
            resource: resource.map(Into::into),
            host: "10.0.0.5".into(),
            port: 5222,
            allow_plaintext: true,
            connect_timeout_secs: 10,
            direct_tls: false,
            tls_pins: vec![],
            iq_timeout_secs: 0,
            payload_namespaces: vec![],
        }
    }

    #[test]
    fn group_types_map_field_for_field() {
        let c = RoomConfig::skylar_group(Some("Team".into()));
        assert_eq!(c.members_only, Some(true));
        let back: core::RoomConfig = c.clone().into();
        assert_eq!(RoomConfig::from(back), c);
        let b = Bookmark {
            jid: "team@conference.localhost".into(),
            name: Some("Team".into()),
            nick: Some("alice".into()),
            autojoin: true,
            password: None,
        };
        let core_b: core::Bookmark = b.clone().into();
        assert_eq!(Bookmark::from(core_b), b);
        let mut e = core::XmppEvent::new(core::XmppEventKind::Occupant);
        e.room = Some("team@conference.localhost".into());
        e.nick = Some("bob".into());
        e.real_jid = Some("bob@localhost".into());
        e.affiliation = Some("member".into());
        e.role = Some("participant".into());
        e.groupchat = true;
        e.reason = Some("why".into());
        e.autojoin = true;
        let d = XmppEvent::from(e);
        assert!(matches!(d.kind, XmppEventKind::Occupant));
        assert_eq!(d.room.as_deref(), Some("team@conference.localhost"));
        assert_eq!(d.nick.as_deref(), Some("bob"));
        assert_eq!(d.real_jid.as_deref(), Some("bob@localhost"));
        assert_eq!(d.affiliation.as_deref(), Some("member"));
        assert_eq!(d.role.as_deref(), Some("participant"));
        assert!(d.groupchat && d.autojoin);
        assert_eq!(d.reason.as_deref(), Some("why"));
    }

    #[test]
    fn config_maps_field_for_field() {
        let c: core::XmppConfig = config(Some("device-pass"), Some("dev-1")).into();
        assert_eq!(c.jid, "alice@localhost");
        assert_eq!(c.password, "pw");
        assert_eq!(c.token.as_deref(), Some("device-pass"));
        assert_eq!(c.resource.as_deref(), Some("dev-1"));
        assert_eq!((c.host.as_str(), c.port), ("10.0.0.5", 5222));
        assert!(c.allow_plaintext);
        assert_eq!(c.connect_timeout_secs, 10);
        assert!(!c.direct_tls);
        assert!(c.tls_pins.is_empty());

        let mut tls = config(None, None);
        tls.allow_plaintext = false;
        tls.direct_tls = true;
        tls.port = 5223;
        tls.tls_pins = vec!["pin-a".into(), "pin-b".into()];
        tls.iq_timeout_secs = 30;
        tls.payload_namespaces = vec!["urn:skylar:e2ee".into()];
        let c: core::XmppConfig = tls.into();
        assert!(c.token.is_none() && c.resource.is_none());
        assert!(c.direct_tls && !c.allow_plaintext);
        assert_eq!(c.tls_pins, ["pin-a", "pin-b"]);
        assert_eq!(c.iq_timeout_secs, 30);
        assert_eq!(c.payload_namespaces, ["urn:skylar:e2ee"]);
    }

    #[test]
    fn events_map_field_for_field() {
        let mut e = core::XmppEvent::new(core::XmppEventKind::Payload);
        e.jid = Some("bob@localhost/phone".into());
        e.id = Some("m1".into());
        e.text = Some("<env xmlns='urn:skylar:e2ee'/>".into());
        e.namespace = Some("urn:skylar:e2ee".into());
        let d: XmppEvent = e.into();
        assert_eq!(d.kind, XmppEventKind::Payload);
        assert_eq!(d.jid.as_deref(), Some("bob@localhost/phone"));
        assert_eq!(d.id.as_deref(), Some("m1"));
        assert_eq!(d.namespace.as_deref(), Some("urn:skylar:e2ee"));
        for (core_kind, kind) in [
            (core::XmppEventKind::AuthFailed, XmppEventKind::AuthFailed),
            (core::XmppEventKind::Replaced, XmppEventKind::Replaced),
            (core::XmppEventKind::Unstable, XmppEventKind::Unstable),
            (core::XmppEventKind::Stable, XmppEventKind::Stable),
            (core::XmppEventKind::OutboxChanged, XmppEventKind::OutboxChanged),
        ] {
            assert_eq!(XmppEventKind::from(core_kind), kind);
        }
    }

    #[test]
    fn new_event_fields_and_kinds_map() {
        let mut e = core::XmppEvent::new(core::XmppEventKind::Reaction);
        e.to = Some("bob@localhost".into());
        e.stanza_id = Some("sid".into());
        e.origin_id = Some("oid".into());
        e.carbon = true;
        e.outgoing = true;
        e.timestamp_ms = Some(7);
        e.ref_id = Some("m0".into());
        e.ref_jid = Some("bob@localhost".into());
        e.items = vec!["👍".into()];
        e.show = Some("away".into());
        e.priority = -1;
        e.subscription = Some("both".into());
        e.pending = true;
        let d: XmppEvent = e.into();
        assert_eq!(d.kind, XmppEventKind::Reaction);
        assert_eq!(d.to.as_deref(), Some("bob@localhost"));
        assert_eq!((d.stanza_id.as_deref(), d.origin_id.as_deref()), (Some("sid"), Some("oid")));
        assert!(d.carbon && d.outgoing && d.pending);
        assert_eq!(d.timestamp_ms, Some(7));
        assert_eq!((d.ref_id.as_deref(), d.ref_jid.as_deref()), (Some("m0"), Some("bob@localhost")));
        assert_eq!(d.items, ["👍"]);
        assert_eq!((d.show.as_deref(), d.priority), (Some("away"), -1));
        assert_eq!(d.subscription.as_deref(), Some("both"));
        for (core_kind, kind) in [
            (core::XmppEventKind::RosterLoaded, XmppEventKind::RosterLoaded),
            (core::XmppEventKind::RosterItem, XmppEventKind::RosterItem),
            (core::XmppEventKind::SubscriptionRequest, XmppEventKind::SubscriptionRequest),
            (core::XmppEventKind::Subscribed, XmppEventKind::Subscribed),
            (core::XmppEventKind::Unsubscribed, XmppEventKind::Unsubscribed),
            (core::XmppEventKind::Unsubscribe, XmppEventKind::Unsubscribe),
            (core::XmppEventKind::AvatarChanged, XmppEventKind::AvatarChanged),
            (core::XmppEventKind::Blocked, XmppEventKind::Blocked),
            (core::XmppEventKind::Unblocked, XmppEventKind::Unblocked),
            (core::XmppEventKind::Correction, XmppEventKind::Correction),
            (core::XmppEventKind::Retraction, XmppEventKind::Retraction),
        ] {
            assert_eq!(XmppEventKind::from(core_kind), kind);
        }
    }

    #[test]
    fn feature_types_map_field_for_field() {
        let item: RosterItem = core::RosterItem {
            jid: "bob@localhost".into(),
            name: Some("Bob".into()),
            subscription: "to".into(),
            pending: true,
            groups: vec!["Friends".into()],
            approved: false,
        }
        .into();
        assert_eq!(item.jid, "bob@localhost");
        assert_eq!(item.name.as_deref(), Some("Bob"));
        assert_eq!((item.subscription.as_str(), item.pending, item.approved), ("to", true, false));
        assert_eq!(item.groups, ["Friends"]);

        assert_eq!(core::PresenceShow::from(PresenceShow::Dnd), core::PresenceShow::Dnd);
        assert_eq!(core::PresenceShow::from(PresenceShow::Unavailable), core::PresenceShow::Unavailable);

        let card = VCard {
            full_name: Some("Alice".into()),
            nickname: None,
            photo_type: Some("image/png".into()),
            photo: Some(vec![1, 2, 3]),
        };
        let back: VCard = core::VCard::from(card.clone()).into();
        assert_eq!(back, card);

        let q: core::MamQuery = MamQuery {
            with: Some("bob@localhost".into()),
            start_ms: Some(1),
            end_ms: Some(2),
            after: Some("a".into()),
            before: None,
            max: 10,
        }
        .into();
        assert_eq!(q.with.as_deref(), Some("bob@localhost"));
        assert_eq!((q.start_ms, q.end_ms, q.max), (Some(1), Some(2), 10));
        assert_eq!((q.after.as_deref(), q.before), (Some("a"), None));

        let page: MamPage = core::MamPage {
            query_id: "q".into(),
            complete: true,
            first: Some("f".into()),
            last: Some("l".into()),
            count: Some(3),
            messages: vec![core::XmppEvent::new(core::XmppEventKind::Message)],
        }
        .into();
        assert_eq!((page.query_id.as_str(), page.complete, page.count), ("q", true, Some(3)));
        assert_eq!((page.first.as_deref(), page.last.as_deref()), (Some("f"), Some("l")));
        assert_eq!(page.messages[0].kind, XmppEventKind::Message);

        let info: DiscoInfo = core::DiscoInfo {
            identities: vec![core::DiscoIdentity {
                category: "store".into(),
                kind: "file".into(),
                name: Some("Upload".into()),
            }],
            features: vec!["urn:xmpp:http:upload:0".into()],
            extensions: vec!["urn:xmpp:http:upload:0#max-file-size=10".into()],
        }
        .into();
        assert_eq!(info.identities[0].kind, "file");
        assert_eq!(info.features, ["urn:xmpp:http:upload:0"]);
        assert_eq!(info.extensions.len(), 1);

        let slot: UploadSlot = core::UploadSlot {
            put_url: "https://up/put".into(),
            headers: vec![core::UploadHeader {
                name: "Expires".into(),
                value: "x".into(),
            }],
            get_url: "https://up/get".into(),
        }
        .into();
        assert_eq!(slot.headers[0].name, "Expires");
        assert_eq!((slot.put_url.as_str(), slot.get_url.as_str()), ("https://up/put", "https://up/get"));
        let service: UploadService = core::UploadService {
            jid: "upload.localhost".into(),
            max_file_size: Some(5),
        }
        .into();
        assert_eq!(service.max_file_size, Some(5));
    }

    #[test]
    fn outbox_entries_round_trip() {
        let entry = OutboxEntry {
            id: "m1".into(),
            to: "bob@localhost".into(),
            stanza: "<message/>".into(),
            created_ms: 42,
            attempts: 2,
        };
        let back: OutboxEntry = core::OutboxEntry::from(entry.clone()).into();
        assert_eq!(back, entry);
    }

    #[test]
    fn payload_options_map() {
        let o: core::PayloadOptions = PayloadOptions {
            store_hint: StoreHint::NoPermanentStore,
            outbox: false,
            fallback_body: Some("fallback".into()),
            encryption_name: Some("Skylar".into()),
        }
        .into();
        assert_eq!(o.store_hint, core::StoreHint::NoPermanentStore);
        assert!(!o.outbox);
        assert_eq!(o.fallback_body.as_deref(), Some("fallback"));
        assert_eq!(o.encryption_name.as_deref(), Some("Skylar"));
        assert_eq!(core::IqKind::from(IqKind::Set), core::IqKind::Set);
    }
}
