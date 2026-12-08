//! The public session handle: turns calls into commands for the worker.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context};
use tokio::sync::{mpsc, oneshot};
use tokio_xmpp::jid::Jid;
use tokio_xmpp::parsers::chatstates::ChatState;

use crate::iq::{IqError, IqKind};
use crate::outbox::OutboxEntry;
use crate::payload::{check_namespace, parse_payload, PayloadOptions};
use crate::worker::{run, Command, Shared};
use crate::{XmppConfig, XmppEvent};

/// One signed-in XMPP connection. Runs on the crate's own tokio runtime, so
/// callers need no runtime of their own.
pub struct XmppSession {
    tx: mpsc::UnboundedSender<Command>,
    domain: String,
    shared: Arc<Shared>,
    pending: Mutex<Option<(XmppConfig, mpsc::UnboundedReceiver<Command>)>>,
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
