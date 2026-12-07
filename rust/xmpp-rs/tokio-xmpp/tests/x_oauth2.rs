//! Skylar (not part of upstream xmpp-rs): SASL mechanism selection with an
//! OAuth 2.0 token (X-OAUTH2) or a password.
//!
//! The `offline` tests run against an in-memory fake server. The `live` tests
//! need the local dev XMPP server (ejabberd) and a fresh token:
//!
//! ```sh
//! export SKYLAR_XMPP_HOST=192.168.52.129
//! export SKYLAR_TEST_OAUTH_USER=alice@localhost
//! export SKYLAR_TEST_OAUTH_TOKEN=$(docker exec commsdk-xmpp-1 \
//!     ejabberdctl oauth_issue_token alice@localhost 600 sasl_auth | cut -f1)
//! cargo test -p tokio-xmpp --no-default-features \
//!     --features starttls,insecure-tcp,ring,rustls-native-certs \
//!     --test x_oauth2 -- --ignored
//! ```

mod offline {
    use futures::{SinkExt, StreamExt};
    use tokio::io::{BufStream, DuplexStream};
    use tokio_xmpp::client_login;
    use tokio_xmpp::error::{AuthError, Error};
    use tokio_xmpp::parsers::{
        ns,
        sasl::{Auth, Mechanism, Nonza, Success},
        stream_features::StreamFeatures,
    };
    use tokio_xmpp::sasl::common::{Credentials, Secret};
    use tokio_xmpp::xmlstream::{
        accept_stream, initiate_stream, FallibleStreamElement, ReadError, StreamHeader, Timeouts,
        XmppStream, XmppStreamElement,
    };

    /// Accepts one stream, offers `mechanisms`, and answers the first
    /// `<auth/>` with `<success/>`. Returns that `<auth/>`, or `None` if the
    /// client sent none.
    async fn fake_server(io: DuplexStream, mechanisms: &[&str]) -> Option<Auth> {
        let accepted = accept_stream(BufStream::new(io), ns::JABBER_CLIENT, Timeouts::tight())
            .await
            .unwrap();
        let pending = accepted
            .send_header(StreamHeader {
                from: Some("localhost".into()),
                to: None,
                id: Some("fake".into()),
            })
            .await
            .unwrap();
        let mut features = StreamFeatures::default();
        features.sasl_mechanisms = mechanisms.iter().map(|m| m.to_string()).collect();
        let mut stream: XmppStream<_> = pending
            .send_features::<FallibleStreamElement>(&features)
            .await
            .unwrap();
        loop {
            match stream.next().await {
                Some(Ok(el)) => match el.into_read_error() {
                    Ok(XmppStreamElement::Sasl(Nonza::Auth(auth))) => {
                        stream
                            .send(&XmppStreamElement::Sasl(Nonza::Success(Success {
                                data: Vec::new(),
                            })))
                            .await
                            .unwrap();
                        return Some(auth);
                    }
                    other => panic!("unexpected element: {other:?}"),
                },
                Some(Err(ReadError::SoftTimeout)) => continue,
                _ => return None,
            }
        }
    }

    /// Runs the SASL step with `secret` against a fake server offering
    /// `mechanisms`. Returns the client's result and the `<auth/>` it sent.
    async fn login(
        secret: Secret,
        mechanisms: &'static [&'static str],
    ) -> (Result<(), Error>, Option<Auth>) {
        let (client_io, server_io) = tokio::io::duplex(65536);
        let server = tokio::spawn(fake_server(server_io, mechanisms));
        let result = async {
            let pending = initiate_stream(
                BufStream::new(client_io),
                ns::JABBER_CLIENT,
                StreamHeader {
                    from: None,
                    to: Some("localhost".into()),
                    id: None,
                },
                Timeouts::tight(),
            )
            .await?;
            let (features, stream): (_, XmppStream<_>) = pending.recv_features().await?;
            let mut creds = Credentials::default().with_username("alice");
            creds.secret = secret;
            client_login(stream, features.sasl_mechanisms, creds).await?;
            Ok(())
        }
        .await;
        (result, server.await.unwrap())
    }

    const ALL: &[&str] = &[
        "SCRAM-SHA-256",
        "SCRAM-SHA-1",
        "PLAIN",
        "X-OAUTH2",
        "ANONYMOUS",
    ];

    #[tokio::test]
    async fn token_uses_x_oauth2() {
        let (result, auth) = login(Secret::oauth2_token("t0k3n"), ALL).await;
        result.unwrap();
        let auth = auth.unwrap();
        assert_eq!(auth.mechanism, Mechanism::XOAuth2);
        assert_eq!(auth.data, b"\0alice\0t0k3n");
    }

    #[tokio::test]
    async fn token_is_never_sent_through_a_password_mechanism() {
        let offered = &["SCRAM-SHA-256", "SCRAM-SHA-1", "PLAIN", "ANONYMOUS"];
        let (result, auth) = login(Secret::oauth2_token("t0k3n"), offered).await;
        assert!(matches!(result, Err(Error::Auth(AuthError::NoMechanism))));
        assert!(auth.is_none());
    }

    #[tokio::test]
    async fn password_keeps_the_upstream_order() {
        let (result, auth) = login(Secret::password_plain("pencil"), ALL).await;
        result.unwrap();
        assert_eq!(auth.unwrap().mechanism, Mechanism::ScramSha256);

        let (result, auth) = login(Secret::password_plain("pencil"), &["PLAIN", "X-OAUTH2"]).await;
        result.unwrap();
        let auth = auth.unwrap();
        assert_eq!(auth.mechanism, Mechanism::Plain);
        assert_eq!(auth.data, b"\0alice\0pencil");
    }

    #[tokio::test]
    async fn unusable_secret_does_not_panic() {
        // PLAIN cannot use a PBKDF2 digest; this used to panic.
        let digest = Secret::password_pbkdf2("SHA-1", vec![1, 2, 3], 4096, vec![0; 20]);
        let (result, auth) = login(digest, &["PLAIN"]).await;
        assert!(matches!(result, Err(Error::Auth(AuthError::NoMechanism))));
        assert!(auth.is_none());

        // No secret at all; this also used to panic.
        let (result, auth) = login(Secret::None, &["SCRAM-SHA-1", "PLAIN", "ANONYMOUS"]).await;
        result.unwrap();
        assert_eq!(auth.unwrap().mechanism, Mechanism::Anonymous);
    }
}

