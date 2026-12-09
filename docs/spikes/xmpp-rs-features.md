# Spike: xmpp-rs as the XMPP client for Skylar Desktop

Date: 2026-12-03. Target: Flutter desktop (Windows, macOS, Linux) calling Rust via flutter_rust_bridge; server is ejabberd.

> **Update 2026-12-07:** xmpp-rs is no longer pulled from crates.io. The whole repository is copied into `rust/xmpp-rs` at upstream commit `1710a6f` (the release of the versions below), and Skylar's XMPP logic moved into `rust/xmpp-rs/skylar-xmpp-core`, shared by the desktop, Android and iOS apps. Behaviour is unchanged. See `rust/xmpp-rs/SKYLAR_UPSTREAM.md`.

## Versions examined

| Crate | Latest release | Released | License | Links |
|---|---|---|---|---|
| `tokio-xmpp` | 6.0.0 | 2026-06-11 | MPL-2.0 | https://crates.io/crates/tokio-xmpp/6.0.0, https://docs.rs/tokio-xmpp/6.0.0 |
| `xmpp` (high level `Agent`) | 0.7.0 | 2026-06-11 | MPL-2.0 | https://crates.io/crates/xmpp/0.7.0, https://docs.rs/xmpp/0.7.0 |
| `xmpp-parsers` | 0.23.0 | 2026-06-11 | MPL-2.0 | https://crates.io/crates/xmpp-parsers/0.23.0, https://docs.rs/xmpp-parsers/0.23.0 |

