//! The connection task: owns the tokio-xmpp client, runs commands from the
//! session handle and turns server traffic into events.

use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::anyhow;
use futures_util::StreamExt;
use tokio::sync::{mpsc, oneshot};
use tokio_xmpp::connect::DnsConfig;
use tokio_xmpp::jid::{BareJid, Jid};
use tokio_xmpp::parsers::chatstates::ChatState;
use tokio_xmpp::parsers::ping::Ping;
use tokio_xmpp::parsers::presence::{Presence, Type as PresenceType};
use tokio_xmpp::stanzastream::{StanzaStage, StanzaState};
use tokio_xmpp::xmlstream::Timeouts;
use tokio_xmpp::{Client, Event, IqRequest, IqResponse, Stanza};

use crate::message::{call_signal, chat_message, displayed_marker, handle_message, outgoing_chat};
use crate::{XmppConfig, XmppEvent, XmppEventKind};

pub(crate) enum Command {
    Send { id: String, to: Jid, body: String },
    CallSignal { id: String, to: Jid, payload: String },
    ChatState { to: Jid, state: ChatState },
    Displayed { to: Jid, id: String },
    Ping(oneshot::Sender<anyhow::Result<u64>>),
    Close,
}

/// The secret a session signs in with.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Secret {
    Password(String),
    /// SASL X-OAUTH2 only; never sent through PLAIN or SCRAM.
    Token(String),
}

/// Turns the config into the JID to sign in as (bare, or full when a
/// resource is set, so tokio-xmpp binds exactly that resource) and the
/// secret. Errors are user-facing `ConnectFailed` texts.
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

pub(crate) async fn run(
    config: XmppConfig,
    mut rx: mpsc::UnboundedReceiver<Command>,
    emit: impl Fn(XmppEvent) + Send + Sync + 'static,
) {
    let emit = Arc::new(emit);
    let fail = |text: String| {
        let mut e = XmppEvent::new(XmppEventKind::ConnectFailed);
        e.text = Some(text);
        emit(e);
    };

    let (jid, secret) = match login(&config) {
        Ok(login) => login,
        Err(text) => return fail(text),
    };
    let credential = match secret {
        Secret::Password(_) => "password",
        Secret::Token(_) => "token",
    };
    let domain = Jid::from(jid.domain().to_owned());
    let dns = DnsConfig::NoSrv {
        host: config.host.clone(),
        port: config.port,
        resolver: None,
    };
    // Notice a dead link within about a minute instead of the default ten.
    let timeouts = Timeouts::tight();
    let mut client = match (secret, config.allow_plaintext) {
        (Secret::Password(p), true) => Client::new_plaintext(jid, p, dns, timeouts),
        (Secret::Password(p), false) => Client::new_starttls(jid, p, dns, timeouts),
        (Secret::Token(t), true) => Client::new_plaintext_with_token(jid, t, dns, timeouts),
        (Secret::Token(t), false) => Client::new_starttls_with_token(jid, t, dns, timeouts),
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
                     account and {credential}.",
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
                    match client.send_stanza(outgoing_chat(id.clone(), to, body).into()).await {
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
                Some(Command::CallSignal { id, to, payload }) => {
                    if let Err(e) = client.send_stanza(call_signal(id.clone(), to, payload).into()).await {
                        log::warn!("call signal failed: {e}");
                        let mut ev = XmppEvent::new(XmppEventKind::SendFailed);
                        ev.id = Some(id);
                        emit(ev);
                    }
                }
                Some(Command::ChatState { to, state }) => {
                    let _ = client.send_stanza(chat_message(to).with_payload(state).into()).await;
                }
                Some(Command::Displayed { to, id }) => {
                    let _ = client.send_stanza(displayed_marker(to, id).into()).await;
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
    //!   SKYLAR_XMPP_HOST=192.168.52.129 cargo test -p skylar-xmpp-core -- --ignored --nocapture
    use super::*;

    fn config(jid: &str, password: &str) -> XmppConfig {
        XmppConfig {
            jid: jid.into(),
            password: password.into(),
            token: None,
            resource: None,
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
        let (_tx, mut events) = start(cfg);
        let failed = wait_for(&mut events, XmppEventKind::ConnectFailed).await;
        assert!(failed.text.unwrap().contains("token is empty"));
    }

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
        let (tx, mut events) = start(cfg);

        let online = wait_for(&mut events, XmppEventKind::Online).await;
        let bound = Jid::new(online.jid.as_deref().unwrap()).unwrap();
        println!("token login online as {bound}");
        assert_eq!(bound.to_bare().to_string(), user);
        assert_eq!(bound.resource().map(|r| r.as_str()), Some(resource.as_str()));

        let (reply, rtt) = oneshot::channel();
        tx.send(Command::Ping(reply)).unwrap();
        rtt.await.unwrap().unwrap();
        tx.send(Command::Close).unwrap();
        wait_for(&mut events, XmppEventKind::Closed).await;
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn wrong_token_fails_instead_of_hanging() {
        let mut cfg = config("alice@localhost", "pass1234");
        cfg.token = Some("not-a-real-token".into());
        cfg.connect_timeout_secs = 3;
        let (_tx, mut events) = start(cfg);
        let failed = wait_for(&mut events, XmppEventKind::ConnectFailed).await;
        let text = failed.text.unwrap();
        println!("{text}");
        assert!(text.contains("token"));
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

        let text = format!("hello from skylar-xmpp-core test {}", std::process::id());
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
    async fn wrong_password_fails_instead_of_hanging() {
        let mut cfg = config("alice@localhost", "wrong-password");
        cfg.connect_timeout_secs = 3;
        let (_tx, mut events) = start(cfg);
        let failed = wait_for(&mut events, XmppEventKind::ConnectFailed).await;
        println!("{}", failed.text.unwrap());
    }
}
