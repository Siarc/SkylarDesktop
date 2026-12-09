# Skylar Desktop plan (updated 2026-12-09)

## Where we are
- Modern UI shell in light and dark (sidebar, chat list, conversation, call stage, link screen, settings).
- Phone sign-in: chats between phone-signed-in accounts are end-to-end encrypted over XMPP (xmpp-rs / tokio-xmpp 6.0) in the Skylar envelope, with server acks, delivery receipts, read markers, typing indicators and call signals all inside it.
- Developer sign-in to the local comm-sdk ejabberd (debug builds, `config/dev.json`): the same chats in plain text, labelled "Not encrypted" in the chat header.
- LiveKit test calls (`livekit_client` 2.14.0) with dev-signed tokens, not encrypted yet.
- Tests: `flutter test`, the integration tests against the dev servers (`integration_test/`), and the Rust tests (`cargo test -- --ignored` for the live ones).

## Decisions so far
- **Encryption core:** a new Rust core, ported from skylar-crypto's C++ v2 engine (reference copy in `../skylar reference/skylar-crypto`). It becomes the single core for desktop, Android, iOS and later web. It uses the open-source crates libsignal depends on (libcrux ML-KEM, dalek, RustCrypto), never libsignal's own code.
- **Protocol:** port v2 now (PQXDH, Double Ratchet, groups, attachments), and add the Triple Ratchet later as protocol v3.
- **Calls:** LiveKit's own frame encryption with per-sender keys, configured exactly like Android:
  - HKDF, 256-bit keys, salt `"SkylarCallFrameKey/v1"`;
  - VP8 video, Opus audio without RED;
  - raw keys per identity `"<bare JID>#<hex>"`.
