//! Getting a signed-in stream: transport (plain TCP, STARTTLS or direct
//! TLS), TLS pinning, SASL, and the reconnect policy.
//!
//! The core drives tokio-xmpp's `StanzaStream` (XEP-0198 acks, resumption,
//! resource binding) with its own connector instead of upstream's
//! reconnector, which retries forever with no jitter and also on a wrong or
//! revoked password (upstream issue #163). Ours:
//! - waits with exponential backoff and jitter (`backoff.rs`), reconnecting
//!   at once after a connection that was stable for [`STABLE_AFTER`];
//! - stops on an authentication failure and hands it to the worker, which
//!   emits `AuthFailed` and ends the session;
//! - can be told to reconnect now: skip the wait, or cut a dead link
//!   (every transport is wrapped in a kill switch).

use std::borrow::Cow;
use std::future::Future;
use std::io;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use futures_util::{SinkExt, StreamExt};
use tokio::io::{AsyncRead, AsyncWrite, BufStream, ReadBuf};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot, Notify};
use tokio_rustls::rustls::pki_types::ServerName;
use tokio_rustls::rustls::ClientConfig;
use tokio_rustls::TlsConnector;
use tokio_util::sync::{CancellationToken, WaitForCancellationFutureOwned};
use tokio_xmpp::connect::{DnsConfig, ServerConnector};
use tokio_xmpp::error::{AuthError, Error, ProtocolError};
use tokio_xmpp::jid::Jid;
use tokio_xmpp::parsers::sasl::DefinedCondition as SaslCondition;
use tokio_xmpp::parsers::starttls;
use tokio_xmpp::parsers::{ns, stream_features::StreamFeatures};
use tokio_xmpp::sasl::common::{ChannelBinding, Credentials, Secret};
use tokio_xmpp::stanzastream::Connection;
use tokio_xmpp::xmlstream::{
    initiate_stream, PendingFeaturesRecv, ReadError, StreamHeader, Timeouts, XmppStream, XmppStreamElement,
};

use crate::backoff::{Backoff, Jitter};

/// A connection that stayed up this long resets the backoff, and its loss
/// is retried at once.
pub(crate) const STABLE_AFTER: Duration = Duration::from_secs(30);

/// One connect-and-sign-in attempt may take this long.
pub(crate) const ATTEMPT_TIMEOUT: Duration = Duration::from_secs(20);

// ---------------------------------------------------------------------------
// Transport

/// TCP, or TLS over TCP.
pub(crate) enum Transport {
    Plain(TcpStream),
    Tls(Box<tokio_rustls::client::TlsStream<TcpStream>>),
}

impl AsyncRead for Transport {
    fn poll_read(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Transport::Plain(s) => Pin::new(s).poll_read(cx, buf),
            Transport::Tls(s) => Pin::new(s.as_mut()).poll_read(cx, buf),
        }
    }
}

impl AsyncWrite for Transport {
    fn poll_write(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        match self.get_mut() {
            Transport::Plain(s) => Pin::new(s).poll_write(cx, buf),
            Transport::Tls(s) => Pin::new(s.as_mut()).poll_write(cx, buf),
        }
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Transport::Plain(s) => Pin::new(s).poll_flush(cx),
            Transport::Tls(s) => Pin::new(s.as_mut()).poll_flush(cx),
        }
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Transport::Plain(s) => Pin::new(s).poll_shutdown(cx),
            Transport::Tls(s) => Pin::new(s.as_mut()).poll_shutdown(cx),
        }
    }
}

/// A transport that fails with `ConnectionAborted` once its token is
/// cancelled, waking whoever waits on it. That is how "reconnect now" cuts a
/// link the OS no longer routes, instead of waiting for timeouts.
pub(crate) struct Killable<S> {
    inner: S,
    killed: Pin<Box<WaitForCancellationFutureOwned>>,
    dead: bool,
}

