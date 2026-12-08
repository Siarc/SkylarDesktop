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
//! encrypted envelope) and call signals. Message history, carbons and group
//! chats come later. Encryption is not part of this crate: it lives in the
//! Skylar encryption core, and XMPP only carries its payloads.
//!
//! Structure: `session.rs` is the public handle; `worker.rs` the connection
//! task; `connection.rs` transports, TLS and the reconnect policy;
//! `router.rs` incoming IQs and the feature modules (new protocol features
//! plug in there); `iq.rs` outgoing IQs; `outbox.rs`, `health.rs`,
//! `payload.rs` and `message.rs` the rest.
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
mod connection;
mod health;
mod iq;
mod message;
mod outbox;
mod payload;
mod router;
mod session;
mod tls;
mod worker;

pub use iq::{IqError, IqKind, DEFAULT_IQ_TIMEOUT};
pub use outbox::OutboxEntry;
pub use payload::{PayloadOptions, StoreHint, MAX_PAYLOAD_BYTES};
pub use session::XmppSession;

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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum XmppEventKind {
    /// Connecting, or reconnecting after the link dropped. `text`, when set,
    /// says why the last attempt failed and when the next one follows.
    Connecting,
    /// Signed in. `jid` is the full bound JID (its resource is
    /// `XmppConfig::resource` when that was set), `resumed` tells whether a
    /// dropped stream was resumed (XEP-0198) rather than started fresh.
    Online,
    /// The first sign-in did not complete within `connect_timeout_secs`, or
    /// the config is invalid; `text` says why. The session has stopped.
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
    /// server bounced it (`type="error"`), or the outbox gave up on it.
    SendFailed,
    /// A contact's presence changed. `jid` is the contact.
    Presence,
    /// The session ended (after `close()`, `ConnectFailed` or `AuthFailed`).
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
}

/// Flat event struct (rather than an enum with data) so every binding layer
/// can map it without generated enum code.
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
}