- **Key rotation (decided 2026-12-07):** fresh random keys made by our Rust core, not LiveKit's ratchet. LiveKit only holds the key slots and switches indices; generating and distributing keys is our job.
  - Each sender rotates on its own timer, at a random interval of **30–60 s** (changed from the blueprint's 10–30 s to halve the message load). The range is one constant in the Rust core, tunable after load tests.
  - Every join and leave rotates immediately and restarts the timer.
  - A rotation sends the new key to everyone over the encrypted chat at the next index. The sender switches with `setKeyIndex` only once everyone has it. Old keys are deleted; indices wrap in LiveKit's 16-slot ring.
  - LiveKit's own ratchet is off (`ratchetWindowSize: 0`). Android must adopt the same scheme and range; today it ratchets in place every 5 min.
- **AES-256 on Flutter:** `livekit_client` and `webrtc_interface` stay unmodified; we use the public `BaseKeyProvider` constructor and a `KeyProviderOptions` subclass that adds `keySize`. Only `flutter_webrtc`'s native code needs a patch (a fork through `dependency_overrides`, sent upstream), because it never passes a key size to WebRTC. The macOS WebRTC framework already supports 256-bit.
- **XMPP:** keep xmpp-rs. Updates follow the CLAUDE.md rule (always carried through to the Dart side).
- **XMPP core and repositories (decided 2026-12-07):** one Rust XMPP core for desktop, Android and iOS, in a different repository from the encryption core.
  - The whole xmpp-rs repository is copied into `rust/xmpp-rs` without upstream history, at upstream commit `1710a6f` (tokio-xmpp 6.0.0). `rust/xmpp-rs/SKYLAR_UPSTREAM.md` records the base commit and every Skylar change, so upstream updates can be merged later.
  - Skylar's XMPP logic lives in `rust/xmpp-rs/skylar-xmpp-core`, with no Flutter code. Each app has a thin binding (flutter_rust_bridge here, UniFFI for mobile).
  - Each app links both cores into one native library (here `skylar_bridge`; on mobile a small glue crate), to avoid duplicate Rust runtimes and iOS link errors.

- **Where the core lives (decided 2026-12-07):** inside this repo at `rust/skylar_core`, kept standalone so it can move to its own repository unchanged (see its README).
- **Rotation payload (decided 2026-12-07):** each rotation sends a fresh 32-byte seed; the Rust core derives the LiveKit key from it with HKDF, as Android does today.

- **Android rotation (decided 2026-12-07):** the Android team adopts the same scheme themselves: fresh seeds every 30–60 s and on join/leave, with LiveKit's ratchet off (`ratchetWindowSize: 0`).

## Open decisions
None right now.

## Phases

### 0. Housekeeping
- ~~Update the blueprint's crypto and call sections and the LiveKit spike~~ (done 2026-12-07).
- Windows and Linux CI builds, exercised by merging to `main`.

### 1. Rust encryption core
1. Port in order: primitives → identity, bundles, trust → PQXDH and Double Ratchet session → envelope (padding, sealed sender) → groups (sender keys) → attachments → local at rest, history archives, recovery codes → call key schedule (seed to LiveKit key).
2. Prove it with the C++ test vectors and Wycheproof, live Rust↔C++ conversations through the C API (for phones still on the C++ build), fuzzing and `zeroize`.
3. Bindings: `flutter_rust_bridge` (desktop), `uniffi` (Android, iOS), `wasm-bindgen` later.

### 2. Calls matching Android
1. ~~Check whether LiveKit's prebuilt libwebrtc for Windows/Linux accepts a key size.~~ Checked 2026-12-07: **it does not** (m150.7871.09 has no key-size field in `KeyProviderOptions`). macOS does.
2. Patch `flutter_webrtc` 1.7.0 to pass `keySize` (macOS: a few lines), and move to `livekit_client` 2.15.0.
3. Windows and Linux: either patch the libwebrtc wrapper and rebuild its binaries (large: a full WebRTC build per OS and architecture), or ask LiveKit to add the key size upstream and wait. Decide which; raising it with LiveKit costs nothing, so do that either way.
4. Configure the key provider as above; derive keys with the Rust core from the seeds in the encrypted `call_inv` / `call_acc` messages; rotate every 30–60 s and on join/leave, as decided.
5. Ringing and an incoming-call window, call history, group calls (up to 32).
6. Prove it with skylar-crypto's known-answer vector and a real desktop↔Android call.

### 3. XMPP layer (`skylar-xmpp-core`)
All of this goes into `rust/xmpp-rs/skylar-xmpp-core`, so Android and iOS get it too. Changes to upstream xmpp-rs crates are recorded in `rust/xmpp-rs/SKYLAR_UPSTREAM.md`.

Done so far: sign-in, automatic reconnect and XEP-0198 resumption with server acks, basic presence, 1:1 text with receipts (0184), read markers (0333) and typing (0085), call signals, ping (0199).

**3a. Foundations (done 2026-12-08)**
1. ~~Answer every incoming request from the server~~ Done: ping, disco#info (identity client/pc and the features the session supports), `service-unavailable` for anything else, through an IQ router that later features (roster, carbons, MAM, MUC, upload) plug into as modules.
2. ~~A general request/reply API with a timeout on every request~~ Done: `send_iq` with a 15 s default timeout (configurable), typed errors (timeout, stanza error, closed, invalid); ping uses it.
3. ~~Detect a wrong or revoked password at any time~~ Done: an `AuthFailed` event with the reason, on the first sign-in or any later reconnect, and the retry loop stops (upstream #163 solved in the core with our own reconnect loop, plus one small recorded upstream fix). The app shows `XmppAuthFailed`.
4. ~~Reconnect jitter, "reconnect now", "connection unstable"~~ Done: exponential backoff with jitter (1 s up to 60 s), `reconnect_now()` called on OS network changes (connectivity_plus on macOS, Windows, Linux), `Unstable`/`Stable` events (acks or replies 10 s late, or 3 drops in 2 minutes). Shown in the sidebar and the dev panel.
5. ~~Re-send unacked messages, keep them across restarts~~ Done: stable ids, re-send after a fresh session, receivers drop duplicates by id. The core exposes the outbox and accepts a restored one. Debug builds keep it in a file in the app support directory; release builds keep it in memory only until the envelope and the encrypted database exist (phase 4).
6. ~~Pinned server certificate, and direct TLS~~ Done: optional SPKI SHA-256 pins (`SKYLAR_XMPP_TLS_PINS`) and direct TLS on 5223 (`SKYLAR_XMPP_DIRECT_TLS`). Pins check the leaf certificate only.

Left from 3a: checking the native build on Windows and Linux. (The `<conflict/>` stream error is handled since 3h: the replaced session reports `Replaced` and stops.) The dev server offers no STARTTLS on 5222, so STARTTLS with pins is only tested up to that point.

**3b. Encrypted envelope (done 2026-12-08)**

Design in `docs/E2EE_ENVELOPE.md`: the envelope in the Rust core, the bridge calls and `E2eeService` in the app, now on the wire.

7. ~~Send and receive custom payloads in general~~ Done: `send_payload` sends one namespaced XML element (parsed and checked, core namespaces refused, 60 kB limit) to a bare or full JID with optional XEP-0334 store hints, and now an optional fixed fallback body and XEP-0380 EME element (`PayloadOptions.fallback_body`, `encryption_name`). A message carrying a registered payload never also becomes a plain chat message.
8. ~~Chats, receipts, markers, typing and call signals inside the envelope~~ Done: `E2eeMessenger` (one per phone-signed-in account) registers `urn:skylar:e2ee:0`, encrypts with `encryptForUser` and sends `<skylar-enc>` to the peer's bare JID (design section 2), and decrypts every incoming envelope exactly once (deduplicated by stanza id, the core drops replays), replaying results to late listeners. `XmppChatRepository` routes the content: `text` (with `replyTo` stored), `receipt`, `displayed`, `typing`; `correction` updates the text ("edited"); `reaction` is received and ignored for now. Envelopes that fail show "Couldn't decrypt this message" and are logged (kind and device only). A changed safety number shows a banner in the chat and pauses sending until the user accepts (`trustNewIdentity`). No plaintext fallback: a message that can't be encrypted (no devices, no keys) shows as failed with the reason; plain-text stanzas arriving at an encrypted account are ignored. Call invite/accept/decline/cancel/hang-up go as `call` content (`EncryptedCallSignalChannel`); the plain `urn:skylar:call:0` path is only for the developer sign-in. Copies from our own other devices show as outgoing, which today only happens for notes to self (no carbons yet).
   - ~~The keydir client as `PeerKeySource`; `E2eeService` the only owner of the DeviceKeys blob~~ Done (2026-12-08): `KeyDirectoryPeerKeySource`, `DeviceKeyMaintainer` (publish, rotate, refill one-time keys below 20 with batches of 100), `e2eeServiceProvider` (one service per signed-in account; sign-out clears its store).
   - Tests: `test/xmpp_chat_e2ee_test.dart` (the repository and call channel through the real Rust core and an in-memory server), `integration_test/e2ee_keydir_test.dart` (the real key directory) and `integration_test/e2ee_chat_test.dart` (two fresh phone accounts chatting over ejabberd: text, receipt, read marker and reply, with no plaintext on the wire).

Left from 3b: own other devices only see what they send through carbons (13); history from MAM (14); splitting envelopes larger than the 60 kB payload limit; safety-number display and verification; call seeds inside `call_inv` / `call_acc` (phase 2, now unblocked).

**3c. Contacts and presence (protocol done 2026-12-08)**

9. ~~Roster~~ Done in the core: fetched after every fresh sign-in (with roster versioning when offered; `RosterLoaded`), pushes from our own account only (`RosterItem`), add/update/remove, subscribe/unsubscribe, approve/deny, and `SubscriptionRequest`/`Subscribed`/`Unsubscribed`/`Unsubscribe` events.
10. ~~Presence per device, status text, last seen~~ Done: `Presence` events per resource with `show`, status text (`text`) and priority; `set_presence`; XEP-0012 `last_activity`.
11. ~~Avatars and profiles~~ Done with vCard-temp (0054) and XEP-0153 avatar hashes in presence (`AvatarChanged`); `get_vcard`/`set_vcard` keep the vCard fields we do not edit. Chosen over XEP-0084 because the server's vCard support puts the avatar hash into our presence, so contacts learn about a new avatar without PEP notifications (+notify caps, per-node access models), and one request gets or sets name and photo together. Moving to XEP-0084 later only changes the core's `vcard` module.
12. ~~Blocking (0191)~~ Done: `blocklist`, `block`, `unblock`, and `Blocked`/`Unblocked` pushes from all our devices.

**3c app (done 2026-12-08, phone sign-in only)**: `lib/features/contacts/`.
- `ContactsController` (Riverpod) fed by roster, presence, subscription, avatar and blocklist events; presence per device, "last seen" live when the last device leaves or from XEP-0012 when a chat or contact tile opens.
- Contacts tab (sidebar, with a badge for requests): search, add by phone number (normalized like sign-in, `POST /v2/contacts/lookup` through `AccountController.lookupContacts`, 429 shown with the wait), then roster add + subscribe; "not on Skylar" otherwise. Incoming requests with Accept (approve + subscribe back) / Decline; a request from someone we added is approved at once. Remove, block and unblock from a contact's menu or the chat header.
- Chats take title, photo, presence dot and last seen from contacts; tapping a contact opens its chat. Phone sign-in no longer seeds the dev contacts as chats; the developer password sign-in still does (and has no contacts feature).
- Settings → Profile: own name and photo (file_selector, cropped and re-encoded to JPEG under 48 KiB with `image`) via `setVcard`. Others' profiles via `getVcard` after the roster loads, on `AvatarChanged`, and throttled (3 s) on presence updates, since a profile change re-sends presence. Memory cache only.
- Own presence: available while the window is in front, away (and CSI inactive) when hidden or after 5 minutes without input.
- Settings → Blocked contacts; messages from blocked contacts are dropped by the chat repository and hidden in the conversation.
- English and Arabic strings. Tests: `test/contacts_controller_test.dart`, `test/contacts_screens_test.dart`, lookup in `test/skylar_server_client_test.dart`, blocking in `test/xmpp_chat_repository_test.dart`; `integration_test/contacts_test.dart` (two fresh phone accounts over the dev server).

Left for 3c (app): run `integration_test/contacts_test.dart` against the dev server (written, not yet run); persist profiles and last seen with the local database (phase 4); rename contacts (roster name) in the UI; address-book import; show per-device presence details; the chat list's free-text "New chat" (JID) dialog is still there for the developer sign-in.

**3d. Multi-device and history (protocol done 2026-12-08)**

13. ~~Carbons (0280)~~ Done: enabled after every fresh sign-in; copies are accepted only from our own bare JID (forged ones dropped) and marked `carbon` and `outgoing` (with `to`), custom payloads included.
14. ~~MAM with paging, catch-up, stanza ids~~ Done: `mam_query` (RSM `after`/`before`, newest page with `before: ""`) and `catch_up(after_id, limit)`; archive results come back in the page, not as live events. Every message event carries `stanza_id` (only when stamped by our own server), `origin_id` and the delay `timestamp_ms`.
15. ~~Client state indication (0352)~~ Done: `set_client_active`, kept across reconnects and re-sent after resumption (small upstream change to send CSI nonzas, recorded in `SKYLAR_UPSTREAM.md`).

App side (done 2026-12-08): `XmppController` keeps the newest archive id seen per account (`ArchiveCursorStore`: a file in debug builds, memory in release) and, after every fresh (not resumed) session, catches up from it with `catch_up` (or by time from the previous session's start when no id is known yet) and replays the results to the chat layer like live events; old call signals are never replayed. Repeats are dropped by message id (origin id) and archive id before decrypting, so an envelope already opened never becomes a "couldn't decrypt" placeholder. Sent carbons (and our own envelopes from our other devices, which the envelope already encrypts to) show as our outgoing messages in the chat with the recipient; receipts, read markers and typing from our other devices never count as the contact's; this device's own envelope coming back is ignored. CSI follows the window only (inactive when hidden or minimized, active when shown, even if idle). Left: page older history when scrolling up; sort caught-up messages by time (today they are appended in arrival order); persist history (phase 4).

**3e. Message features (protocol done 2026-12-08, plain XMPP)**

16. ~~Corrections (0308), retraction (0424), replies (0461), reactions (0444)~~ Done as plain XMPP for the dev path: `send_correction`, `send_retraction`, `send_reply` (with a fallback quote that receivers strip), `send_reaction`, and `Correction`, `Retraction`, `Reaction` events (replies are `Message` events with `ref_id`/`ref_jid`). Encrypted chats will carry the same through the envelope's content types (3b-8).

**3e app (done 2026-12-08, both sign-ins)**: `lib/features/chats/presentation/message_actions.dart`, `lib/features/chats/data/xmpp_chat_message_actions.dart`.
- Context menu (right-click, long-press) with quick reactions and Reply, React, Copy, Edit (own text), Delete; a hover bar beside each bubble (react, reply, more).
- Edit: the composer holds the text, Enter saves, Escape cancels; both sides show "edited". Delete for everyone ("This message was deleted" on both sides, also in the chat list) or for me (local; stays hidden when the same message arrives again).
- Reply: quote above the composer and in the bubble; tapping it scrolls to the original when it is loaded and tints it.
- Reactions: chips with counts under the bubble, ours highlighted, tap toggles; picker with quick reactions and a fixed set (no emoji package). One set per sender per message; a newer set replaces the older.
- Phone sign-in: `correction`, the new `retraction` content type and `reaction` inside the envelope, `replyTo` in `text` (docs/E2EE_ENVELOPE.md, section 5). Developer sign-in: XEP-0308/0424/0461/0444 through `XmppChatTransport`. Only the sender may edit or delete; edits and deletions of unknown or other people's messages are ignored.
- English and Arabic strings. Tests: `test/xmpp_chat_message_actions_test.dart` (plain), `test/xmpp_chat_e2ee_actions_test.dart` (encrypted, real core), `test/message_actions_widget_test.dart` (UI, including Arabic RTL); `integration_test/e2ee_chat_test.dart` extended with reply, edit, react and delete steps (not yet run against the dev server).

Left for 3e: persist edits, deletions and reactions with the local database (phase 4; today they live in memory like the messages); an edit, deletion or reaction that fails to encrypt or send is only logged (no retry or failed marker); a correction or retraction that arrives before its message (out-of-order archive pages) is dropped; per-reaction "who reacted" list; Up arrow to edit the last message; plain-text copies of our own actions from other devices need carbons (3d).

**3f. Group chats (XEP-0045) (done 2026-12-09, both sign-ins; verified against the dev ejabberd 2026-12-09)**

17. ~~Join and leave, and rejoin after a reconnect~~ Done in the core (`src/muc.rs`): join with a nick and `maxstanzas=0`, wait for our self-presence (status 110), nick conflicts and other join errors as `RoomJoinFailed` (and the join call's error); leave; known rooms are rejoined after a fresh session only (a resumed one is still in them). Kicked, banned, removed from a members-only room, room destroyed or shut down become `RoomLeft` with the reason. Occupant events carry nick, real JID (Skylar rooms are non-anonymous), affiliation, role and status codes. Messages to a joined room go out as `groupchat` through the existing send calls (the worker routes them by room JID); group messages carry the room's stanza id, the sender's nick and real JID, and our own reflected messages are marked outgoing by origin id. No receipts or markers in groups.
18. ~~Group history through MAM~~ Done: `room_mam_query` and `room_catch_up` on the room's archive. The app fetches the newest 50 messages on the first join and catches up from the last room archive id after every join (key `<account>#room:<room>` in `ArchiveCursorStore`); room archive ids never move the account's own cursor.
19. ~~Members and admins~~ Done: `muc#admin` affiliation lists and changes built in the core (`room_members`, `room_affiliations`, `set_room_affiliation`, `set_room_role`); affiliation changes while not in the room arrive as `RoomAffiliation`.
20. ~~Room creation and settings, invites, bookmarks (0402)~~ Done: `create_room` (instant or configured; refuses an existing room), `room_config`/`set_room_config` (only fields the server's form offers), `destroy_room`, subject, mediated and direct (XEP-0249) invitations and declines, XEP-0402 bookmarks (`bookmarks`, `set_bookmark`, `remove_bookmark`, `+notify` push events from our own account only).

**3f app (done 2026-12-09)**: `lib/features/chats/data/xmpp_chat_groups.dart`, `lib/features/chats/presentation/group_widgets.dart`.
- A group is a persistent, members-only, non-anonymous, archived room (random `g-<32 hex>` on the server's MUC service; name in the room config and subject). The chat id is the room JID; the chat list shows groups (Groups filter) with the sender's name in the preview.
- Create group dialog (name, contacts picker, any account typed in), member panel (rank, presence; owners and admins add and remove members; owners can't be removed), rename, leave. Removed from a group: the chat stays read-only with a note.
- **Leaving** (fixed 2026-12-09): ejabberd refuses a member's change of their own affiliation (`not-allowed`, verified), so leaving used to leave a member who still got every encrypted copy. Now the leaver sends a leave announcement into the room (encrypted: a `group_leave` envelope; developer sign-in: `<left xmlns="urn:skylar:group:0"/>`; both with `<store/>`, so the room archives them), waits up to 3 s for the ack, removes the bookmark (our other devices leave too), leaves the room and drops the chat. Receivers take the leaver only from the room's report of the sender (real JID; never a nick or the payload), wait up to 5 s for them to go if they are still in the room (an old announcement of someone who came back is dropped), stop encrypting to them at once, show "X left the group" (English and Arabic, not counted as unread), and an owner's or admin's device that sees it, live or during the room's catch-up, checks the server's member list and sets the leaver's affiliation to `none` (members; admins only by an owner). An owner who leaves stays owner; the last owner first makes another member owner (an admin first, then by JID). Details and limits: docs/E2EE_ENVELOPE.md, section 8b.
- **Large groups** (fixed 2026-12-09, found by the stress test): a device whose session is not confirmed yet costs about 7.8 KB of base64 in every envelope (the handshake rides along until it replies), so a group with 8 or more silent member devices passed the core's 60 kB payload limit and could not send at all. `E2eeService.encryptForGroupSplit` now splits the devices over several envelopes that each fit (every device in exactly one), sent as separate groupchat stanzas; receivers skip the ones not for them, and repeats of a content id are dropped.
- **Removed groups vanished** (fixed 2026-12-09, found by the three-member integration test failing now and then): when removed, the app drops the room's bookmark, the server reports that to this device too, and the handler meant for another of our devices leaving dropped the chat; a removed group now stays read-only with its note.
- **Sender spoofing** (fixed in the core 2026-12-09): ejabberd passes a sender's own `<x muc#user><item jid=…/>` through in live groupchat messages, and the core preferred it over the occupant list, so a member could pose as another member (or as us). Live messages now take the real JID only from the occupant's presence; the archive's copy is rewritten by ejabberd and stays trusted. Encrypted groups were not affected in practice (the envelope's sender must match), plain groups and the leave announcement were.
- Invitations from roster contacts (the developer sign-in: the fixed dev contacts) are accepted on their own; others show above the chat list with Join and Decline.
- Bookmarks with autojoin keep the group list across sessions and devices: after every fresh sign-in the app joins the bookmarked rooms; a bookmark added on another device joins here.
- Sender names and avatars on incoming group bubbles (contact name, else nick).
- Phone sign-in: one groupchat stanza per message with one envelope for every member device plus our own other devices, conversation = room (docs/E2EE_ENVELOPE.md, section 8). Typing, replies, reactions, edits and deletions work (only the sender may edit or delete); no receipts or read markers. Developer sign-in: plain groupchat messages, labelled "Not encrypted".
- English and Arabic strings. Tests: `test/xmpp_chat_groups_test.dart` (plain, including the leave rules), `test/xmpp_chat_group_e2ee_test.dart` (encrypted fan-out with the real Rust core and a fake room service: four members all sending, the leave flow, a split message to 13 silent devices), `test/group_widgets_test.dart` (UI, Arabic RTL), the room catch-up in `test/xmpp_controller_test.dart`; `integration_test/group_chat_test.dart` (three dev password accounts, tonmoy, topu and alice: create, invite two, all three send and each gets the others' messages once with the right sender, member lists on all three, removal by the owner, the leave flow with the server's member list checked, refused rejoins; passes on macOS against the dev ejabberd) and encrypted group steps in `integration_test/e2ee_chat_test.dart` (phone sign-in, to be run by hand). Core: `live_group_chat`, `live_group_sender_claim_is_not_trusted`, `live_stress_group_burst`.

Left for 3f: a departed owner gets encrypted copies again once their announcement is out of the members' recent history (the "left" mark lives in memory), and a member re-added while offline can be removed again by their old announcement on an admin device catching up later; a split group message shows as sent when its last stanza is acked (a failure of an earlier stanza is not tracked); a member's changed safety number in a group is only logged (their device is left out, no banner); a member whose device list can't be fetched is skipped for that message; group messages from before we joined can't be decrypted (they never included our devices) and are skipped; room archive results without the sender's real JID can't be checked against the envelope and are dropped; persist groups and history (phase 4); admins (promote/demote) in the UI; group avatars.

**3g. Files and discovery (protocol done 2026-12-08)**

21. ~~HTTP upload (0363) slots~~ Done in the core: the upload service is found through disco (server, then its items) and cached; `request_upload_slot` checks the size limit and returns the PUT URL, headers and GET URL. The PUT itself is left to the app: the file is encrypted there first, Dart's HTTP stack streams large files with progress and cancellation, and the core stays free of an HTTP client.
22. ~~Service discovery and caps~~ Done: `disco_info`/`disco_items` queries; XEP-0115 caps in our presence, with our disco#info (also on the caps node) listing exactly what the session supports.

22b. ~~Attachments (app)~~ Done 2026-12-08 ([E2EE_ATTACHMENTS.md](E2EE_ATTACHMENTS.md)): skylar-crypto's chunked attachment format in the Rust core (64 KiB AES-256-GCM chunks, matches the spec's vectors), streamed file to file through the bridge; the app checks the upload limit, PUTs the ciphertext under a random name with progress and cancel, and sends a `file` content (link, key, digest, name, size, small preview) in the envelope. Small images download on their own, other files on tap; digest checked, decrypted into the cache. Attach button, drag and drop, image previews, file rows with progress, failure and retry, open and save as. Verified on macOS against the dev server (`integration_test/attachments_test.dart`).

Left for 3g: the dev ejabberd's `mod_http_upload` hands out URLs on an address clients can't reach (`put_url` should be `http://192.168.60.52:5280/upload`); HTTPS for the upload service; persisting chats and attachments; resumable transfers.

**3h. Testing (fault tests and fixtures done 2026-12-08)**

23. ~~Network-fault tests~~ Done: a throwaway ejabberd 26.09 (docker compose, own network, port 15222, accounts with random passwords) and an in-process TCP fault proxy (cut, blackhole, silent drop, refuse, latency) in `rust/xmpp-rs/skylar-xmpp-core/tests/fault/`. Five scenarios (cut mid-stream, blackhole past the ack timeout, server restart, network change, both sides at once) send numbered messages A→B; all pass with every message delivered exactly once (deduplicated by origin id), every receipt back and nothing failed. They found and fixed: no reconnect after a server restart (xmpp-parsers rejected ejabberd's `<failed/>` without `h`), slow detection of a blackholed link (now a ping probe once acks lag, about 15 s), `reconnect_now` not restarting a pending attempt (80 s → 6 s). Plus the `<conflict/>` gap from 3a: `Replaced` event, carried through the bridge to `XmppReplaced` in the Dart controller (state and log). How to run and results: `tests/fault/README.md`.
24. ~~Recorded stanza fixtures~~ Done: 12 real ejabberd stanzas (chat with stanza id, receipt, marker, typing, sent and received carbons, roster push, MAM result and fin, error bounce, IQ error, own-device presence) in `tests/fixtures/stanzas/`, checked offline by `src/fixture_tests.rs`; a capture test against the fault server refreshes them (README there).

Left for 3h:
- **Android parity suite** (needs the Android app, not built yet): the same scenarios and stanzas run against the Android app's XMPP layer, so both clients agree on the wire. It needs: (1) the Android app connecting to a test server we control (the fault ejabberd, or a copy) with a configurable host and port, plain TCP or a test CA; (2) a way to drive it from a test (an instrumented test or a debug-only command channel: sign in, send N numbered messages, report received ids, receipts and connection events); (3) the same fault proxy between the phone (emulator) and the server; (4) desktop↔Android pairs for every scenario, in both directions, checking ids, receipts, markers, carbons and MAM catch-up across the two implementations, and the envelope (`urn:skylar:e2ee:0`) once Android sends it; (5) fixtures captured from the Android client's own stanzas, parsed by the core's tests (and ours by Android's), to catch encoding differences.
- ~~The app side of reliability: persist the last stanza id and call `catch_up` after a fresh session (3d)~~ Done with 3d.
- Fault runs over TLS and on Windows and Linux.

25b. ~~Stress tests~~ Done 2026-12-09, opt-in (numbers on this Mac, debug Rust builds for the core, the dev ejabberd in Docker on the same machine):
- **Group burst, live** (`live_stress_group_burst`, `SKYLAR_STRESS_TESTS=1`, `SKYLAR_STRESS_N`): alice, bob and tonmoy in one room each send 200 messages at once (600). Every member got every other member's 400 messages exactly once, in per-sender order, with the right real JID; all 600 acked; everything delivered after 0.41 to 0.44 s (about 1,360 to 1,460 messages/s into the room, 4,100 to 4,400 deliveries/s). The room archive returned all 600 once and in order, 6 pages of 100 in 0.27 s; catch-up in one call in 0.21 s. With 1,000 each (3,000): 2.2 s (1,370 messages/s, 4,100 deliveries/s), archive 30 pages in 1.2 s, catch-up 3 calls (1,000 per call by design) in 1.0 s.
- **Direct burst with reconnects, live** (`live_stress_direct_burst_with_reconnect`): 500 messages alice→bob with receipts, a `reconnect_now` probe at 30 % and a forced link drop at 60 %: the session resumed (XEP-0198), 500 received once and in order, 500 acked, 500 receipts, in 0.46 to 0.61 s (about 800 to 1,100 messages/s end to end); 1,000 messages in 0.87 s.
- **Encrypted, Dart through the real Rust core** (`test/e2ee_stress_test.dart`, release library, in-memory servers): 1,000 encrypted direct messages through two chat repositories: encrypted and sent in 2.6 to 3.1 s (about 3 ms each), all decrypted at the receiver right behind, all 1,000 encrypted receipts back after 2.7 to 3.1 s (320 to 380 messages/s with receipts), none lost, repeated or out of order. Group fan-out to 20 members × 2 devices (39 recipient devices): with silent members (no session confirmed) each message is 306 kB in 6 stanzas (7.8 kB per device), encrypt 43 ms, decrypt 1.6 ms per device; after every device replied once 128 kB in 3 stanzas (3.3 kB per device: the post-quantum step rides along until the next reply), encrypt 31 ms; after a second reply 8.6 kB in 1 stanza (219 bytes per device), encrypt 7.6 ms, decrypt 0.8 ms per device. Keys for 40 devices in about 110 ms.
- Found and fixed: the group stanza limit (above, 3f), the sender spoofing (3f), removed groups vanishing (3f). Bottlenecks: the handshake and post-quantum payloads per silent device dominate group traffic (a busy group of mostly silent readers sends several stanzas per message; the v3 ratchet would remove the PQ part); every encryption saves the whole E2EE state (fine in memory; the debug file store writes it on every message, not measured); room catch-up in the app stops after 50 pages of 100.

**Later, outside the desktop app**

25. Mobile: push registration (0357), UniFFI bindings, Android `.so` and iOS xcframework.
26. Web: a WebSocket transport (tokio-xmpp has none), only if Flutter web ever needs this core.

### 4. Desktop security and storage (needs phase 1)
- OS key storage (Keychain, DPAPI, Secret Service with a fallback).
- An encrypted local database and local full-text search.
- A key directory client (HTTP keydir v2 today) and safety-number verification.

### 5. Real device linking (blocked on the Skylar API and the phone app)
QR linking where the phone signs the device list, history transfer, a device pass instead of a password, unlinking, and auto-logout after 14 days.

### 6. Feature parity and polish
- Android features: delete for everyone, reactions, polls, view-once, disappearing messages, voice notes, link previews.
- Desktop integration: notifications with reply, tray icon and badge.
- Shipping: auto-update, signing and notarization, Linux packages, the other 8 languages, accessibility.

## Progress (2026-12-07)
- **Rust core started** (`rust/skylar_core`): primitives (SHA-256, HMAC, HKDF, AES-256-GCM, X25519, Ed25519) match skylar-crypto's v1 BouncyCastle vectors; the call key schedule matches its known answers (the same ones Android checks). Key material is zeroized.
- **Call encryption on**: `flutter_webrtc` 1.7.0 vendored and patched (`packages/flutter_webrtc/SKYLAR_PATCH.md`), `livekit_client` 2.15.0, key provider with HKDF and 256-bit keys, VP8 and Opus without RED, identities `"<bare JID>#<hex>"`, unencrypted remote tracks refused. Verified on macOS (encrypted end-to-end test). Windows and Linux refuse 256-bit and fail closed until LiveKit's libwebrtc supports the key size.
- **Seeds are still dev seeds** (`dev_call_seeds.dart`, debug builds only, not secure). Real seeds need call invite/accept signalling over XMPP inside the Skylar envelope, and rotation every 30–60 s.
- **Phase 1, first part done** (`rust/skylar_core/src/v2`): ML-KEM-768 and ML-DSA-65 (libcrux), device keys with rotating signed and last-resort prekeys, signed bundles with a pinned signing key, one-time prekey batches signed through a Merkle root, PQXDH v2 signed by the initiator, and the Double Ratchet v2 with a post-quantum step every 50 messages or 24 h. Apps use `Device` and `Session`. Checked against every v2 reference vector byte for byte, plus end-to-end Rust↔Rust conversations (restarts, loss, reordering, duplicates, tampering, replay, rotation). Working with the C++ engine is not a goal for now (decided 2026-12-07).
- **XMPP core extracted** (`rust/xmpp-rs/skylar-xmpp-core`): xmpp-rs copied in at upstream `1710a6f`, our XMPP logic moved out of the Flutter bridge into a shared crate with its own unit tests. The Dart API is unchanged.
- **Audit done**, findings fixed: key providers disposed after calls, join/leave races, offline messages lost before the chat screen opened, failed messages shown as read, error bounces shown as chats, dev secret compiled out of release builds.

- **1:1 calls like a phone** (2026-12-07): voice or video call from a chat, ringing over XMPP (`urn:skylar:call:0`, signals modelled on Android's `call_inv` / `call_acc`), an incoming-call card (decline, answer with voice, answer with video), the camera switchable during any call, a fresh random room per call (`call-` + 32 hex), and a call history in the Calls tab (in memory until the local database exists). Not yet: ringtone and OS notification, group calls, seeds in the signals (needs the envelope), carbons so the caller's other devices see the call.

- **Encrypted envelope, crypto side** (2026-12-08): one XMPP message per chat message for all of the peer's devices and the sender's own other devices. The content is padded and encrypted once; each device gets the key through its own v2 session, with a key commitment and a binding to the sender, conversation and recipient list. Up to 1,000 recipient devices, so group messages fan out per device with the same sessions. Session records keep 3 sessions per peer device, so simultaneous starts and reinstalls converge; a changed signing key is reported as "safety number changed". Bridge: `start_session`, `encrypt_envelope`, `envelope_info`, `decrypt_envelope`, `verify_peer_bundle`, `session_record_info`. App: `E2eeService` with typed content (`E2eeContent`), a `PeerKeySource` interface for the keydir client, and state in a debug-only file (memory in release). Tested in the core (tampering of every byte, wrong recipient, replay, missing session or bundle, devices added and removed, races, reinstalls, restarts, a 40-device fan-out), in the bridge, and in Dart through the real Rust library.

## Next up
1. Carbons (13) and MAM (14) for the encrypted chats, then sealed sender, attachments, safety-number display, and the OS key store (phase 4) for keys and sessions.
2. Phase 2: call invite/accept with real seeds and the 30–60 s rotation; raise the Windows/Linux key size with LiveKit.