impl<S> Killable<S> {
    pub(crate) fn new(inner: S, token: CancellationToken) -> Self {
        Self {
            inner,
            killed: Box::pin(token.cancelled_owned()),
            dead: false,
        }
    }

    fn check(&mut self, cx: &mut Context<'_>) -> io::Result<()> {
        if !self.dead && self.killed.as_mut().poll(cx).is_ready() {
            self.dead = true;
        }
        if self.dead {
            Err(io::Error::new(io::ErrorKind::ConnectionAborted, "link cut to reconnect now"))
        } else {
            Ok(())
        }
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for Killable<S> {
    fn poll_read(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        this.check(cx)?;
        Pin::new(&mut this.inner).poll_read(cx, buf)
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for Killable<S> {
    fn poll_write(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        this.check(cx)?;
        Pin::new(&mut this.inner).poll_write(cx, buf)
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        this.check(cx)?;
        Pin::new(&mut this.inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if this.dead {
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut this.inner).poll_shutdown(cx)
    }
}

// ---------------------------------------------------------------------------
// Connector

/// How the stream is secured.
#[derive(Clone)]
pub(crate) enum Security {
    /// Plain TCP: the local dev server only (`allow_plaintext`).
    Plaintext,
    /// STARTTLS on the c2s port (usually 5222).
    StartTls(Arc<ClientConfig>),
    /// TLS from the first byte (XEP-0368, usually 5223).
    DirectTls(Arc<ClientConfig>),
}

impl std::fmt::Debug for Security {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Security::Plaintext => "Plaintext",
            Security::StartTls(_) => "StartTls",
            Security::DirectTls(_) => "DirectTls",
        })
    }
}

/// Our `ServerConnector`: every stream it makes is killable by the link.
#[derive(Clone)]
pub(crate) struct Connector {
    pub host: String,
    pub port: u16,
    pub security: Security,
    pub link: Arc<Link>,
}

impl std::fmt::Debug for Connector {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Connector")
            .field("host", &self.host)
            .field("port", &self.port)
            .field("security", &self.security)
            .finish()
    }
}

pub(crate) type Stream = BufStream<Killable<Transport>>;

async fn tls_handshake(
    tcp: TcpStream,
    domain: &str,
    config: Arc<ClientConfig>,
) -> Result<(tokio_rustls::client::TlsStream<TcpStream>, ChannelBinding), Error> {
    let name = ServerName::try_from(domain.to_owned())
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, format!("bad server name {domain}: {e}")))?;
    let tls = TlsConnector::from(config).connect(name, tcp).await?;
    // Same channel binding as upstream: tls-exporter on TLS 1.3 only.
    let (_, conn) = tls.get_ref();
    let binding = match conn.protocol_version() {
        Some(tokio_rustls::rustls::ProtocolVersion::TLSv1_3) => conn
            .export_keying_material(vec![0u8; 32], b"EXPORTER-Channel-Binding", None)
            .map(ChannelBinding::TlsExporter)
            .unwrap_or(ChannelBinding::None),
        _ => ChannelBinding::None,
    };
    Ok((tls, binding))
}

/// `<starttls/>` → `<proceed/>`, then hands back the raw TCP stream.
async fn negotiate_starttls(mut stream: XmppStream<BufStream<TcpStream>>) -> Result<TcpStream, Error> {
    stream
        .send(&XmppStreamElement::Starttls(starttls::Nonza::Request(starttls::Request)))
        .await?;
    loop {
        match stream.next().await.map(|v| v.and_then(|v| v.into_read_error())) {
            Some(Ok(XmppStreamElement::Starttls(starttls::Nonza::Proceed(_)))) => break,
            Some(Ok(_)) | Some(Err(ReadError::SoftTimeout)) => (),
            Some(Err(ReadError::HardError(e))) => return Err(e.into()),
            Some(Err(ReadError::ParseError(e))) => return Err(io::Error::new(io::ErrorKind::InvalidData, e).into()),
            None | Some(Err(ReadError::StreamFooterReceived)) => return Err(Error::Disconnected),
        }
    }
    Ok(stream.into_inner().into_inner())
}