#[cfg(feature = "insecure-tcp")]
mod live {
    use std::time::Duration;

    use futures::StreamExt;
    use tokio_xmpp::connect::{DnsConfig, ServerConnector, TcpServerConnector};
    use tokio_xmpp::error::{AuthError, Error};
    use tokio_xmpp::jid::{BareJid, Jid};
    use tokio_xmpp::parsers::{ns, sasl::DefinedCondition};
    use tokio_xmpp::sasl::common::Credentials;
    use tokio_xmpp::xmlstream::{Timeouts, XmppStream};
    use tokio_xmpp::{client_login, Client, Event};

    fn env(name: &str) -> String {
        std::env::var(name).unwrap_or_else(|_| panic!("set {name} to run this test"))
    }

    fn dns() -> DnsConfig {
        let host = std::env::var("SKYLAR_XMPP_HOST").unwrap_or_else(|_| "127.0.0.1".into());
        DnsConfig::no_srv(&host, 5222)
    }

    fn user() -> BareJid {
        BareJid::new(&env("SKYLAR_TEST_OAUTH_USER")).expect("SKYLAR_TEST_OAUTH_USER is a bare JID")
    }

    /// Runs only the SASL step with `token`, so a refusal is reported instead
    /// of being retried like [`Client`] does.
    async fn sasl_with_token(token: &str) -> Result<(), Error> {
        let jid = Jid::from(user());
        let (pending, channel_binding) = TcpServerConnector::from(dns())
            .connect(&jid, ns::JABBER_CLIENT, Timeouts::tight())
            .await?;
        let (features, stream): (_, XmppStream<_>) = pending.recv_features().await?;
        assert!(
            features.sasl_mechanisms.contains("X-OAUTH2"),
            "server does not offer X-OAUTH2: {:?}",
            features.sasl_mechanisms
        );
        let creds = Credentials::default()
            .with_username(jid.node().unwrap().as_str())
            .with_oauth2_token(token)
            .with_channel_binding(channel_binding);
        client_login(stream, features.sasl_mechanisms, creds).await?;
        Ok(())
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn token_login_goes_online() {
        let mut client = Client::new_plaintext_with_token(
            user(),
            env("SKYLAR_TEST_OAUTH_TOKEN"),
            dns(),
            Timeouts::tight(),
        );
        let online = tokio::time::timeout(Duration::from_secs(20), async {
            loop {
                match client.next().await {
                    Some(Event::Online { bound_jid, .. }) => return bound_jid,
                    Some(_) => continue,
                    None => panic!("client stopped before going online"),
                }
            }
        })
        .await
        .expect("not online within 20 s");
        assert_eq!(online.to_bare(), user());
        client.send_end().await.unwrap();
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn valid_token_passes_sasl() {
        sasl_with_token(&env("SKYLAR_TEST_OAUTH_TOKEN"))
            .await
            .expect("X-OAUTH2 with a valid token succeeds");
    }

    #[tokio::test]
    #[ignore = "needs the local dev XMPP server"]
    async fn wrong_token_is_refused() {
        match sasl_with_token("not-a-valid-token").await {
            Err(Error::Auth(AuthError::Fail(DefinedCondition::NotAuthorized))) => {}
            other => panic!("expected not-authorized, got {other:?}"),
        }
    }
}
