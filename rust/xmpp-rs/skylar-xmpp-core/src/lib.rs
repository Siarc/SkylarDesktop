//! Skylar's XMPP client logic, built on tokio-xmpp.
//!
//! This crate holds everything about talking XMPP and nothing about any one
//! app platform: no Flutter, UniFFI or JNI types. Each app reaches it through
//! a thin binding layer (the desktop app through flutter_rust_bridge in
//! `skylar_bridge`; Android and iOS later through UniFFI) that only forwards
//! calls and events.
//!
//! Scope for now: sign in, keep the connection alive (tokio-xmpp handles
//! reconnect and XEP-0198 resumption), announce presence, send and receive
//! plain chat messages with receipts (XEP-0184), read markers (XEP-0333) and
//! typing (XEP-0085), carry call signals, and ping the server (XEP-0199). Message history,
//! carbons and group chats come later. Encryption is not part of this crate:
//! it lives in the Skylar encryption core, and XMPP only carries its payloads.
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
//! });
//! session.start(|event| println!("{event:?}"))?; // starts connecting
//! let id = session.send_message("bob@localhost", "hi")?;
//! let rtt_ms = session.ping().await?;
//! session.close();
//! # Ok(()) }
//! ```

mod message;
mod session;
mod worker;

pub use session::XmppSession;

/// How to reach and sign in to the server.
///
/// Two ways to sign in: with the account `password` (the dev server today),
/// or with a per-device OAuth `token` that Skylar's server issues at phone
/// sign-in (SASL X-OAUTH2; revocable per device). Flat `Option` fields
/// rather than an enum, so every binding layer maps them directly.
#[derive(Clone)]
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
    /// Plain TCP without STARTTLS. Only for the local dev server, which has a
    /// self-signed certificate. Never enable against a real server.
    pub allow_plaintext: bool,
    /// Give up if the first sign-in has not completed within this time.
    pub connect_timeout_secs: u32,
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
            .finish()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum XmppEventKind {
    /// Connecting, or reconnecting after the link dropped.
    Connecting,
    /// Signed in. `jid` is the full bound JID (its resource is
    /// `XmppConfig::resource` when that was set), `resumed` tells whether a
    /// dropped stream was resumed (XEP-0198) rather than started fresh.
    Online,
    /// The first sign-in failed; `text` says why. The session has stopped.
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
    /// Our message `id` could not be delivered: sending failed locally, or
    /// the server bounced it (`type="error"`).
    SendFailed,
    /// A contact's presence changed. `jid` is the contact.
    Presence,
    /// The session ended after `close()`.
    Closed,
    /// A call signal (ring, accept, decline, cancel, hang-up) arrived from
    /// `jid`. `id` is the message id, `text` the signal's payload exactly as
    /// the sender passed it to `send_call_signal`. The payload is opaque to
    /// this crate; the app defines and parses it.
    CallSignal,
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
        }
    }
}