impl ServerConnector for Connector {
    type Stream = Stream;

    async fn connect(
        &self,
        jid: &Jid,
        ns: &'static str,
        timeouts: Timeouts,
    ) -> Result<(PendingFeaturesRecv<Self::Stream>, ChannelBinding), Error> {
        let domain = jid.domain().as_str();
        let header = |from: Option<Cow<'static, str>>| StreamHeader {
            to: Some(Cow::Owned(domain.to_owned())),
            from,
            id: None,
        };
        let tcp = DnsConfig::NoSrv {
            host: self.host.clone(),
            port: self.port,
            resolver: None,
        }
        .resolve()
        .await?;
        let kill = self.link.new_transport();
        let (transport, binding, from) = match &self.security {
            Security::Plaintext => (Transport::Plain(tcp), ChannelBinding::None, None),
            Security::StartTls(config) => {
                let stream = initiate_stream(BufStream::new(tcp), ns, header(None), timeouts).await?;
                let (features, stream) = stream.recv_features().await?;
                if !features.can_starttls() {
                    return Err(Error::Protocol(ProtocolError::NoTls));
                }
                let tcp = negotiate_starttls(stream).await?;
                let (tls, binding) = tls_handshake(tcp, domain, config.clone()).await?;
                (Transport::Tls(Box::new(tls)), binding, None)
            }
            Security::DirectTls(config) => {
                let (tls, binding) = tls_handshake(tcp, domain, config.clone()).await?;
                // As upstream: servers want `from` to offer SASL2 on direct TLS.
                let from = Some(Cow::Owned(jid.to_bare().to_string()));
                (Transport::Tls(Box::new(tls)), binding, from)
            }
        };
        let stream = BufStream::new(Killable::new(transport, kill));
        Ok((initiate_stream(stream, ns, header(from), timeouts).await?, binding))
    }
}

/// Connects and authenticates, without binding (the `StanzaStream` binds or
/// resumes). Mirrors tokio-xmpp's private `client_auth`.
pub(crate) async fn authenticate(
    connector: &Connector,
    jid: &Jid,
    secret: Secret,
    timeouts: Timeouts,
) -> Result<(StreamFeatures, XmppStream<Stream>), Error> {
    let (stream, binding) = connector.connect(jid, ns::JABBER_CLIENT, timeouts).await?;
    let (features, stream) = stream.recv_features().await?;
    let mut creds = Credentials::default().with_channel_binding(binding);
    if let Some(node) = jid.node() {
        creds = creds.with_username(node.as_str());
    }
    creds.secret = secret;
    let stream = tokio_xmpp::client_login(stream, features.sasl_mechanisms, creds).await?;
    let stream = stream
        .send_header(StreamHeader {
            to: Some(Cow::Owned(jid.domain().to_string())),
            from: None,
            id: None,
        })
        .await?;
    Ok(stream.recv_features().await?)
}

// ---------------------------------------------------------------------------
// Reconnect policy

/// The outcome of one failed attempt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum AttemptError {
    /// Retrying cannot help (wrong or revoked password or token): stop.
    Auth(String),
    /// Network, TLS or server trouble: retry later.
    Retry(String),
}

fn sasl_reason(condition: &SaslCondition) -> Option<&'static str> {
    Some(match condition {
        SaslCondition::NotAuthorized => "The server rejected the password or token (not-authorized)",
        SaslCondition::AccountDisabled => "The account is disabled",
        SaslCondition::CredentialsExpired => "The password or token has expired",
        SaslCondition::InvalidAuthzid | SaslCondition::InvalidMechanism | SaslCondition::MechanismTooWeak => {
            "The server does not accept this way of signing in"
        }
        SaslCondition::EncryptionRequired => "The server requires an encrypted connection to sign in",
        // Worth retrying: a server hiccup, not the credentials.
        SaslCondition::TemporaryAuthFailure
        | SaslCondition::Aborted
        | SaslCondition::IncorrectEncoding
        | SaslCondition::MalformedRequest => return None,
    })
}

