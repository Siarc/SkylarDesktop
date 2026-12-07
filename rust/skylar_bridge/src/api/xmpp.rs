//! Dart binding for the XMPP client. All XMPP logic lives in
//! `skylar-xmpp-core` (rust/xmpp-rs/skylar-xmpp-core), which Android and iOS
//! share; this file only forwards calls and events across flutter_rust_bridge.
//! Keep the types here field-for-field equal to the core's, so the Dart API
//! stays stable when the core changes inside.
//!
//! Dart usage:
//!   final session = XmppSession(config: ...);
//!   session.events().listen(...);   // starts connecting
//!   await session.ping();
//!   session.close();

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
    /// Plain TCP without STARTTLS. Only for the local dev server, which has a
    /// self-signed certificate. Never enable against a real server.
    pub allow_plaintext: bool,
    /// Give up if the first sign-in has not completed within this time.
    pub connect_timeout_secs: u32,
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
        }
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
    /// A call signal arrived from `jid`; `text` is its payload, exactly as
    /// sent with `send_call_signal`.
    CallSignal,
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
        }
    }
}

/// Flat event struct (rather than an enum with data) so the Dart side needs
/// no code generation beyond flutter_rust_bridge.
#[derive(Debug, Clone)]
pub struct XmppEvent {
    pub kind: XmppEventKind,
    pub jid: Option<String>,
    pub id: Option<String>,
    pub text: Option<String>,
    pub resumed: bool,
    pub available: bool,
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

    /// XEP-0199 ping to the server. Returns the round trip in milliseconds.
    pub async fn ping(&self) -> anyhow::Result<u64> {
        self.inner.ping().await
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
        }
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

        let c: core::XmppConfig = config(None, None).into();
        assert!(c.token.is_none() && c.resource.is_none());
    }
}
