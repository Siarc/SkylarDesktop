# skylar-xmpp-core

Skylar's XMPP client logic, built on `tokio-xmpp` and `xmpp-parsers` from this workspace. The desktop, Android and iOS apps all use this one crate.

It contains no app-platform code. Each app reaches it through a thin binding that only forwards calls and events:

- Desktop (Flutter): `rust/skylar_bridge/src/api/xmpp.rs` in SkylarDesktop, through flutter_rust_bridge.
- Android and iOS: a UniFFI layer, still to be written.

Encryption is not part of this crate. It lives in the Skylar encryption core; XMPP only carries its payloads.

## What it does today

- Sign in (STARTTLS, or plain TCP for the local dev server), with a deadline on the first sign-in. Either with the account password, or with a per-device ejabberd OAuth token (SASL X-OAUTH2 only, never sent through PLAIN or SCRAM). Optionally binds a given resource (the device id).
- Automatic reconnect and XEP-0198 stream resumption (from tokio-xmpp), server acks per message.
- Presence: announces itself, reports contacts' presence.
- 1:1 chat messages with delivery receipts (XEP-0184), read markers (XEP-0333) and typing (XEP-0085).
- Call signals: `<call xmlns="urn:skylar:call:0">` in a body-less chat message, payload opaque to the crate.
- Ping (XEP-0199).

## API

`XmppSession::new(config)`, then `start(on_event)` to connect. `XmppConfig` is flat for bindings: `jid` (bare), `password`, `token: Option<String>` (when set, X-OAUTH2 login and `password` is ignored), `resource: Option<String>` (when set, bind exactly this resource; otherwise the server picks one), `host`, `port`, `allow_plaintext`, `connect_timeout_secs`. Its `Debug` output hides the password and token. Events arrive as flat `XmppEvent` values (`kind`, `jid`, `id`, `text`, `resumed`, `available`). Commands: `send_message`, `send_call_signal`, `send_chat_state`, `send_displayed`, `ping`, `close`. The crate runs its own tokio runtime, so callers need none.

## Tests

```bash
cd rust/xmpp-rs
cargo test -p skylar-xmpp-core
# Against the local dev server (comm-sdk docker ejabberd). The token test
# needs a fresh token; never write one into a file:
export SKYLAR_XMPP_HOST=<server ip> SKYLAR_XMPP_PASSWORD=<dev password>
export SKYLAR_TEST_OAUTH_USER=alice@localhost
export SKYLAR_TEST_OAUTH_TOKEN=$(docker exec commsdk-xmpp-1 \
    ejabberdctl oauth_issue_token alice@localhost 600 sasl_auth | cut -f1)
cargo test -p skylar-xmpp-core -- --ignored
docker exec commsdk-xmpp-1 ejabberdctl oauth_revoke_token "$SKYLAR_TEST_OAUTH_TOKEN"
```

Network-fault tests (cut links, blackholes, a server restart, network
changes, a takeover of our resource) run against a throwaway ejabberd with
a fault proxy; see `tests/fault/README.md`. Real stanzas recorded from
ejabberd are in `tests/fixtures/stanzas/` and checked offline by
`src/fixture_tests.rs`.