/// Sorts a tokio-xmpp error into "stop" or "retry".
pub(crate) fn classify(e: &Error) -> AttemptError {
    match e {
        Error::Auth(AuthError::Fail(condition)) => match sasl_reason(condition) {
            Some(reason) => AttemptError::Auth(reason.into()),
            None => AttemptError::Retry(e.to_string()),
        },
        Error::Auth(AuthError::NoMechanism) => {
            AttemptError::Auth("The server offers no sign-in method for these credentials".into())
        }
        Error::Auth(AuthError::Sasl(e)) => AttemptError::Auth(format!("Sign-in failed: {e}")),
        other => AttemptError::Retry(other.to_string()),
    }
}

struct LinkState {
    backoff: Backoff,
    /// No attempt made yet: the first one starts at once.
    fresh: bool,
    /// The app asked to reconnect now.
    skip_wait: bool,
    connected_at: Option<Instant>,
}

/// Shared between the worker and the connect tasks.
pub(crate) struct Link {
    state: Mutex<LinkState>,
    current: Mutex<CancellationToken>,
    wake: Notify,
    stop: CancellationToken,
}

impl Link {
    pub(crate) fn new(jitter: Jitter) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(LinkState {
                backoff: Backoff::new(jitter),
                fresh: true,
                skip_wait: false,
                connected_at: None,
            }),
            current: Mutex::new(CancellationToken::new()),
            wake: Notify::new(),
            stop: CancellationToken::new(),
        })
    }

    fn state(&self) -> std::sync::MutexGuard<'_, LinkState> {
        self.state.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// A kill token for a new transport; it replaces the previous one.
    fn new_transport(&self) -> CancellationToken {
        let token = CancellationToken::new();
        *self.current.lock().unwrap_or_else(|p| p.into_inner()) = token.clone();
        token
    }

    /// Skip any remaining wait and try at once (with a fresh backoff).
    pub(crate) fn wake_now(&self) {
        {
            let mut s = self.state();
            s.skip_wait = true;
            s.backoff.reset();
        }
        self.wake.notify_waiters();
    }

    /// Cut the current transport and reconnect at once.
    pub(crate) fn kill(&self) {
        self.wake_now();
        self.current.lock().unwrap_or_else(|p| p.into_inner()).cancel();
    }

    /// No more attempts; pending connect tasks give up.
    pub(crate) fn stop(&self) {
        self.stop.cancel();
        self.wake.notify_waiters();
    }

    pub(crate) fn is_stopped(&self) -> bool {
        self.stop.is_cancelled()
    }

    fn connected(&self, now: Instant) {
        let mut s = self.state();
        s.connected_at = Some(now);
    }

    /// The wait before the first attempt of a new reconnect round.
    fn first_wait(&self, now: Instant) -> Duration {
        let mut s = self.state();
        if std::mem::take(&mut s.fresh) || std::mem::take(&mut s.skip_wait) {
            return Duration::ZERO;
        }
        match s.connected_at.take() {
            Some(at) if now.saturating_duration_since(at) >= STABLE_AFTER => {
                s.backoff.reset();
                Duration::ZERO
            }
            _ => s.backoff.next_delay(),
        }
    }

    fn next_wait(&self) -> Duration {
        let mut s = self.state();
        if std::mem::take(&mut s.skip_wait) {
            return Duration::ZERO;
        }
        s.backoff.next_delay()
    }

    /// Sleeps `wait` unless woken or stopped. False when stopped.
    async fn wait(&self, wait: Duration) -> bool {
        if wait.is_zero() {
            return !self.is_stopped();
        }
        let notified = self.wake.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if std::mem::take(&mut self.state().skip_wait) {
            return !self.is_stopped();
        }
        tokio::select! {
            _ = tokio::time::sleep(wait) => {}
            _ = &mut notified => {}
            _ = self.stop.cancelled() => {}
        }
        !self.is_stopped()
    }
}

