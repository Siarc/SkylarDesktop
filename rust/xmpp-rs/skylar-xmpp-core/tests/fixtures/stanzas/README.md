# Recorded stanza fixtures

Real stanzas as ejabberd 26.09 sends them to a client, captured from the
throwaway fault-test server (`../../fault/`). The unit tests in
`src/fixture_tests.rs` feed them through the same code the live session
uses, so a parser or routing change that breaks on real server output fails
offline, without a server.

| File | What it is |
|---|---|
| `presence_own_device.xml` | Available presence of our own other device (`/laptop`), with caps |
| `message_chat.xml` | A chat message from a contact, with origin id, receipt request and the server's stanza id |
| `message_receipt.xml` | A delivery receipt (XEP-0184) |
| `message_displayed.xml` | A read marker (XEP-0333) |
| `message_chat_state.xml` | A typing notification (XEP-0085) |
| `carbon_received.xml` | A carbon of a message our other device received (XEP-0280) |
| `carbon_sent.xml` | A carbon of a message our other device sent |
| `iq_roster_push.xml` | A roster push after a roster change (RFC 6121 §2.1.6) |
| `mam_result.xml` | One archive result (XEP-0313) |
| `iq_mam_fin.xml` | The `<fin/>` that ends an archive query, with RSM |
| `message_error_bounce.xml` | Our message bounced back (`type="error"`, to a user that does not exist) |
| `iq_error.xml` | An IQ error reply |

The accounts (`fault-a`, `fault-b` on `localhost`) and ids come from the
capture run; nothing in these files is secret. Message ids, query ids and
archive ids differ on every capture, so the tests check structure and the
values inside each file, not fixed ids.

## Capturing more

1. Add the actions to `capture_stanza_fixtures` in `tests/fault_tests.rs`
   (the recorded client is `A`, on its own fault proxy with recording on)
   and a rule that names the new stanza in the classification loop, plus
   its name in the final list of expected files.
2. Run it against the throwaway server:

   ```bash
   cd rust/xmpp-rs/skylar-xmpp-core
   tests/fault/start.sh
   SKYLAR_FAULT_TESTS=1 SKYLAR_CAPTURE_FIXTURES=1 cargo test -p skylar-xmpp-core \
       --test fault_tests capture_stanza_fixtures -- --ignored --nocapture
   tests/fault/stop.sh
   ```

   It rewrites every file here from one fresh run (the first stanza of each
   kind wins).
3. Check the diff (`git diff tests/fixtures/stanzas`): there must be no
   passwords or tokens. The proxy records only what the server sends, never
   the client's SASL exchange.
4. Add a test for the new file in `src/fixture_tests.rs`.

Never capture from the shared dev server: real accounts and contacts would
end up in the repository.
