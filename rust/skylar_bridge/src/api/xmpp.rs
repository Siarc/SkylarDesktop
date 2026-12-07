//! XMPP client session exposed to Dart, built on tokio-xmpp.
//!
//! Scope for now: sign in, keep the connection alive (tokio-xmpp handles
//! reconnect and XEP-0198 resumption), announce presence, send and receive
//! plain chat messages, and ping the server. Encryption (the Skylar core),
//! message history, carbons and group chats come later.
//!
//! Dart usage:
//!   final session = XmppSession(config: ...);
//!   session.events().listen(...);   // starts connecting
//!   await session.ping();
//!   session.close();

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context};
use futures_util::StreamExt;
use tokio::sync::{mpsc, oneshot};
use tokio_xmpp::connect::DnsConfig;
use tokio_xmpp::jid::{BareJid, Jid};
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::chatstates::ChatState;
use tokio_xmpp::parsers::message::{Id, Lang, Message, MessageType};
use tokio_xmpp::parsers::receipts::{Received, Request as ReceiptRequest};
use tokio_xmpp::stanzastream::{StanzaStage, StanzaState};
use tokio_xmpp::parsers::ping::Ping;
use tokio_xmpp::parsers::presence::{Presence, Type as PresenceType};
use tokio_xmpp::xmlstream::Timeouts;
use tokio_xmpp::{Client, Event, IqRequest, IqResponse, Stanza};

use crate::frb_generated::StreamSink;