/// How a reconnect round ended without a connection.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum RoundEnd {
    Stopped,
    Auth(String),
}

/// Tries `attempt` until it connects, authentication fails, or the link is
/// stopped. `on_retry(error, wait)` reports each failure.
pub(crate) async fn reconnect_round<T, F, Fut>(
    link: &Link,
    mut attempt: F,
    mut on_retry: impl FnMut(&str, Duration),
) -> Result<T, RoundEnd>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, AttemptError>>,
{
    let mut wait = link.first_wait(Instant::now());
    loop {
        if !link.wait(wait).await {
            return Err(RoundEnd::Stopped);
        }
        let result = tokio::select! {
            r = attempt() => r,
            _ = link.stop.cancelled() => return Err(RoundEnd::Stopped),
        };
        match result {
            Ok(t) => {
                link.connected(Instant::now());
                return Ok(t);
            }
            Err(AttemptError::Auth(reason)) => return Err(RoundEnd::Auth(reason)),
            Err(AttemptError::Retry(error)) => {
                wait = link.next_wait();
                on_retry(&error, wait);
            }
        }
    }
}

/// What the connect tasks tell the worker.
pub(crate) enum LinkEvent {
    /// An attempt failed; the next one follows after `wait`.
    Retrying { error: String, wait: Duration },
    /// Authentication failed for good. The worker ends the session and then
    /// drops `slot`, which ends the stanza stream.
    AuthFailed {
        reason: String,
        slot: oneshot::Sender<Connection>,
    },
    /// A reconnect round is about to start. The worker answers `true` to
    /// go ahead, `false` to give up (the session is ending, e.g. the server
    /// said another session replaced ours). The stanza stream queues the
    /// reason for a disconnect (a stream error) before it asks to
    /// reconnect, so the worker reads that first and never reconnects into
    /// a takeover by mistake.
    Round { go: oneshot::Sender<bool> },
}

/// Everything a connect task needs.
#[derive(Clone)]
pub(crate) struct Dialer {
    pub connector: Connector,
    pub jid: Jid,
    pub secret: Arc<Mutex<Secret>>,
    pub timeouts: Timeouts,
}

impl Dialer {
    async fn attempt(&self) -> Result<(StreamFeatures, XmppStream<Stream>), AttemptError> {
        let secret = self.secret.lock().unwrap_or_else(|p| p.into_inner()).clone();
        match tokio::time::timeout(
            ATTEMPT_TIMEOUT,
            authenticate(&self.connector, &self.jid, secret, self.timeouts),
        )
        .await
        {
            Ok(Ok(ok)) => Ok(ok),
            Ok(Err(e)) => Err(classify(&e)),
            Err(_) => Err(AttemptError::Retry(format!(
                "no answer from {}:{} within {} s",
                self.connector.host,
                self.connector.port,
                ATTEMPT_TIMEOUT.as_secs()
            ))),
        }
    }

