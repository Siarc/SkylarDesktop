# Network-fault tests

`skylar-xmpp-core`'s pass mark for reliability: numbered messages from A to
B while the link breaks, and **every message arrives exactly once, every
delivery receipt comes back, nothing is reported as failed**.

The tests run against a throwaway ejabberd started from this folder, never
the shared dev server: one scenario restarts the server.

## Running

From `rust/xmpp-rs/skylar-xmpp-core`:

```bash
tests/fault/start.sh       # ejabberd on 127.0.0.1:15222, accounts fault-a and fault-b
SKYLAR_FAULT_TESTS=1 cargo test -p skylar-xmpp-core --test fault_tests \
    -- --ignored --test-threads=1 --nocapture
tests/fault/stop.sh        # removes the container, its network and the passwords
```

Without `SKYLAR_FAULT_TESTS` the tests are skipped, so
`cargo test -- --ignored` against the dev server does not run them.
`SKYLAR_FAULT_LOG=debug` prints the core's and tokio-xmpp's logs. The suite
takes about 75 s.

## The rig

- `docker-compose.yml`: the official `ghcr.io/processone/ejabberd:26.09`
  image, project and network `skylar-xmpp-fault`, container
  `skylar-xmpp-fault-ejabberd`, port `127.0.0.1:15222` only. It does not
  touch the dev stacks (`commsdk_default`, ports 5222/5223/5280/5443/7880/
  8000).
- `ejabberd.yml`: c2s on 5222 with plain TCP allowed (test only), stream
  management with resumption (`resume_timeout: 600`, `max_ack_queue: 5000`,
  `resend_on_timeout: true`), MAM (`default: always`), carbons, offline
  storage (20,000 messages), roster versioning; the same settings as the dev
  server's template, without the c2s shaper so the suite runs fast.
- `start.sh`: starts the container, waits for it, and registers `fault-a`
  and `fault-b` with random passwords (`openssl rand`). The passwords are
  written only to `.state/accounts` (git-ignored, mode 600), never printed.
- `proxy.rs`: a TCP fault proxy inside the test process, one per client, so
  a fault can hit one side or both. It can **cut** (reset every open
  connection), **stall** (blackhole: nothing moves, nothing is lost),
  **drop silently** (the server side closes, the client hears nothing, like
  a route that vanished), **refuse** new connections, add **latency**, and
  **record** what the server sends (for the stanza fixtures).
- `../fault_tests.rs`: the scenarios. Each test plays the app: it
  deduplicates by origin id, catches up from the archive (`catch_up` from
  the last stanza id) after every fresh session, and waits for every
  message and every receipt. The tests refuse to restart a container whose
  name does not start with `skylar-xmpp-fault`.

## Scenarios

| | Fault | Expected |
|---|---|---|
| a | A's TCP link cut twice mid-stream, 100 ms latency | Resumed (XEP-0198), in order |
| b | A's link blackholed until A reports `Unstable`, then the old route dies silently | `Unstable` after about 10 s, A probes the link and reconnects by itself, resumed |
| c | The server restarts mid-stream | Fresh sessions on both sides, A's outbox re-sends, B catches up from MAM |
| d | `reconnect_now` on a healthy link, then again after the route vanished | First is a no-op (ping probe answered); second reconnects at once and resumes |
| e | Both links cut at once, then both routes vanish and both get `reconnect_now` | Both resume |
| conflict | A second session binds the same resource | The first gets `<conflict/>`, reports `Replaced` and stops; the second stays |

## Results (2026-12-08, ejabberd 26.09, macOS)

| | Sent | Received (unique) | Duplicates dropped | In order | Acked | Receipts | Failed | Time |
|---|---|---|---|---|---|---|---|---|
| a: cut | 60 | 60 | 0 | yes | 60 | 60 | 0 | 8.3 s |
| b: blackhole | 94 | 94 | 0 | yes | 94 | 94 | 0 | 25.6 s |
| c: server restart | 60 | 60 | 53 (archive copies) | no¹ | 60 | 60 | 0 | 9.4 s |
| d: network change | 60 | 60 | 0 | yes | 60 | 60 | 0 | 10.1 s |
| e: both sides | 60 | 60 | 0 | yes | 60 | 60 | 0 | 6.2 s |
| conflict | | | | | | | | the replaced session stopped; the other stayed online |

In (b), A reported `Unstable` 10.4 s into the blackhole, probed the link,
cut it 5.5 s later when the ping got no answer, and was back online
(resumed) 20.4 s in, 2 s after the blackhole ended (the test keeps the
blackhole for 8 s after `Unstable`, so the first reconnect attempt also
stalls). In (c) the duplicates
are messages B got live and again from the archive catch-up; the origin id
drops them.

¹ Order is not guaranteed across a fresh session: messages queued while
offline go out before the outbox re-sends the unacked ones, and archive
results arrive after live ones. The app orders by the message's own time.

## Bugs these tests found (fixed)

1. **No reconnect after a server restart** (scenario c). ejabberd answers a
   resumption attempt for a session that no longer exists with `<failed/>`
   without `h`; xmpp-parsers required `h`, so tokio-xmpp dropped the
   connection and tried the same resumption again, forever. Fixed in
   `parsers/src/sm.rs` (recorded in `SKYLAR_UPSTREAM.md`).
2. **A blackholed link took over a minute to notice** (scenario b). The
   core reported `Unstable` after 10 s but waited for the stream's read
   timeout (60 + 15 s). Now, while acks or replies lag, it pings the server
   once per lag period and cuts the link if the ping gets no answer in 5 s,
   so it starts reconnecting after about 15 s.
3. **`reconnect_now` while reconnecting did not restart the attempt**
   (scenario e, 80 s before the fix, 6 s after). When the network changed
   during a reconnect, the attempt or stream still being negotiated on the
   old route hung until its timeouts. Now it is cut and retried at once.
4. **`<conflict/>` made two sessions replace each other forever** (3a gap).
   tokio-xmpp answered the server's stream error as an unknown element and
   reconnected; now the error reaches the core (`StreamEvent::Error`), which
   emits `Replaced` and stops.

## Not covered yet

- TLS (the rig uses plain TCP), DNS failures, and IPv6.
- The app's own handling: persisting the last stanza id and catching up
  after a fresh session are done here by the test, standing in for the app
  (phase 3d, app side).
- Messages that B only gets from the archive are never receipted (by
  design: archive copies are not answered). It did not happen in these
  runs, because ejabberd re-routes unacked stanzas of a dead session to
  offline storage (`resend_on_timeout: true`), which delivers them live.
  A server without that setting would leave the sender without receipts.