How this was checked: crates.io API (`https://crates.io/api/v1/crates/<name>`), the published `.crate` sources of those exact versions, the GitLab repo (https://gitlab.com/xmpp-rs/xmpp-rs, `main` at `c2c318ee`, 2026-11-18), and the GitLab issues/MR API. Since the June release, `main` has only 3 commits and all of them touch the `jid` crate, so the GitLab `main` links below match the released 6.0.0 / 0.7.0 / 0.23.0 code line for line.

I also built a small test program against `tokio-xmpp =6.0.0` with `xmpp-parsers =0.23.0`. It uses `Client::new`, `send_iq` to `keys.skylar` with a timeout, and matches on `Event::Online { resumed, .. }`. It built cleanly on macOS for `aarch64-apple-darwin` and `x86_64-apple-darwin`, once with the `ring` backend and once with `aws_lc_rs`, using rustc 1.100.1. I did not try a Windows or Linux build (see section 8).

Legend used below:
- **tokio-xmpp**: implemented in the low-level client.
- **xmpp**: implemented in the high-level `xmpp::Agent`.
- **parsers only**: `xmpp-parsers` has the stanza structs, and we would write the protocol logic.
- **missing**: not in any of the three crates.

---

## Summary table

| # | Feature | Status |
|---|---|---|
| 1 | XEP-0198 acks + resumption | **tokio-xmpp, yes, both** (automatic, in memory only). Not configurable: no `max`, `location` ignored |
| 2 | XEP-0313 MAM + XEP-0059 RSM | **parsers only** (open MR !702 would add it to `xmpp`) |
| 3 | XEP-0280 Carbons | **parsers only** |
| 4 | XEP-0184 receipts / XEP-0333 markers | **parsers only**; for 0333, only `markable` and `displayed` |
| 5 | XEP-0045 MUC | **xmpp**: basic join/leave/message/subject. History control: **parsers only**. Affiliation lists (`muc#admin`): **missing** even in parsers (open MR !698) |
| 6 | Custom IQs / custom payloads | **tokio-xmpp, yes**: `Client::send_iq` returns a future matched by id. Custom message payloads work through `Message.payloads: Vec<Element>` |
| 7 | XEP-0357 push | parsers only; not needed on desktop |
| 8 | TLS | rustls (aws-lc-rs default, or ring) or native-tls. ring is the easiest for cross-builds |
| 9 | Reconnect | **tokio-xmpp, automatic**, exponential 1 s to 30 s, **no jitter**, retries auth failures forever |
| 10 | WebSocket (RFC 7395) | **missing** (parsers only has `<open/>`/`<close/>`); not usable for Flutter web |
| 11 | Health | MPL-2.0 (not AGPL). Roughly yearly major releases with breaking changes, a small team, very little activity since June 2026 |

---

## 1. XEP-0198 Stream Management (the key question)

**Status: tokio-xmpp, yes. Both acks and resumption work, automatically.**

- The `StanzaStream` module doc says: "The stanza stream knows about XMPP and it most importantly knows how to fix a broken connection with a reconnect and how to do this smoothly using XEP-0198 (Stream Management). XEP-0198 is only used if the peer supports it." ([tokio-xmpp/src/stanzastream/mod.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/stanzastream/mod.rs), [docs.rs](https://docs.rs/tokio-xmpp/6.0.0/tokio_xmpp/stanzastream/index.html))
- **Enable with resume**: it sends `<enable resume='true'/>` with `max: None`, so ejabberd's default applies. On reconnect it sends `<resume previd=… h=…/>`. See [negotiation.rs L334-L342](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/stanzastream/negotiation.rs#L334).
- **Retransmission**: on `<resumed h=…/>` it drops the stanzas the server acked and re-sends the rest of the unacked queue ([stream_management.rs L164](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/stanzastream/stream_management.rs#L164)).
- **Acks**: it answers the server's `<r/>` with `<a h=…/>`. It also sends `<r/>` when the read soft timeout fires, as a liveness probe; without SM it sends an XEP-0199 ping instead ([worker.rs L531](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/stanzastream/worker.rs#L531)). 6.0.0 fixed a bug where the client always sent `h='0'` ("Actually count inbound stream management stanzas (!657)", [tokio-xmpp ChangeLog](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/ChangeLog)). **Anything older than 6.0.0 should be avoided for SM.**
- **Per-stanza delivery state**: `send` returns a `StanzaToken`, which moves through Queued, Sent, Acked, or Failed/Dropped. `StanzaToken::wait_for(StanzaStage::Acked)` tells us the server took the stanza. Per the docs, Acked is "only ever reached if the server supports XEP-0198" ([client/mod.rs, `send_stanza` doc](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/client/mod.rs); [docs.rs StanzaToken](https://docs.rs/tokio-xmpp/6.0.0/tokio_xmpp/stanzastream/struct.StanzaToken.html)). This is what our "sent ✓" tick should use.
- **App-visible events**: `tokio_xmpp::Event::Online { bound_jid, features, resumed: bool }`. A successful resume shows up as `resumed: true`; a fresh session after a failed or expired resume shows up as `resumed: false` ([client/worker.rs L80-L100](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/client/worker.rs#L80)). The `Client` layer swallows the `Suspended` event. To show a "connection unstable" banner we would need the lower-level `StanzaStream`, or we infer it from our own timers.
- **If resumption fails** (`<failed/>`, for example because ejabberd's `resume_timeout` ran out): it binds a fresh session and emits `resumed: false` ([negotiation.rs ~L454](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/stanzastream/negotiation.rs#L454)). The module doc warns that without SM "automatic reconnects are still done, but with more undetectable data loss". **On a fresh session our code must**: send presence again, enable carbons again, join MUCs again, catch up through MAM, and re-send any outbound stanza whose `StanzaToken` never reached `Acked`.

Limits and gaps:
- SM state lives only in memory. If the app process restarts, the session cannot be resumed. That is expected for any client.
- The server's preferred `location` for resumption is parsed but not used (`// TODO: pass this to the reconnection logic.`, [stream_management.rs L22](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/stanzastream/stream_management.rs#L22)). This does not matter for a single ejabberd node behind one hostname.
- We cannot request a resume `max`. ejabberd's `mod_stream_mgmt` default `resume_timeout` is 300 s and can be configured on the server (https://docs.ejabberd.im/admin/configuration/modules/#mod-stream-mgmt).
- Dead-link detection defaults are slow: `Timeouts::default()` is 300 s read plus 300 s response, so a dead TCP link can take up to about 10 min to notice ([xmlstream/common.rs L63-L69](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/xmlstream/common.rs#L63)). **Pass a tighter `Timeouts`**, for example 60 s plus 20 s, through `Client::new_starttls(jid, pw, dns, timeouts)` or `new_with_connector` ([docs.rs Timeouts](https://docs.rs/tokio-xmpp/6.0.0/tokio_xmpp/xmlstream/struct.Timeouts.html)).
- There is no public "reconnect now" call, for example for when the OS reports a network change. The only lever is dropping the `Client`, and that also drops the SM state. I could not confirm any other way.
- 6.0.0 fixed "continuous reconnect loops esp. with stream management" caused by invalid stanzas (#172, !675, ChangeLog).

## 2. XEP-0313 MAM with XEP-0059 RSM paging

**Status: parsers only.**

- Structs: `mam::Query`, `mam::Result_`, `mam::Fin`, `mam::MetadataQuery` (XEP-0313 metadata), and `rsm::SetQuery`/`SetResult` ([parsers/src/mam.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/parsers/src/mam.rs), [parsers/src/rsm.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/parsers/src/rsm.rs), [docs.rs mam](https://docs.rs/xmpp-parsers/0.23.0/xmpp_parsers/mam/index.html), [docs.rs rsm](https://docs.rs/xmpp-parsers/0.23.0/xmpp_parsers/rsm/index.html)). `stanza_id` (XEP-0359) and `forwarding` (XEP-0297) are there too.
- The `xmpp` 0.7.0 crate has no MAM code (I grepped `xmpp/src`). An open MR, **!702 "Adding MAM suport to the XMPP crate"** (last updated 2026-10-25), would add a raw API and a "bookkeeping" API to `xmpp`: https://gitlab.com/xmpp-rs/xmpp-rs/-/merge_requests/702. It is not released.
- What we would write: send the IQ `set` with a `queryid` and data form filters (`with`, `start`, `end`, `before-id`/`after-id`), collect the `<result queryid=…>` messages until the IQ result with `<fin>` arrives, page with RSM `<before/>`/`<after/>`, and dedupe by `stanza-id`. `send_iq` covers the IQ part.
- Known RSM interop issue: **#125 "RSM implementation not interoperable with tigase.im"** (https://gitlab.com/xmpp-rs/xmpp-rs/-/work_items/125). That one is Tigase, not ejabberd. 0.23.0 also made parsing lenient by default: "unknown child elements and attributes will not be rejected" unless the `pedantic` feature is on (parsers ChangeLog), which lowers this risk.

**Implemented (2026-12-08).** `mam_query` (filters `with`, `start`, `end`; RSM `after`/`before`/`max`, newest page with an empty `before`) and `catch_up(after_id, limit)` in `skylar-xmpp-core`, on the parsers' `mam`/`rsm` types. Results are collected by `queryid` and only accepted from our own archive, and come back in the page rather than as live events. Every message event now carries `stanza_id` (only when `by` is our own bare JID), `origin_id` and the XEP-0203 delay as `timestamp_ms`. Checked live: paging five messages two at a time, the newest page, and catch-up after a stored stanza id. Archived messages in namespaces nobody registered produce no event, so a page can hold fewer messages than `max`.

## 3. XEP-0280 Message Carbons

**Status: parsers only.** `carbons::Enable`, `Disable`, `Private`, `Received`, `Sent` ([parsers/src/carbons.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/parsers/src/carbons.rs), [docs.rs](https://docs.rs/xmpp-parsers/0.23.0/xmpp_parsers/carbons/index.html)). No enabling or unwrapping logic exists in `xmpp`. We would write about 150-250 lines: enable after every fresh (`resumed: false`) session, and unwrap `<sent>`/`<received>` **only when `from` is our own bare JID** (a security requirement in XEP-0280 §11).

**Implemented (2026-12-08).** Carbons are enabled after every fresh session (not after resumption). `<sent>`/`<received>` copies are unwrapped only when the wrapper comes from our own bare JID; anything else is dropped as forged. Events from copies carry `carbon: true`, and sent copies `outgoing: true` with `to` set, including custom payloads. Checked live with two resources of one account.

## 4. XEP-0184 receipts and XEP-0333 chat markers

**Status: parsers only for both.**
- XEP-0184: `receipts::Request`, `receipts::Received` ([parsers/src/receipts.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/parsers/src/receipts.rs)).
- XEP-0333: `displayed_markers::Markable` and `displayed_markers::Displayed` (namespace `urn:xmpp:chat-markers:0`), added in 0.23.0 ("Displayed markers (XEP-0333) (!669)", parsers ChangeLog; [parsers/src/displayed_markers.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/parsers/src/displayed_markers.rs)). **There is no struct for `<received/>` or `<acknowledged/>`.** That matches the current XEP-0333 revision, which keeps only `displayed`. If we want the old `received` marker we would build it as a raw `Element`, which is trivial.
- Also present: `message_displayed` (XEP-0490 Message Displayed Synchronization, through PEP) and `chatstates` (XEP-0085).
- The `xmpp` crate neither sends nor handles any of these (I grepped `xmpp/src` for receipt and marker).

## 5. XEP-0045 MUC

**Status: split.**
- **xmpp (high level)**: `Agent::join_room(JoinRoomSettings { room, nick, password, status, force_resync })`, `leave_room`, `send_room_message`, `send_room_private_message`, and events `RoomJoined`, `RoomLeft`, `RoomMessage`, `RoomSubject`, `RoomPrivateMessage`, plus `*Correction` events (XEP-0308) ([xmpp/src/muc/room.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/xmpp/src/muc/room.rs), [docs.rs Agent](https://docs.rs/xmpp/0.7.0/xmpp/struct.Agent.html)).
- **History on join: parsers only.** `muc::muc::History { maxstanzas, maxchars, seconds, since }` exists ([parsers/src/muc/muc.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/parsers/src/muc/muc.rs)), but `JoinRoomSettings` does not expose it. Open issues #76 "MUC history settings" and #77, plus open MR !186 `Muc::without_history()` (since 2023): https://gitlab.com/xmpp-rs/xmpp-rs/-/work_items/76, https://gitlab.com/xmpp-rs/xmpp-rs/-/merge_requests/186. For a modern client we would join with `maxstanzas=0` and fill in from the room's MAM archive, which is our own MAM code (section 2).
- **Affiliations**: `muc#user` items with `Affiliation` and `Role` parse from presence ([parsers/src/muc/user.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/parsers/src/muc/user.rs)). Also present: XEP-0463 affiliation versioning (`muc/mav.rs`) and XEP-0421 `occupant_id`. **Missing**: no `muc#admin` or `muc#owner` structs or namespace constants, so we cannot list or change member/admin/owner lists or configure rooms. Open MR **!698 "feat: muc#admin IQ query and ns::MUC_ADMIN"**: https://gitlab.com/xmpp-rs/xmpp-rs/-/merge_requests/698. Workaround: build raw `minidom::Element` payloads and send them with `send_iq`.
- I could not confirm that `Agent` clears or re-joins its `rooms_joined` map after a non-resumed reconnect. `wait_for_events` only re-sends presence, roster and disco on `Online { resumed: false }` ([xmpp/src/event_loop.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/xmpp/src/event_loop.rs)). Treat MUC rejoin as our job.

## 6. Custom stanzas (`keys.skylar`, `calls.skylar`, `<skylar-enc xmlns="urn:skylar:e2ee">`)

**Status: tokio-xmpp, yes. This works well.**
- `Client::send_iq(to: Option<Jid>, IqRequest::Get(Element) | IqRequest::Set(Element)) -> IqResponseToken`. The token is a `Future` that resolves to `IqResponse::Result(Option<Element>)` or `IqResponse::Error(StanzaError)`. Responses are matched on `(from, id)` ([client/iq.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/client/iq.rs), [client/mod.rs L117](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/client/mod.rs#L117), [docs.rs Client::send_iq](https://docs.rs/tokio-xmpp/6.0.0/tokio_xmpp/struct.Client.html#method.send_iq)). My test program called it against `keys.skylar` and compiled.
- **No built-in timeout**: "there are no internal timeouts for Iq responses: If a reply never arrives, the IqResponseToken future will never complete" ([client/iq.rs ~L152](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/client/iq.rs#L152)). Wrap every call in `tokio::time::timeout`. Pending IQs are not failed on a non-resumed reconnect either; the timeout handles that.
- Incoming IQ requests from the components (`get`/`set` sent to us) arrive as `Event::Stanza(Stanza::Iq(..))`, and we reply with `send_stanza`.
- Custom message payloads: `xmpp_parsers::message::Message` has `payloads: Vec<Element>`, plus `add_payload` and `extract_payload::<T>()` ([parsers/src/message.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/parsers/src/message.rs)). `<skylar-enc xmlns="urn:skylar:e2ee">` is just an `Element`, or we can define it as a typed struct with `#[derive(FromXml, AsXml)]` from the `xso` crate. 0.23.0 no longer rejects unknown children by default (`pedantic` is opt-in), so foreign payloads will not break parsing.
- **In the high-level `xmpp` crate this is weaker.** `Agent` has no `send_iq`, and its `client` field is `pub(crate)`. The `escape-hatch` feature adds `Agent::send_stanza` and raw `Event::Iq/Message/Presence` ([xmpp/src/agent.rs L66](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/xmpp/src/agent.rs#L66)), but we would have to match IQ ids ourselves.

**Implemented (2026-12-07): call signals.** `skylar-xmpp-core` sends and receives `<call xmlns="urn:skylar:call:0">{json}</call>` in a body-less `type="chat"` message (`send_call_signal`, event `CallSignal`). Other XMPP clients show nothing. ejabberd stores it for offline users like any message, so the app treats invites older than 60 s as missed calls instead of ringing. The JSON (`call_inv`, `call_acc`, `call_rej`, `call_busy`, `call_cancel`, `call_end`) follows Android's call signals, but goes in plain text for now and carries no seeds; it moves inside `<skylar-enc>` with the encryption envelope.

**Implemented (2026-12-08): IQ handling and generic payloads.** `skylar-xmpp-core` runs on `StanzaStream::new` (option B in section 9) with its own IQ tracker: every request has a timeout (15 s by default, `iq_timeout_secs`), replies are matched on id and sender, and pending requests fail with `Closed` when the session ends. Incoming requests go through a router: ping and disco#info are answered, anything else gets `service-unavailable`. `send_payload` sends any one element in a non-core namespace inside a body-less message, with an XEP-0359 origin-id and optional XEP-0334 hints; `register_payload_namespace` turns matching incoming payloads into `Payload` events. Receivers drop duplicate messages by origin-id or stanza id.

## 7. XEP-0357 Push

Not needed on desktop, because the connection stays open. `xmpp-parsers` has `push.rs` (parsers only) if mobile ever shares this core ([parsers/src/push.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/parsers/src/push.rs)). Related: `csi.rs` (XEP-0352 Client State Indication, parsers only) could be useful when the window is minimised.

**Implemented (2026-12-08): CSI.** `set_client_active(bool)` sends `<active/>`/`<inactive/>` when the server offers `urn:xmpp:csi:0`, keeps the state for later sessions and re-sends `inactive` after a fresh session (and the current state after resumption). tokio-xmpp could not send nonzas through the stanza stream, so a small upstream change adds `StanzaStream::send_client_state`: CSI nonzas go through the send queue but are not counted for XEP-0198 (`SKYLAR_UPSTREAM.md`).

## 8. TLS backends and cross-platform builds

tokio-xmpp 6.0.0 features ([Cargo.toml](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/Cargo.toml); "TLS-related feature flags have been completely reworked… (!581)" in the ChangeLog):
- `default = ["direct-tls", "starttls", "aws_lc_rs", "rustls-native-certs"]`
- rustls backends: `aws_lc_rs` (default) or `ring`. `rustls-native-certs` reads the OS trust store: Keychain on macOS, the cert store on Windows, system bundles on Linux. `webpki-roots` instead bundles Mozilla's roots. MR !674 adding `rustls-platform-verifier` is open, not merged: https://gitlab.com/xmpp-rs/xmpp-rs/-/merge_requests/674.
- `native-tls`: SChannel on Windows and Security.framework on macOS, but **OpenSSL (`openssl-sys`) on Linux**. That means a system OpenSSL dev package, or vendoring it, plus pain when cross-compiling. Not recommended.
- `ktls` is Linux-only and optional. 6.0.0 fixed a Windows build break related to it: "Gate `AsRawFd` behind `ktls` feature to make Windows build work again" (ChangeLog). So Windows did break once in this release cycle, which argues for a Windows CI build from day one.
- DNS is `hickory-resolver` 0.26, pure Rust. `direct-tls` (XEP-0368) and `starttls` are both supported. ejabberd supports both.

C dependencies:
- **ring 0.17**: needs a C compiler. On Windows x86_64 that means MSVC Build Tools, with NASM objects prebuilt. **aarch64-pc-windows-msvc additionally needs clang** (the "VS 2022 C++ ARM64 build tools" and "clang" components) (https://github.com/briansmith/ring/blob/main/BUILDING.md).
- **aws-lc-rs/aws-lc-sys** (resolved to 0.47.0 in my build): needs a C compiler. **CMake is never required** for non-FIPS builds on Linux. Windows x86_64 needs NASM unless prebuilt NASM objects are used, and aarch64 Windows needs clang-cl (https://github.com/aws/aws-lc-rs/blob/main/book/src/requirements/windows.md, https://github.com/aws/aws-lc-rs/blob/main/book/src/requirements/linux.md).
- My test: both `ring` and `aws_lc_rs` built on macOS arm64, and `ring` also built for x86_64-apple-darwin. This machine has CMake installed, so the macOS build does not prove that CMake is not needed. **Windows and Linux builds were not tested** and should be added to the CI matrix in `.github/workflows/desktop-build.yml` on native runners. Native runners avoid cross-compiling C entirely.
- Recommendation: `tokio-xmpp = { version = "6", default-features = false, features = ["starttls", "direct-tls", "ring", "rustls-native-certs"] }`. ring has the smallest C footprint. Building natively on each GitHub runner (windows-latest, windows-11-arm, ubuntu x64 and arm64, macos) avoids cross toolchains.

**Implemented (2026-12-08): own connector, pins and direct TLS.** `skylar-xmpp-core` connects through its own connector (plaintext, STARTTLS or direct TLS with ALPN `xmpp-client`) with the `ring` provider and the OS trust store. With `tls_pins` set, a custom rustls verifier accepts the server only when the leaf certificate's SPKI SHA-256 matches a pin (trust store, name and dates are skipped then; handshake signatures are still checked). Checked live: direct TLS on 5223 with the right pin works, a wrong pin fails. The dev ejabberd offers no STARTTLS on 5222.

## 9. Reconnect handling

**Status: tokio-xmpp, automatic.** `Client::new*` always goes through `StanzaStream::new_c2s` ([client/mod.rs L268](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/client/mod.rs#L268)), and its reconnector loops forever:
- Exponential backoff starting at 1 s, doubling, capped at 30 s (`MAX_DELAY`), **with no jitter** ([stanzastream/mod.rs L133-L177](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/stanzastream/mod.rs#L133)). Note that the delay only grows on failed connect or auth attempts. After a successful connection the next drop reconnects right away.
- **Auth failures are retried forever** (`// TODO: auth errors should probably be fatal??`, same file). Open issues **#163** "Expose authentication failure as event" and **#164** "Authentication failure blocks agent disconnect()" (https://gitlab.com/xmpp-rs/xmpp-rs/-/work_items/163, https://gitlab.com/xmpp-rs/xmpp-rs/-/work_items/164), with a fix in open MR **!670** (https://gitlab.com/xmpp-rs/xmpp-rs/-/merge_requests/670). For us this means a wrong or revoked password shows up as "connecting…" forever unless we detect it ourselves.

Adding jitter, without forking:
- **Option A (simplest)**: implement our own `ServerConnector`, a public trait ([connect/mod.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/connect/mod.rs), [docs.rs](https://docs.rs/tokio-xmpp/6.0.0/tokio_xmpp/connect/trait.ServerConnector.html)). It wraps `StartTlsServerConnector` and sleeps a random 0-N s in `connect()` before delegating. The reconnector calls `connect()` on every attempt, so we get jitter on top of the built-in backoff. The connector can also count attempts and expose "too many failures" to the UI, a partial workaround for #163.
- **Option B**: use `StanzaStream::new(connector_closure, queue_depth)`, which is public ([stanzastream/mod.rs L216](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/stanzastream/mod.rs#L216)), with our own retry loop (full control: jitter, stop on auth error). The cost is that `IqResponseTracker` sits in the private `client::iq` module and is not re-exported ([lib.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/tokio-xmpp/src/lib.rs)), so we would re-implement IQ tracking (about 150 lines) and the `client_auth` sequence (about 30 lines using the public `client_login`).

**Implemented (2026-12-07): per-device token login.** Users will sign in with phone number and a one-time code at Skylar's server, which returns for each device an ejabberd OAuth token ("device pass") and the XMPP resource to bind (the device id). The vendored tokio-xmpp gained SASL X-OAUTH2 (`Client::new_starttls_with_token`, `new_plaintext_with_token`; see `rust/xmpp-rs/SKYLAR_UPSTREAM.md`). `skylar-xmpp-core`'s `XmppConfig` has two new optional fields: `token` (when set, X-OAUTH2 is the only mechanism tried and `password` is ignored) and `resource` (when set, the session signs in as the full JID `jid/resource`, so that exact resource is bound; checked live against the dev ejabberd). Password login without a resource is unchanged. Reconnects reuse the same token. A wrong, expired or revoked token behaves like a wrong password: tokio-xmpp retries it forever, so the first sign-in ends with `ConnectFailed` at the deadline ("…account and token"), but a token revoked while online shows up only as endless reconnecting until auth failures are reported (#163, MR !670).

**Implemented (2026-12-08): own reconnect loop.** The core now runs its own reconnect loop instead of tokio-xmpp's: equal-jitter exponential backoff from 1 s to 60 s, reset after 30 s online. An authentication failure (wrong password, expired or revoked token) is fatal at any time: the session emits `AuthFailed` with the reason and stops, instead of retrying forever (#163). One small upstream change goes with it: the stanza stream ends instead of panicking when the connector gives up (`SKYLAR_UPSTREAM.md`). `reconnect_now()` skips the backoff wait, or cuts a link that may be dead and reconnects (the stream is resumed when the server still holds it). `Unstable`/`Stable` events report late acks or replies (10 s) or 3 drops within 2 minutes. After a fresh, not resumed, session the outbox re-sends unacked messages with their original ids; the outbox can be read and restored across restarts. A message written just before a reset can be sent twice, which receivers absorb by id.

**Implemented (2026-12-08): fault tests and what they changed.** A throwaway ejabberd and a TCP fault proxy (`rust/xmpp-rs/skylar-xmpp-core/tests/fault/`) check that no message is lost when the link is cut, blackholed, the server restarts, the network changes or both sides reconnect at once. They exposed four problems, now fixed:

- **Resumption after a server restart looped forever.** ejabberd answers `<resume/>` for a session it no longer has with `<failed/>` without `h`, which XEP-0198 allows. xmpp-parsers required `h`, so tokio-xmpp treated the answer as an invalid nonza, dropped the connection and tried the same resumption again on every reconnect. Fixed upstream-style in `parsers/src/sm.rs`; a restart now gives a fresh session within seconds, the outbox re-sends, and the app catches up from MAM.
- **Dead links are noticed sooner.** While acks or IQ replies lag (the `Unstable` condition, 10 s), the core pings the server once per lag period and cuts the link if the ping gets no answer within 5 s. A blackholed route now starts reconnecting after about 15 s instead of the stream's read timeout (60 s plus 15 s).
- **`reconnect_now()` while reconnecting now restarts the attempt.** Before, it only skipped the backoff wait, so an attempt or a stream still being negotiated on the route that just vanished hung until its timeouts (80 s in the test, now 6 s).
- **`<conflict/>` stops the session.** tokio-xmpp answered a received stream error as an unknown element and reconnected, so two sessions with the same fixed resource (one device id running twice) replaced each other forever. The stanza stream now passes the error on (`StreamEvent::Error`, recorded in `SKYLAR_UPSTREAM.md`); on `<conflict/>` the core emits `Replaced` and stops, like `AuthFailed`. Other stream errors (e.g. `system-shutdown`) reconnect as before. Before each reconnect round the core first reads what the stream queued, so it never reconnects into a takeover by mistake.

Results and how to run them: `tests/fault/README.md`.

## 10. WebSocket transport (RFC 7395)

**Status: missing.** `xmpp-parsers` has `websocket::Open`/`Close` ([parsers/src/websocket.rs](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/parsers/src/websocket.rs)), but tokio-xmpp has no WebSocket connector. Issue #37 has been open since 2020: https://gitlab.com/xmpp-rs/xmpp-rs/-/work_items/37. A WS `ServerConnector` could be written for native targets. For a **Flutter web** build, though, the Rust core would have to compile to `wasm32-unknown-unknown`, and tokio-xmpp depends on tokio networking and hickory DNS. I did **not test** a wasm build. My working assumption is that it will not compile without significant upstream work, so a web build should plan on a different XMPP stack, for example a JS library through interop.

## 11. Project health

- **License**: MPL-2.0 for all three crates ([LICENSE](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/LICENSE); crates.io metadata). It is **not AGPL**. MPL-2.0 is file-level copyleft: if we modify xmpp-rs files and ship them, those files' source must be made available. Linking it unmodified into a proprietary app is fine. (Very old `xmpp` 0.2.0 was LGPL-3.0+; that does not matter now.)
- **Release cadence (tokio-xmpp)**: 3.5.0 in 2023-10, 4.0.0 in 2024-07, 5.0.0 in 2025-11, 6.0.0 in 2026-06 (crates.io). That is roughly one **breaking** major per 8-15 months, with large API churn: 5.0.0 rewrote constructors and TLS features, and 6.0.0 changed event and JID types. Expect migration work on each upgrade.
- **Activity**: 72 commits on `main` since 2025-12-01. Top authors: Link Mauve (33), Jonas Schäfer (16), famfo (10), pep (8). **Only 3 commits since the June 2026 release, all in `jid`.** That is a small volunteer team and a quiet half year.
- **Open items**: 68 open issues and 44 open MRs (GitLab API `X-Total`). The ones that affect us: #163/#164 auth failure (above), #102 "Sending a message hangs" (high-level `xmpp`, https://gitlab.com/xmpp-rs/xmpp-rs/-/work_items/102), #125 RSM interop, #62 IPv6 connections fail (2024, possibly fixed by the happy-eyeballs change in 4.0.0; not confirmed), and unmerged MRs !702 (MAM), !698 (muc#admin), !670 (auth error), !186 (MUC history).
- `xmpp` 0.7.0 calls `.unwrap()` on the send result in `send_raw_message` ([xmpp/src/message/send.rs L70](https://gitlab.com/xmpp-rs/xmpp-rs/-/blob/main/xmpp/src/message/send.rs#L70)), so a send failure there panics. That is one more reason not to build on `Agent`.

## 12. Contacts, profiles, message features, discovery (implemented 2026-12-08)

All in `skylar-xmpp-core` as router features, on `send_iq`-style requests with timeouts:

- **Roster (RFC 6121)**: fetched after every fresh session, with `ver` when the server offers roster versioning; pushes are accepted only from our own account (bare JID or none) and must hold one item. Add, update, remove, subscribe, unsubscribe, approve and deny. Parsers' `roster` types.
- **Presence**: events per resource with `show`, status and priority; our own presence carries XEP-0115 caps (SHA-1 over the same features our disco#info lists, node `urn:skylar:client`) and the XEP-0153 photo hash.
- **Last activity (XEP-0012)**: built by hand; xmpp-parsers has no type for it.
- **Profiles**: vCard-temp (XEP-0054) with XEP-0153 hashes rather than XEP-0084 PEP avatars. ejabberd's vCard support puts the hash into our presence, so contacts see avatar changes without PEP notifications or node access models, and one request reads or writes name and photo. The vCard is read, modified and written back so fields we do not edit survive. Photos are limited to 48 KiB.
- **Blocking (XEP-0191)**: parsers' `blocking` types; pushes from our account become `Blocked`/`Unblocked`.
- **Corrections (0308), retractions (0424), replies (0461), reactions (0444)**: corrections and reactions use the parsers' types; retraction, reply and fallback (0428) have none in xmpp-parsers 0.23 and are built as raw elements. Received reply fallbacks are stripped from the body. These are plain XMPP for the dev path; encrypted chats carry the same content inside the envelope.
- **Disco (0030)**: `disco_info`/`disco_items` queries on parsers' `disco` types, with XEP-0128 extension fields flattened to `FORM_TYPE#var=value`.
- **HTTP upload (0363)**: the service is found through disco and cached per session; `request_upload_slot` checks the advertised size limit and parses the slot (parsers' `http_upload`). The PUT is done by the app, not the core: the file is encrypted in the app first, Dart's HTTP stack streams large files with progress and cancellation, and the core stays free of an HTTP client. On the dev ejabberd the service is `upload.localhost` with a 100 MiB limit.

All of the above are covered by unit tests with stanza fixtures and by ignored live tests against the dev ejabberd (`cargo test -p skylar-xmpp-core -- --ignored`).

## 13. Group chats and bookmarks (implemented 2026-12-09)

In `skylar-xmpp-core` (`src/muc.rs`, `src/bookmarks.rs`), without upstream changes:

- **XEP-0045** join, leave and nick change are our own (not the `xmpp` crate's `Agent`): join presence with `<history maxstanzas="0"/>`, completion on our self-presence (status 110) or a presence error. Known rooms are **rejoined after a fresh session only**; after a resumed one we are still in them (behaviour change from the plan's "rejoin after a reconnect").
- `muc#user` items are parsed by hand: xmpp-parsers' `Item.jid` requires a full JID, but ejabberd sends bare real JIDs in some items.
- **`muc#admin` and `muc#owner`** (missing in xmpp-parsers 0.23, open MR !698) are built in the core: affiliation and role lists and changes, instant room, configuration form (we submit only the fields the server's form offers), destroy.
- Group messages: `type="groupchat"` is chosen by the worker for every message addressed to a joined room, so all send calls (text, payload, correction, reaction, chat state) work for rooms. Receipts and markers are not sent in rooms. The room's stanza id (`by` = room) and the sender's nick and real JID are on the event; our own reflected messages are marked outgoing by origin id.
- **MAM on the room** (`room_mam_query`, `room_catch_up`) reuses the 3d code with the room as the archive.
- **XEP-0249** direct invitations and mediated (XEP-0045) invitations and declines; subject changes; config change status codes.
- **XEP-0402 bookmarks** on PEP (`urn:xmpp:bookmarks:1`, publish options `pubsub#access_model=whitelist`, `max_items=max`), pushes via `+notify`, accepted only from our own account.
- Live tests: `live_group_chat` and `live_bookmarks` (destroy the rooms they create). Not yet run against the dev ejabberd.

---

## Verdict

**Yes, the desktop app can build on xmpp-rs, but on `tokio-xmpp` + `xmpp-parsers`, not on the high-level `xmpp::Agent`.**

The hard, risky part is already done in tokio-xmpp 6.0.0: the connection, STARTTLS/direct TLS, SASL SCRAM, XEP-0198 acks and resumption with retransmission, automatic reconnect, and IQ request/response matching. xmpp-parsers covers nearly every stanza we need. The `xmpp` crate is too thin for a product: no MAM, carbons, receipts, markers, affiliations or `send_iq`, plus a panic path. We would end up bypassing it anyway.

What we would write ourselves (a Rust "skylar-core" crate exposed through flutter_rust_bridge):

| Piece | Rough size (Rust LOC) |
|---|---|
| Session manager: connect/disconnect, tighter `Timeouts`, jitter connector, auth-failure detection, fresh-session vs resumed handling (re-presence, re-carbons, MUC rejoin, MAM catch-up), outbound retry for stanzas not acked by SM, FRB event stream | 800-1,200 |
| MAM + RSM paging, stanza-id dedupe, per-chat and per-room catch-up | 400-600 |
| Carbons (enable, safe unwrap) | 150-250 |
| Receipts (0184) + displayed markers (0333) | 200-300 |
| MUC: join with `maxstanzas=0`, occupants and roles, `muc#admin` affiliation lists (raw elements), room config, invites | 800-1,200 |
| Roster, presence, disco, ping, caps basics | 300-500 |
| Custom `keys.skylar`/`calls.skylar` IQs and `urn:skylar:e2ee` payload types (typed `xso` structs + timeouts) | 150-300 |
| **Total** | **about 3,000-4,500 LOC**, plus tests and the Dart binding layer. Roughly **5-8 engineer-weeks** for someone comfortable with async Rust and XMPP |

Main risks: no jitter or auth-failure stop upstream (we work around them with our own connector), breaking API changes about once a year, a small and currently quiet maintainer team, and Windows/Linux builds not yet verified (add them to CI before committing). Pinning exact versions and vendoring the crates if needed is reasonable. MPL-2.0 allows that, as long as we publish any files we modify.

### Fallback options

1. **tokio-xmpp only, our own `StanzaStream` driver (Option B in section 9)**. Same as the main plan, but with full control over reconnect and auth, at the cost of re-implementing IQ tracking (about 200 extra lines). This is the fallback if the `Client` reconnect behaviour gets in the way.
2. **Pure Dart library.** It avoids FFI and native builds, and could reach Flutter web through WebSockets.
   - `xmpp_stone`: last release 0.3.3 on **2021-01-11**, with SDK constraint `>=2.7.0 <3.0.0`, so it **does not resolve on Dart 3** (https://pub.dev/packages/xmpp_stone). Not viable without forking.
   - `moxxmpp` (MIT, pure Dart, Codeberg, last activity 2024-12): has XEP-0198, 0280, 0184, 0333, 0045, 0359 and more, but **no XEP-0313 MAM** in `lib/src/xeps` (https://codeberg.org/moxxy/moxxmpp). It is not on pub.dev and is maintained by one person.
   - `whixp` (MIT, 3.3.1 published 2026-02-24, last push 2026-08): its README claims SM, MAM, chat markers and desktop support (https://pub.dev/packages/whixp, https://github.com/vsevex/whixp). **I did not verify these claims in code.** It is small (29 stars) and also ships an optional Rust native transport. Worth a one-day spike if we want a Dart-only route.
   - `xmpp_plugin` wraps native Android/iOS SDKs and **has no desktop platforms** (https://pub.dev/packages/xmpp_plugin). Not viable.
   - Trade-off: a Dart library is simpler to integrate and can work on web, but every candidate is either dead, missing MAM, or unproven. We would likely write as much protocol code as with xmpp-rs, on a less robust SM/reconnect core.
3. **Write our own XMPP core in Dart** on `dart:io` sockets with an XML stream parser. Full control and no native build, but SM resumption, reconnect, SASL SCRAM and TLS edge cases are the hardest part, and xmpp-rs already solves them. Estimate: 2-3x the xmpp-rs plan.
4. **Another native library through FFI**, for example libstrophe (C, MIT/GPLv3 dual). Not investigated in this spike. A C toolchain plus OpenSSL on all platforms makes cross-builds harder than xmpp-rs with ring.

**Recommendation:** go with tokio-xmpp 6.0.0 + xmpp-parsers 0.23.0 using the `ring` backend, a custom jitter/auth-aware `ServerConnector`, and our own feature layer as sized above. Before committing, add Windows (x64 and arm64), Linux (x64 and arm64) and macOS builds of a stub crate to CI, and run a resumption test against our ejabberd: kill the TCP connection, then check that `Online { resumed: true }` arrives and that unacked stanzas reach `Acked`.