    /// The reconnector handed to `StanzaStream::new`: each call (first
    /// connect, and every drop) starts one reconnect round.
    pub(crate) fn reconnector(
        self,
        events: mpsc::UnboundedSender<LinkEvent>,
    ) -> Box<dyn FnMut(Option<String>, oneshot::Sender<Connection>) + Send + 'static> {
        Box::new(move |_preferred_location, slot| {
            let dialer = self.clone();
            let events = events.clone();
            tokio::spawn(async move {
                let link = dialer.connector.link.clone();
                let (go, allowed) = oneshot::channel();
                if events.send(LinkEvent::Round { go }).is_err() || allowed.await != Ok(true) {
                    // The session is ending: dropping the slot ends the
                    // stanza stream.
                    drop(slot);
                    return;
                }
                let round = reconnect_round(
                    &link,
                    || dialer.attempt(),
                    |error, wait| {
                        log::info!("xmpp connect failed: {error}; next attempt in {wait:?}");
                        let _ = events.send(LinkEvent::Retrying {
                            error: error.to_owned(),
                            wait,
                        });
                    },
                )
                .await;
                match round {
                    Ok((features, stream)) => {
                        let connection = Connection {
                            stream: stream.box_stream(),
                            features,
                            identity: dialer.jid.clone(),
                        };
                        if let Err(mut unused) = slot.send(connection) {
                            // The stanza stream is gone; close politely.
                            let close = <tokio_xmpp::stanzastream::XmppStream as SinkExt<&tokio_xmpp::Stanza>>::close(&mut unused.stream);
                            let _ = tokio::time::timeout(Duration::from_secs(3), close).await;
                        }
                    }
                    Err(RoundEnd::Auth(reason)) => {
                        let _ = events.send(LinkEvent::AuthFailed { reason, slot });
                    }
                    // Dropping the slot ends the stanza stream (see
                    // SKYLAR_UPSTREAM.md: no panic on an aborted reconnect).
                    Err(RoundEnd::Stopped) => drop(slot),
                }
            });
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};

    fn link() -> Arc<Link> {
        Link::new(Jitter::seeded(7))
    }

    #[test]
    fn auth_failures_stop_and_network_errors_retry() {
        let e = Error::Auth(AuthError::Fail(SaslCondition::NotAuthorized));
        assert!(matches!(classify(&e), AttemptError::Auth(r) if r.contains("not-authorized")));
        let e = Error::Auth(AuthError::Fail(SaslCondition::CredentialsExpired));
        assert!(matches!(classify(&e), AttemptError::Auth(_)));
        let e = Error::Auth(AuthError::Fail(SaslCondition::AccountDisabled));
        assert!(matches!(classify(&e), AttemptError::Auth(_)));
        let e = Error::Auth(AuthError::NoMechanism);
        assert!(matches!(classify(&e), AttemptError::Auth(_)));
        let e = Error::Auth(AuthError::Fail(SaslCondition::TemporaryAuthFailure));
        assert!(matches!(classify(&e), AttemptError::Retry(_)));
        let e = Error::Io(io::Error::new(io::ErrorKind::ConnectionRefused, "refused"));
        assert!(matches!(classify(&e), AttemptError::Retry(r) if r.contains("refused")));
        assert!(matches!(classify(&Error::Disconnected), AttemptError::Retry(_)));
        assert!(matches!(classify(&Error::Protocol(ProtocolError::NoTls)), AttemptError::Retry(_)));
    }

    #[tokio::test(start_paused = true)]
    async fn retries_with_growing_waits_until_connected() {
        let link = link();
        let calls = AtomicU32::new(0);
        let mut waits = Vec::new();
        let started = tokio::time::Instant::now();
        let result = reconnect_round(
            &link,
            || async {
                if calls.fetch_add(1, Ordering::SeqCst) < 4 {
                    Err(AttemptError::Retry("refused".into()))
                } else {
                    Ok("connected")
                }
            },
            |_, wait| waits.push(wait),
        )
        .await;
        assert_eq!(result, Ok("connected"));
        assert_eq!(calls.load(Ordering::SeqCst), 5);
        // Equal jitter: 1st in [0.5,1], 2nd in [1,2], 3rd in [2,4], 4th in [4,8] s.
        let bounds = [(500, 1000), (1000, 2000), (2000, 4000), (4000, 8000)];
        for (wait, (lo, hi)) in waits.iter().zip(bounds) {
            let ms = wait.as_millis() as u64;
            assert!((lo..=hi).contains(&ms), "{ms} ms not in [{lo}, {hi}]");
        }
        let total: Duration = waits.iter().sum();
        assert!(started.elapsed() >= total);
    }

    #[tokio::test(start_paused = true)]
    async fn auth_failure_ends_the_round_without_retrying() {
        let link = link();
        let calls = AtomicU32::new(0);
        let result: Result<(), _> = reconnect_round(
            &link,
            || async {
                calls.fetch_add(1, Ordering::SeqCst);
                Err(AttemptError::Auth("not-authorized".into()))
            },
            |_, _| panic!("must not retry"),
        )
        .await;
        assert_eq!(result, Err(RoundEnd::Auth("not-authorized".into())));
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[tokio::test(start_paused = true)]
    async fn a_revoked_secret_on_a_later_reconnect_also_stops() {
        // First round connects; the link drops; the next round meets a
        // rejected secret and must stop instead of looping (issue #163).
        let link = link();
        let first: Result<(), _> = reconnect_round(&link, || async { Ok(()) }, |_, _| {}).await;
        assert!(first.is_ok());
        let calls = AtomicU32::new(0);
        let second: Result<(), _> = reconnect_round(
            &link,
            || async {
                if calls.fetch_add(1, Ordering::SeqCst) == 0 {
                    Err(AttemptError::Retry("connection reset".into()))
                } else {
                    Err(AttemptError::Auth("revoked".into()))
                }
            },
            |_, _| {},
        )
        .await;
        assert_eq!(second, Err(RoundEnd::Auth("revoked".into())));
        assert_eq!(calls.load(Ordering::SeqCst), 2);
    }

    #[tokio::test(start_paused = true)]
    async fn wake_now_skips_the_wait() {
        let link = link();
        // Burn the "first attempt is immediate" credit and grow the backoff.
        link.first_wait(Instant::now());
        for _ in 0..6 {
            link.next_wait();
        }
        let l2 = link.clone();
        let round = tokio::spawn(async move {
            let started = tokio::time::Instant::now();
            let r: Result<(), _> = reconnect_round(&l2, || async { Ok(()) }, |_, _| {}).await;
            (r, started.elapsed())
        });
        tokio::time::sleep(Duration::from_millis(100)).await;
        link.wake_now();
        let (r, elapsed) = round.await.unwrap();
        assert!(r.is_ok());
        assert!(elapsed < Duration::from_secs(1), "woke after {elapsed:?}");
    }

    #[tokio::test(start_paused = true)]
    async fn stop_ends_a_waiting_round() {
        let link = link();
        link.first_wait(Instant::now());
        let l2 = link.clone();
        let round = tokio::spawn(async move {
            reconnect_round::<(), _, _>(&l2, || async { Err(AttemptError::Retry("x".into())) }, |_, _| {}).await
        });
        tokio::time::sleep(Duration::from_secs(1)).await;
        link.stop();
        assert_eq!(round.await.unwrap(), Err(RoundEnd::Stopped));
    }

    #[test]
    fn a_stable_connection_resets_the_backoff() {
        let link = link();
        let now = Instant::now();
        assert_eq!(link.first_wait(now), Duration::ZERO, "first attempt is immediate");
        for _ in 0..5 {
            link.next_wait();
        }
        // Dropped shortly after connecting: keep backing off.
        link.connected(now);
        assert!(link.first_wait(now + Duration::from_secs(5)) >= Duration::from_secs(16));
        // Dropped after a stable connection: reconnect at once, fresh backoff.
        link.connected(now);
        assert_eq!(link.first_wait(now + STABLE_AFTER), Duration::ZERO);
        assert!(link.next_wait() <= Duration::from_secs(1));
    }

    #[tokio::test]
    async fn kill_cuts_a_killable_transport() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (a, mut b) = tokio::io::duplex(64);
        let link = link();
        let token = link.new_transport();
        let mut k = Killable::new(a, token);
        b.write_all(b"hi").await.unwrap();
        let mut buf = [0u8; 2];
        k.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"hi");
        // A read blocked on an idle link wakes up with an error when killed.
        let reader = tokio::spawn(async move {
            let mut buf = [0u8; 1];
            k.read(&mut buf).await
        });
        tokio::task::yield_now().await;
        link.kill();
        let err = reader.await.unwrap().unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::ConnectionAborted);
        drop(b);
    }
}