/// How to reach and sign in to the server.
pub struct XmppConfig {
    /// Account, e.g. `alice@localhost`.
    pub jid: String,
    pub password: String,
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum XmppEventKind {
    /// Connecting, or reconnecting after the link dropped.
    Connecting,
    /// Signed in. `jid` is the full bound JID, `resumed` tells whether a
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

impl XmppEvent {
    fn new(kind: XmppEventKind) -> Self {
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

const CHAT_MARKERS: &str = "urn:xmpp:chat-markers:0";

enum Command {
    Send { id: String, to: Jid, body: String },
    ChatState { to: Jid, state: ChatState },
    Displayed { to: Jid, id: String },
    Ping(oneshot::Sender<anyhow::Result<u64>>),
    Close,
}

/// One signed-in XMPP connection.
#[flutter_rust_bridge::frb(opaque)]
pub struct XmppSession {
    tx: mpsc::UnboundedSender<Command>,
    pending: Mutex<Option<(XmppConfig, mpsc::UnboundedReceiver<Command>)>>,
}

fn parse_jid(jid: &str) -> anyhow::Result<Jid> {
    Jid::new(jid).with_context(|| format!("invalid JID: {jid}"))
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

fn chat_message(to: Jid) -> Message {
    Message::new_with_type(MessageType::Chat, Some(to))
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
    #[flutter_rust_bridge::frb(sync)]
    pub fn new(config: XmppConfig) -> XmppSession {
        let (tx, rx) = mpsc::unbounded_channel();
        XmppSession {
            tx,
            pending: Mutex::new(Some((config, rx))),
        }
    }

    /// Starts connecting and streams session events. Call once.
    pub fn events(&self, sink: StreamSink<XmppEvent>) -> anyhow::Result<()> {
        let (config, rx) = self
            .pending
            .lock()
            .map_err(|_| anyhow!("session state poisoned"))?
            .take()
            .ok_or_else(|| anyhow!("events() was already called on this session"))?;
        runtime().spawn(run(config, rx, move |event| {
            let _ = sink.add(event);
        }));
        Ok(())
    }

    /// Sends a plain (unencrypted) chat message and returns its id. Dev and
    /// testing only until the Skylar envelope exists. Progress arrives as
    /// `Acked`, `Delivered` and `Displayed` events carrying this id.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_message(&self, to: String, body: String) -> anyhow::Result<String> {
        let to = parse_jid(&to)?;
        let id = new_message_id();
        self.tx
            .send(Command::Send { id: id.clone(), to, body })
            .map_err(|_| anyhow!("session is closed"))?;
        Ok(id)
    }

    /// Typing notification (XEP-0085). `state`: composing, paused, active,
    /// inactive or gone.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_chat_state(&self, to: String, state: String) -> anyhow::Result<()> {
        let to = parse_jid(&to)?;
        let state = match state.as_str() {
            "composing" => ChatState::Composing,
            "paused" => ChatState::Paused,
            "active" => ChatState::Active,
            "inactive" => ChatState::Inactive,
            "gone" => ChatState::Gone,
            other => return Err(anyhow!("unknown chat state: {other}")),
        };
        self.tx
            .send(Command::ChatState { to, state })
            .map_err(|_| anyhow!("session is closed"))
    }

    /// Read marker (XEP-0333): tells `to` that message `id` and everything
    /// before it was displayed.
    #[flutter_rust_bridge::frb(sync)]
    pub fn send_displayed(&self, to: String, id: String) -> anyhow::Result<()> {
        let to = parse_jid(&to)?;
        self.tx
            .send(Command::Displayed { to, id })
            .map_err(|_| anyhow!("session is closed"))
    }

    /// XEP-0199 ping to the server. Returns the round trip in milliseconds.
    pub async fn ping(&self) -> anyhow::Result<u64> {
        let (reply, response) = oneshot::channel();
        self.tx
            .send(Command::Ping(reply))
            .map_err(|_| anyhow!("session is closed"))?;
        response.await.map_err(|_| anyhow!("session is closed"))?
    }

    /// Sends unavailable presence, closes the stream and ends the session.
    #[flutter_rust_bridge::frb(sync)]
    pub fn close(&self) {
        let _ = self.tx.send(Command::Close);
    }
}

/// Turns an incoming message into app events, plus any automatic reply
/// (a delivery receipt).
fn handle_message(mut m: Message) -> Vec<(Option<Message>, Option<XmppEvent>)> {
    let mut out = Vec::new();
    let from = m.from.clone();
    let from_str = from.as_ref().map(|j| j.to_string());
    let id = m.id.as_ref().map(|i| i.0.clone());

    // A bounce carries our own message (body and id) back with type="error":
    // report it as a failed send, never as an incoming message.
    if m.type_ == MessageType::Error {
        let mut e = XmppEvent::new(XmppEventKind::SendFailed);
        e.jid = from_str;
        e.id = id;
        out.push((None, Some(e)));
        return out;
    }
    // Only person-to-person messages become chat messages; headlines (server
    // notices) and group messages are not handled yet.
    let is_chat = matches!(m.type_, MessageType::Chat | MessageType::Normal);

    if let Ok(Some(received)) = m.extract_payload::<Received>() {
        let mut e = XmppEvent::new(XmppEventKind::Delivered);
        e.jid = from_str.clone();
        e.id = Some(received.id);
        out.push((None, Some(e)));
    }
    if let Some(marker) = m
        .payloads
        .iter()
        .find(|p| p.is("displayed", CHAT_MARKERS))
    {
        let mut e = XmppEvent::new(XmppEventKind::Displayed);
        e.jid = from_str.clone();
        e.id = marker.attr("id").map(str::to_owned);
        out.push((None, Some(e)));
    }
    let receipt_requested = matches!(m.extract_payload::<ReceiptRequest>(), Ok(Some(_)));
    let chat_state = m.extract_payload::<ChatState>().ok().flatten();

    if let (true, Some((_, body))) = (is_chat, m.get_best_body_cloned(vec![])) {
        let reply = match (receipt_requested, &from, &id) {
            (true, Some(from), Some(id)) => Some(
                chat_message(from.clone()).with_payload(Received { id: id.clone() }),
            ),
            _ => None,
        };
        let mut e = XmppEvent::new(XmppEventKind::Message);
        e.jid = from_str.clone();
        e.id = id;
        e.text = Some(body);
        out.push((reply, Some(e)));
    } else if let Some(state) = chat_state {
        let mut e = XmppEvent::new(XmppEventKind::ChatState);
        e.jid = from_str;
        e.text = Some(
            match state {
                ChatState::Active => "active",
                ChatState::Composing => "composing",
                ChatState::Gone => "gone",
                ChatState::Inactive => "inactive",
                ChatState::Paused => "paused",
            }
            .to_owned(),
        );
        out.push((None, Some(e)));
    }
    out
}

async fn run(
    config: XmppConfig,
    mut rx: mpsc::UnboundedReceiver<Command>,
    emit: impl Fn(XmppEvent) + Send + Sync + 'static,
) {
    let emit = std::sync::Arc::new(emit);
    let fail = |text: String| {
        let mut e = XmppEvent::new(XmppEventKind::ConnectFailed);
        e.text = Some(text);
        emit(e);
    };

    let jid = match BareJid::new(&config.jid) {
        Ok(jid) => jid,
        Err(e) => return fail(format!("Invalid account '{}': {e}", config.jid)),
    };
    let domain = Jid::from(jid.domain().to_owned());
    let dns = DnsConfig::NoSrv {
        host: config.host.clone(),
        port: config.port,
        resolver: None,
    };
    // Notice a dead link within about a minute instead of the default ten.
    let timeouts = Timeouts::tight();
    let mut client = if config.allow_plaintext {
        Client::new_plaintext(jid, config.password, dns, timeouts)
    } else {
        Client::new_starttls(jid, config.password, dns, timeouts)
    };

    emit(XmppEvent::new(XmppEventKind::Connecting));

    // tokio-xmpp retries forever (including on a wrong password) and does not
    // report why. Until it does, bound the first sign-in with a deadline.
    let deadline = tokio::time::sleep(Duration::from_secs(config.connect_timeout_secs.max(1) as u64));
    tokio::pin!(deadline);
    let mut online = false;

    loop {
        tokio::select! {
            _ = &mut deadline, if !online => {
                fail(format!(
                    "Could not sign in to {}:{} within {} s. Check host, port, \
                     account and password.",
                    config.host, config.port, config.connect_timeout_secs
                ));
                break;
            }
            command = rx.recv() => match command {
                None | Some(Command::Close) => {
                    if online {
                        let bye: Stanza = Presence::new(PresenceType::Unavailable).into();
                        let _ = client.send_stanza(bye).await;
                    }
                    break;
                }
                Some(Command::Send { id, to, body }) => {
                    let mut message = chat_message(to)
                        .with_body(Lang(String::new()), body)
                        .with_payload(ReceiptRequest)
                        .with_payload(ChatState::Active);
                    message.id = Some(Id(id.clone()));
                    message.payloads.push(Element::builder("markable", CHAT_MARKERS).build());
                    match client.send_stanza(message.into()).await {
                        Ok(mut token) => {
                            let emit = emit.clone();
                            tokio::spawn(async move {
                                let kind = match token.wait_for(StanzaStage::Acked).await {
                                    Some(StanzaState::Acked { .. }) => XmppEventKind::Acked,
                                    Some(StanzaState::Failed { .. }) => XmppEventKind::SendFailed,
                                    _ => return,
                                };
                                let mut e = XmppEvent::new(kind);
                                e.id = Some(id);
                                emit(e);
                            });
                        }
                        Err(e) => {
                            log::warn!("send failed: {e}");
                            let mut ev = XmppEvent::new(XmppEventKind::SendFailed);
                            ev.id = Some(id);
                            emit(ev);
                        }
                    }
                }
                Some(Command::ChatState { to, state }) => {
                    let _ = client.send_stanza(chat_message(to).with_payload(state).into()).await;
                }
                Some(Command::Displayed { to, id }) => {
                    let mut message = chat_message(to);
                    message.payloads.push(
                        Element::builder("displayed", CHAT_MARKERS)
                            .attr("id".try_into().expect("valid XML name"), id)
                            .build(),
                    );
                    let _ = client.send_stanza(message.into()).await;
                }
                Some(Command::Ping(reply)) => {
                    let started = Instant::now();
                    let token = client
                        .send_iq(Some(domain.clone()), IqRequest::Get(Ping.into()))
                        .await;
                    // Await off the loop so incoming events keep flowing.
                    tokio::spawn(async move {
                        let result = match tokio::time::timeout(Duration::from_secs(10), token).await {
                            Err(_) => Err(anyhow!("ping timed out")),
                            Ok(Err(e)) => Err(anyhow!("ping failed: {e:?}")),
                            Ok(Ok(IqResponse::Error(e))) => Err(anyhow!("server error: {e:?}")),
                            Ok(Ok(IqResponse::Result(_))) => Ok(started.elapsed().as_millis() as u64),
                        };
                        let _ = reply.send(result);
                    });
                }
            },
            event = client.next() => match event {
                None => break,
                Some(Event::Online { bound_jid, resumed, .. }) => {
                    online = true;
                    if !resumed {
                        // Initial presence: without it the server delivers no
                        // messages or contact presence to this resource.
                        let _ = client.send_stanza(Presence::available().into()).await;
                    }
                    let mut e = XmppEvent::new(XmppEventKind::Online);
                    e.jid = Some(bound_jid.to_string());
                    e.resumed = resumed;
                    emit(e);
                }
                Some(Event::Disconnected(e)) => {
                    log::info!("xmpp disconnected: {e}");
                    emit(XmppEvent::new(XmppEventKind::Connecting));
                }
                Some(Event::Stanza(Stanza::Message(m))) => {
                    for (reply, event) in handle_message(m) {
                        if let Some(reply) = reply {
                            let _ = client.send_stanza(reply.into()).await;
                        }
                        if let Some(event) = event {
                            emit(event);
                        }
                    }
                }
                Some(Event::Stanza(Stanza::Presence(p))) => {
                    let mut e = XmppEvent::new(XmppEventKind::Presence);
                    e.jid = p.from.map(|j| j.to_string());
                    e.available = p.type_ == PresenceType::None;
                    emit(e);
                }
                Some(Event::Stanza(_)) => {}
            },
        }
    }

    let _ = tokio::time::timeout(Duration::from_secs(3), client.send_end()).await;
    emit(XmppEvent::new(XmppEventKind::Closed));
}

#[cfg(test)]
mod tests {
    //! Run against the local dev server (docker ejabberd), e.g.:
    //!   SKYLAR_XMPP_HOST=192.168.52.129 cargo test -- --ignored --nocapture
    use super::*;

    fn config(jid: &str, password: &str) -> XmppConfig {
        XmppConfig {
            jid: jid.into(),
            password: password.into(),
            host: std::env::var("SKYLAR_XMPP_HOST").unwrap_or_else(|_| "127.0.0.1".into()),
            port: 5222,
            allow_plaintext: true,
            connect_timeout_secs: 10,
        }
    }

    fn start(cfg: XmppConfig) -> (mpsc::UnboundedSender<Command>, mpsc::UnboundedReceiver<XmppEvent>) {
        let (tx, rx) = mpsc::unbounded_channel();
        let (etx, erx) = mpsc::unbounded_channel();
        tokio::spawn(run(cfg, rx, move |e| {
            let _ = etx.send(e);
        }));
        (tx, erx)
    }

    async fn wait_for(
        rx: &mut mpsc::UnboundedReceiver<XmppEvent>,
        kind: XmppEventKind,
    ) -> XmppEvent {
        tokio::time::timeout(Duration::from_secs(15), async {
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

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn signs_in_pings_and_exchanges_a_message() {
        let (alice, mut alice_events) = start(config("alice@localhost", "pass1234"));
        let (bob, mut bob_events) = start(config("bob@localhost", "pass1234"));

        let online = wait_for(&mut alice_events, XmppEventKind::Online).await;
        println!("alice online as {:?}", online.jid);
        wait_for(&mut bob_events, XmppEventKind::Online).await;

        let (reply, rtt) = oneshot::channel();
        alice.send(Command::Ping(reply)).unwrap();
        println!("ping rtt {} ms", rtt.await.unwrap().unwrap());

        let text = format!("hello from skylar_bridge test {}", std::process::id());
        alice
            .send(Command::Send {
                id: "test-1".into(),
                to: Jid::new("bob@localhost").unwrap(),
                body: text.clone(),
            })
            .unwrap();
        loop {
            let m = wait_for(&mut bob_events, XmppEventKind::Message).await;
            if m.text.as_deref() == Some(text.as_str()) {
                assert!(m.jid.unwrap().starts_with("alice@localhost"));
                assert_eq!(m.id.as_deref(), Some("test-1"));
                break;
            }
        }
        // Server ack, then bob's client auto-sends a delivery receipt.
        let acked = wait_for(&mut alice_events, XmppEventKind::Acked).await;
        assert_eq!(acked.id.as_deref(), Some("test-1"));
        let delivered = wait_for(&mut alice_events, XmppEventKind::Delivered).await;
        assert_eq!(delivered.id.as_deref(), Some("test-1"));

        bob.send(Command::ChatState {
            to: Jid::new("alice@localhost").unwrap(),
            state: ChatState::Composing,
        })
        .unwrap();
        let typing = wait_for(&mut alice_events, XmppEventKind::ChatState).await;
        assert_eq!(typing.text.as_deref(), Some("composing"));

        bob.send(Command::Displayed {
            to: Jid::new("alice@localhost").unwrap(),
            id: "test-1".into(),
        })
        .unwrap();
        let read = wait_for(&mut alice_events, XmppEventKind::Displayed).await;
        assert_eq!(read.id.as_deref(), Some("test-1"));

        alice.send(Command::Close).unwrap();
        bob.send(Command::Close).unwrap();
        wait_for(&mut alice_events, XmppEventKind::Closed).await;
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn wrong_password_fails_instead_of_hanging() {
        let mut cfg = config("alice@localhost", "wrong-password");
        cfg.connect_timeout_secs = 3;
        let (_tx, mut events) = start(cfg);
        let failed = wait_for(&mut events, XmppEventKind::ConnectFailed).await;
        println!("{}", failed.text.unwrap());
    }
}
