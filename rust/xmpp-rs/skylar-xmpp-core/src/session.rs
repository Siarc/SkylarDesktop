//! The public session handle: turns calls into commands for the worker.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use anyhow::{anyhow, Context};
use tokio::sync::{mpsc, oneshot};
use tokio_xmpp::jid::Jid;
use tokio_xmpp::parsers::chatstates::ChatState;

use crate::worker::{run, Command};
use crate::{XmppConfig, XmppEvent};

/// One signed-in XMPP connection. Runs on the crate's own tokio runtime, so
/// callers need no runtime of their own.
pub struct XmppSession {
    tx: mpsc::UnboundedSender<Command>,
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

/// Unique enough for message ids: time plus a process-wide counter.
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
        XmppSession {
            tx,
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
        runtime().spawn(run(config, rx, on_event));
        Ok(())
    }

    fn send(&self, command: Command) -> anyhow::Result<()> {
        self.tx.send(command).map_err(|_| anyhow!("session is closed"))
    }

    /// Sends a plain (unencrypted) chat message and returns its id. Dev and
    /// testing only until the Skylar envelope exists. Progress arrives as
    /// `Acked`, `Delivered` and `Displayed` events carrying this id.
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

    /// Sends a call signal and returns its message id. `payload` is opaque
    /// to this crate (the app's JSON today) and arrives unchanged as the
    /// `text` of a `CallSignal` event. Plain text until the Skylar envelope
    /// exists, so it must not carry secrets.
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

    /// XEP-0199 ping to the server. Returns the round trip in milliseconds.
    pub async fn ping(&self) -> anyhow::Result<u64> {
        let (reply, response) = oneshot::channel();
        self.send(Command::Ping(reply))?;
        response.await.map_err(|_| anyhow!("session is closed"))?
    }

    /// Sends unavailable presence, closes the stream and ends the session.
    pub fn close(&self) {
        let _ = self.tx.send(Command::Close);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn message_ids_are_unique() {
        let a = new_message_id();
        let b = new_message_id();
        assert_ne!(a, b);
        assert!(a.starts_with("sk-"));
    }

    #[test]
    fn rejects_bad_input_before_queueing() {
        let session = XmppSession::new(XmppConfig {
            jid: "alice@localhost".into(),
            password: String::new(),
            token: None,
            resource: None,
            host: "127.0.0.1".into(),
            port: 5222,
            allow_plaintext: true,
            connect_timeout_secs: 1,
        });
        assert!(session.send_chat_state("bob@localhost", "dancing").is_err());
        assert!(session.send_message("not a jid@@", "hi").is_err());
        assert!(session.send_chat_state("bob@localhost", "composing").is_ok());
    }

    #[test]
    fn start_twice_fails() {
        let session = XmppSession::new(XmppConfig {
            jid: "alice@localhost".into(),
            password: String::new(),
            token: None,
            resource: None,
            host: "127.0.0.1".into(),
            port: 1,
            allow_plaintext: true,
            connect_timeout_secs: 1,
        });
        session.start(|_| {}).unwrap();
        assert!(session.start(|_| {}).is_err());
        session.close();
    }
}
