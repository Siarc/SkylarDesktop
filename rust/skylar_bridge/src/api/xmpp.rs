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
    /// The session ended. Always the last event.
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
    /// The payload namespace (`Payload` events only).
    pub namespace: Option<String>,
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
            (core::XmppEventKind::Unstable, XmppEventKind::Unstable),
            (core::XmppEventKind::Stable, XmppEventKind::Stable),
            (core::XmppEventKind::OutboxChanged, XmppEventKind::OutboxChanged),
        ] {
            assert_eq!(XmppEventKind::from(core_kind), kind);
        }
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
