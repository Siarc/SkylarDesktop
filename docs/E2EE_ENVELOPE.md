# Skylar encrypted envelope (`urn:skylar:e2ee:0`)

> Superseded: since 2026-12-09 the maintained copy is `docs/formats/E2EE_ENVELOPE.md` in the rust-core repository. Don't update this one.

**Status:** first version, 2026-12-08. Implemented in the Rust core (`rust/skylar_core/src/v2/envelope.rs`), the bridge (`rust/skylar_bridge/src/api/e2ee.rs`) and the app (`lib/features/e2ee/`). On the wire since 2026-12-08 for phone-signed-in accounts: chat messages, delivery receipts, read markers, typing and call signals travel only inside it (`E2eeMessenger`, `XmppChatRepository`, `EncryptedCallSignalChannel`). The developer password sign-in (debug builds) stays in plain text and its chats say so.

How one chat message reaches every device of the peer and the sender's own other devices, end-to-end encrypted, in one XMPP message.

## 1. Decisions

- **One XMPP message per chat message**, addressed to the peer's bare JID, carrying one envelope for all recipient devices.
- **Encrypt once, then the key per device** (the layout follows OMEMO; the sessions are skylar-crypto's v2: PQXDH + Double Ratchet with post-quantum steps):
  - a fresh random 32-byte message key `K` encrypts the padded content once with AES-256-GCM;
  - each recipient device gets `K`, plus a binding to the envelope, through its own 1:1 session.
- **skylar-crypto's spec has no multi-device format** (Android sends one `<ratchet>` per device). This envelope is a Skylar extension, defined here and in the core's module docs. Working with Android's C++ engine is not a goal right now; Rust to Rust works.
- **The Rust core builds and reads the envelope's bytes.** The XML around it is trivial (one base64 element), so every app and XMPP library carries identical bytes.
- **Group messages reuse it** (decided): a group message is encrypted per member device with the same 1:1 sessions, so the recipient list holds up to 1,000 devices.

## 2. On XMPP

```xml
<message to="bob@skylar.example" type="chat" id="0d6f…">
  <skylar-enc xmlns="urn:skylar:e2ee:0">AiABDGFsaWNl…</skylar-enc>
  <encryption xmlns="urn:xmpp:eme:0" namespace="urn:skylar:e2ee:0" name="Skylar"/>
  <store xmlns="urn:xmpp:hints"/>
  <body>This message is end-to-end encrypted.</body>
</message>
```

- `<skylar-enc>` holds the Envelope blob (section 3) as standard base64 with padding, no line breaks. Exactly one per message. Dart: `EnvelopeXml.toXml` / `EnvelopeXml.fromText`.
- `to` is the peer's bare JID (or the room's, section 8b), never a full JID: the server delivers it to every online device of the peer and stores it for offline ones.
- `type="chat"` for 1:1. Group messages use `type="groupchat"` to the room (section 8b).
- `<encryption>` (XEP-0380) tells other clients what this is; `<store>` (XEP-0334) and the fallback `<body>` make the server archive (MAM) and forward it like any chat message. The body is a fixed string and says nothing about the content.
- Receipts, read markers, typing, corrections, retractions, replies, reactions and call signals travel **inside** the envelope (section 5), never as the plaintext XEP-0184, XEP-0333 or XEP-0085 elements (receipts would otherwise leak which message was read).
- The sender's own other devices receive the same stanza as a sent carbon (XEP-0280, step 13) or from MAM. Until carbons are on, they hold their entry but never see the stanza; the only copies they get today are of messages sent to the own bare JID (notes to self), which show as outgoing.
- The receiving app passes the stanza's `from` to `E2eeService.decrypt`; a sender account that differs from the envelope's is refused.
- A receiver that registered `urn:skylar:e2ee:0` never sees the fallback body as a message: `skylar-xmpp-core` hands the message over as a `Payload` event only (and sends no plaintext receipt for it).

How each content type is sent (`E2eeDelivery` in `lib/features/e2ee/application/e2ee_messenger.dart`). Every envelope carries the EME element.

| Content | Hint (XEP-0334) | Fallback body | Outbox (re-sent until acked) |
|---|---|---|---|
| `text`, `file`, `correction`, `retraction`, `reaction`, `group_leave` | `<store/>` | yes | yes |
| `receipt`, `displayed` | `<no-permanent-store/>` (offline delivery, not archived) | no | yes |
| `typing` | `<no-store/>` | no | no |
| `call` | none (the server's rules: stored offline, shown as a missed call later) | no | no |

So the server can tell a chat message from a control message by the body and hint, even though their content is hidden.

## 3. Binary format

Blobs use the v2 encoding: `0x02 (protocol version) ‖ type (1 byte) ‖ fields`, each field `tag ‖ LEB128 length ‖ value`, tags strictly increasing, unknown tags, missing required fields and trailing bytes rejected (skylar-crypto FORMATS section 1). Types 0x20–0x22 are Skylar's.

**Envelope (0x20)**

| Tag | Field | Size |
|---|---|---|
| 1 | sender user (bare JID) | 1–1024 |
| 2 | sender device id | 1–256 |
| 3 | conversation: the bare JID the message is addressed to (the peer, or the room) | 1–1024 |
| 4 | commitment (E1) | 32 |
| 5 | recipients: `BE32(len) ‖ EnvelopeRecipient` each, sorted by (user, device) bytes, no duplicates, 1–1000, never the sender device | ≤ 16 MiB |
| 6 | `AES-256-GCM(Pad(content)) ‖ tag` (E5) | 80 – 262,160 |

**EnvelopeRecipient (0x21):** 1 user · 2 device · 3 Handshake blob (0x03, optional: present until that device has replied once) · 4 RatchetMessage blob (0x04) carrying the key payload.

**SessionRecord (0x22, storage only):** 1 sessions with one peer device, newest used first: `BE32(len) ‖ SessionState (0x05)` each, at most 3.

**Derivations** (`LP(x) = BE16(len(x)) ‖ x`, `Z32` = 32 zero bytes):

| # | Value | Definition |
|---|---|---|
| E1 | Commitment | `SHA-256("Skylar_EnvelopeCommit_v2" ‖ K)` |
| E2 | Header AD | `"SkylarEnvelope2" ‖ LP(sender user) ‖ LP(sender device) ‖ LP(conversation) ‖ commitment ‖ BE32(n) ‖ LP(user_i) ‖ LP(device_i) …` for the n recipients in order |
| E3 | Binding, per recipient | `SHA-256(header AD ‖ LP(that recipient's handshake, empty when absent))[0:24]` |
| E4 | Key payload | `K ‖ binding` (56 bytes), encrypted by the recipient's session, which pads it to 64 |
| E5 | Content key | `HKDF-SHA256(salt = Z32, ikm = K, info = "Skylar_Envelope_v2", 44)` → AES key `[0:32]`, nonce `[32:44]`; AD = header AD |

**Why each piece:**
- The **commitment** makes every recipient open the same content. AES-GCM alone is not key-committing: a malicious sender could otherwise give two devices two keys that decrypt the same ciphertext to different texts.
- The **binding** ties a key payload to this header (sender, conversation, recipient list, commitment) and to the handshake next to it. A payload can't be moved to another envelope or recipient list, and no byte of a device's part of the envelope can change unnoticed.
- The **header AD** on the content binds the same header to the content.
- The **sessions' own AD** binds both parties' identity keys, signing keys, users and devices, so a key payload only opens in the session between exactly that sender device and that recipient device.

### Encrypt (`envelope::seal`)
1. Check sizes; sort recipients; refuse duplicates, the sender itself, a session that names other parties, or one that can't send.
2. Draw `K`; compute the commitment, the header AD and per recipient the binding.
3. Each recipient's active session encrypts `K ‖ binding` (and attaches its pending handshake).
4. Encrypt `Pad(content)` once with E5.
5. Only then replace the sessions in the records. Store the records, then send.

### Decrypt (`envelope::open`)
1. Decode; find this device's entry (else "not for this device").
2. Try each session in the sender device's record, newest first. A session that decrypts the key payload and whose binding, commitment and content all check becomes the active one.
3. Otherwise, if the entry carries a handshake this device hasn't accepted yet: verify the sender device's bundle (fetched from the key directory, checked against the pinned signing key: "safety number changed" otherwise), accept the handshake (consumes the one-time keys it names), then check as in 2. The new session becomes active; older ones stay.
4. Otherwise refuse: "duplicate" if a session saw that message, "no session" if there was nothing to try.
5. On success store the record (and the device keys when a session was accepted), then show the content. **Any failure changes nothing.**

## 4. Sessions

- **Starting:** before encrypting, every recipient device needs a session. The app fetches its bundle with one-time keys from the key directory (`claim=1`), the core checks user, device, expiry, signature, the one-time keys' Merkle proofs and the pinned signing key, and starts a session. Its first messages carry the handshake until the device replies.
- **Several sessions per device:** the SessionRecord keeps the newest 3. When both sides start a session at the same time, each accepts the other's and the record still reads both; the first message that decrypts with an older session makes it active again, so both sides settle on one session.
- **Lost or out-of-step sessions:** an envelope that can't be read ("no session", "undecryptable") marks that sender device; the next message to it starts a new session, which the other side accepts. `E2eeService.resetSession` does the same on request.
- **Reinstalled peer (new keys, same device id):** its bundle no longer matches the pinned signing key. Outgoing, the device is left out of the envelope and reported (`EncryptedMessage.safetyNumberChanged`; if it was the peer's only device, `E2eeFailure.safetyNumberChanged`). Incoming, its session start is refused with `safetyNumberChanged`. After the user accepts (`trustNewIdentity`), the new key is pinned.
- **Device list:** the recipients are the devices the key directory lists for the peer and for this account, minus this device (cached 5 minutes; refreshed when an unknown device of a known account starts a session). A removed device simply isn't listed any more: it gets no entry and reads nothing new.

## 5. Content

The plaintext is UTF-8 JSON, padded by the core to the next size bucket (64, 128, … 256 KiB; skylar-crypto F5-D1) so the server sees only the bucket.

```json
{"v":1,"type":"text","id":"8f3a…","ts":1765190400000,"body":"Hi!","replyTo":"77b1…"}
```

Common fields: `v` format version (1), `type`, `id` (message id that receipts, corrections, replies and reactions refer to), `ts` send time in Unix milliseconds. Fields with no value are left out. Unknown fields are ignored and unknown types are kept as "unknown", so newer apps can add both; a missing `id`, `type` or `ts` is an error.

| `type` | Fields | Meaning |
|---|---|---|
| `text` | `body`, `replyTo`? | A message, optionally a reply |
| `correction` | `replaces`, `body` | New text for an earlier text message of the same sender ("edited") |
| `retraction` | `retracts` | Deletes an earlier message of the same sender for everyone ("This message was deleted") |
| `reaction` | `to`, `reactions` (list) | The sender's whole set of reactions to a message (empty removes) |
| `receipt` | `of` (list of ids) | Delivered |
| `displayed` | `upTo` | Read up to and including that message |
| `typing` | `state` (`active`, `composing`, `paused`, `inactive`, `gone`) | Chat state |
| `call` | `signal` | A call signal (invite, accept, key rotation…), the call feature's JSON unchanged |
| `file` | `url`, `key`, `digest`, `size`, `name`, `mime`?, `thumb`?, `width`?, `height`? | An encrypted attachment on the HTTP upload service; see [E2EE_ATTACHMENTS.md](E2EE_ATTACHMENTS.md) |
| `group_leave` | none | Groups only: the sender is leaving the group (section 8b) |

Dart: `E2eeContent` (sealed) in `lib/features/e2ee/domain/e2ee_content.dart`.

Receiving rules (the same as XEP-0308, 0424 and 0444 in the plain-text developer sign-in):
- `correction` and `retraction` apply only when the envelope's sender wrote the message they name (our own other devices count as us). Ones naming an unknown message, or someone else's, are ignored. A deleted message takes no further corrections or reactions; a correction never applies to a file.
- `replaces` and `retracts` always name the **original** message id, also for a second edit.
- `reaction` holds the sender's whole set for that message: it replaces their earlier set (an older `ts` than one already applied is ignored), and an empty list removes it. At most 20 reactions per sender and message are kept.
- `replyTo` names the message replied to; receivers show a quote of it when they have it.
- "Delete for me" sends nothing; the device just hides the message (also when the same message arrives again).

## 6. Limits and sizes

| Item | Limit |
|---|---|
| Recipient devices per envelope | 1,000 |
| Content (JSON) | 262,140 bytes (fills the 256 KiB bucket); files go as attachments |
| User / device / conversation ids | 1024 / 256 / 1024 bytes |
| Envelope blob | 16 MiB |
| Sessions kept per peer device | 3 |

Cost per recipient device (binary; base64 adds a third):

| Situation | Bytes per device |
|---|---|
| Steady state | about 200 (ids + a 64-byte key payload in a ratchet message) |
| Session not confirmed yet (handshake attached) | about 5,800 (ML-KEM ciphertext, PQ ratchet key, ML-DSA signature) |
| Chain carrying a post-quantum step (every 50 messages or 24 h per direction, and the first reply) | about 2,400, until that device replies |

The content itself counts once. ejabberd's `max_stanza_size` must allow the largest envelopes: a first message to 10 new devices is about 80 KB in base64. A first group message to hundreds of new devices would be several MB; see open items.

## 7. Errors

| Core / bridge (`E2eeErrorKind`) | Dart (`E2eeFailure`) | What the app does |
|---|---|---|
| `notForThisDevice` | `notForThisDevice` | Ignore (not addressed to this device, or it was removed) |
| `duplicate` | `duplicate` | Drop silently (replay, MAM overlap) |
| `undecryptable` | `undecryptable` | Show "couldn't decrypt"; the next message to that device starts a new session |
| `noSession`, `senderBundleNeeded` without a bundle | `noSession` | Same |
| `safetyNumberChanged` | `safetyNumberChanged` | Warn; `trustNewIdentity` after the user accepts |
| — | `noRecipients` | The peer has no device in the key directory |
| — | `wrongSender` | Stanza `from` ≠ envelope sender: drop |
| — | `wrongConversation` | Conversation ≠ the chat it arrived in (section 8b): drop |
| `invalidInput` | `badContent` | Content too large or not valid JSON |
| `badBundle`, `expired`, `wrongIdentity` while starting a session | device listed in `EncryptedMessage.unavailable` | Retry later |
| `cannotSend`, `malformed`, `internal` | `failed` | Log the kind (never content or keys) |

## 8. What the server can see

- Who sends to whom and when (XMPP routing), the message's size bucket and the number of recipient devices.
- The sender's and recipients' account and device ids, and the conversation JID, in the envelope header (the same information XMPP routing already shows, plus device ids).
- That a session is new (the handshake's size) and when a post-quantum step happens.
- Not the content, its type (a receipt looks like a message of the same bucket), reactions, corrections, replies or call keys.

Sealed sender (planned) would hide the sender from the server.

## 8b. Group chats

A group is a members-only, non-anonymous XEP-0045 room. A group message is one `groupchat` stanza to the room's bare JID, carrying one envelope:

- **Recipients (fan-out):** every device of every member, by real bare JID, plus the sender's own other devices. Members are the room's affiliation list (owners, admins, members, kept current by occupant and affiliation events) plus anyone in the room. The same 1:1 sessions are used as in direct chats. Devices whose key changed or that can't be reached are left out and reported (logged), as are members whose device list can't be fetched; the message still goes to the rest. Sending fails (`noRecipients`) only when no other member has a device that can receive. `E2eeService.encryptForGroup`, `E2eeMessenger.sendToRoom`.
- **Binding:** the envelope's conversation is the room's bare JID, part of the header AD, so the per-device key payloads can't be moved to another chat. A receiver checks it before opening (unauthenticated header) and again after (authenticated): a group stanza must name its room, and a direct stanza from another account must name our own account. Anything else is `wrongConversation` and dropped silently, so a direct envelope can't be replayed into a group, nor a group's into a direct chat or another group.
- **Sender:** the room reports the sender's real JID (non-anonymous rooms); the receiver passes it as `from`, so the envelope's sender account must match it (`wrongSender` otherwise). A group message without a real JID is dropped. Live, `skylar-xmpp-core` takes the real JID only from the occupant's presence: ejabberd passes a sender's own `<x muc#user><item jid=…/>` through unchanged, so a claim inside the message is ignored (verified against the dev ejabberd, `live_group_sender_claim_is_not_trusted`). In the room's archive ejabberd overwrites that element with the real sender, so archived copies use it.
- **Not addressed to this device: skipped silently** (decided). This happens when a device was added or joined after the sender last fetched our device list, and for history from before we joined. A note for every such message in every group would be noise; the sender's next message, once its device list cache (5 minutes) expires, includes the new device. Messages that are addressed to this device but fail to open still show "couldn't decrypt".
- **Own reflections:** the room sends every message back to its sender. The sending device remembers its stanza ids and drops its own copies before decrypting; our other devices open them (they are recipients) and show them as ours.
- **Content:** the same types as 1:1 (section 5). No `receipt` or `displayed` in groups (no per-member delivery or read state); `typing` is sent like in 1:1. Corrections and retractions are accepted only for the sender's own messages. Delivery hints are the same as in the table in section 2.
- **Size:** each message costs about 200 bytes per recipient device in steady state and about 5.8 KB (7.8 KB in base64) per device whose session is not confirmed yet, which stays so for every message until that device sends something back. When one envelope would pass the core's 60 kB payload limit, the sender splits the devices over several envelopes that fit, each device in exactly one, sent as separate groupchat stanzas (`E2eeService.encryptForGroupSplit`); receivers skip the stanzas not for them and drop repeats of a content id. Measured (`test/e2ee_stress_test.dart`, 39 devices): 6 stanzas per message with silent members, 3 after one reply each (post-quantum step), 1 (8.6 kB) after two.
- **Leaving (`group_leave`):** XEP-0045 does not let a member give up their own membership (ejabberd answers `not-allowed`, verified), so the leaver sends a `group_leave` envelope into the room (fanned out like a message, `<store/>` so the room archives it), waits up to 3 s for the server's ack, then removes the group's bookmark (their other devices leave too) and leaves the room. Receivers:
  - take the leaver from the room's report of the sender (the authenticated envelope sender, equal to the real JID), never from a nick or the content;
  - if the leaver is still in the room, wait up to 5 s for them to go (live they leave right after announcing); if they stay, the announcement is dropped (an old one from the archive, after they came back);
  - then stop encrypting to them at once (left out of the fan-out and the member list, even before the server's list changes), show "X left the group" (one line per announcement id; not unread), and, on an owner's or admin's device that is in the room, read the room's member list and set the leaver's affiliation to `none` if it is `member` (or `admin`, when the device is an owner's). Several admin devices doing this at once is harmless.
  - A member who joins the room again, or whom an admin adds again, counts as a member again.
  - **Owners:** an owner who leaves stays owner (an owner's affiliation is never removed by this). If no other owner is left, the leaving owner's device first makes another member owner (an admin first, then the first member by JID), so the group stays manageable. Alone in the group, the room just stays. Open item: a departed owner gets encrypted copies again once their announcement is out of the members' recent history (each device keeps the "left" mark in memory only).
  - **Known limit:** a member who is re-added while offline, before every admin device has caught up with the room's archive, can be removed again by their old announcement on an admin device that catches up later; adding them again fixes it.
- **Developer sign-in:** plain `groupchat` messages, labelled "Not encrypted". Its leave announcement is a plain payload, `<left xmlns="urn:skylar:group:0"/>` with `<store/>`, handled the same way; encrypted accounts ignore it.

## 9. Code map

| Layer | Where | Entry points |
|---|---|---|
| Core | `rust/skylar_core/src/v2/envelope.rs` | `seal`, `open`, `Envelope`, `SessionRecord` |
| Bridge | `rust/skylar_bridge/src/api/e2ee.rs` | `start_session`, `encrypt_envelope`, `envelope_info`, `decrypt_envelope`, `verify_peer_bundle`, `session_record_info` |
| App | `lib/features/e2ee/application/e2ee_service.dart` | `E2eeService.encryptForUser`, `encryptForGroup`, `decrypt` (with `room`), `trustNewIdentity`, `resetSession`, `updateDeviceKeys` |
| App | `lib/features/e2ee/application/e2ee_messenger.dart` | `E2eeMessenger.send`, `sendToRoom`, `incoming` |
| App | `lib/features/e2ee/data/peer_key_source.dart` | `PeerKeySource` (implemented by the keydir client) |
| Attachments | `rust/skylar_core/src/v2/attachment.rs`, `lib/features/attachments/` | see [E2EE_ATTACHMENTS.md](E2EE_ATTACHMENTS.md) |
| App | `lib/features/e2ee/data/e2ee_store.dart` | `E2eeStore.forBuild()`: a file in debug builds, memory in release until phase 4 |

## 10. Open items

- **Transport:** done for 1:1 (3b). Left: carbons (13) so own devices see sent messages; MAM catch-up (14); corrections, retractions, replies and reactions are sent and shown since 3e.
- **Stanza limit:** `skylar-xmpp-core` refuses payloads over 60 kB, so a first message to very many new devices fails with a reason until envelopes are split (below).
- **Large fan-outs:** group envelopes over the stanza limit are split by devices (section 8b); direct messages to one account with very many new devices are not split yet. A split message shows as sent when its last stanza is acked.
- **Post-quantum steps in groups:** in v2 a chain with a PQ step carries 2.3 KB per device until that device replies, so a busy group with silent members pays it on many messages. The v3 Triple Ratchet (SPQR chunks) removes it.
- **Storage:** release builds keep sessions in memory only until the OS key store (phase 4); the "start a new session" marks are kept in memory only.
- **Device list authenticity:** the key directory's device list is trusted for which devices exist (not for their keys). Phase 5's phone-signed device list closes that.
- **Safety numbers:** display and QR verification are not built yet; pins are trust-on-first-use.
- **Groups:** a member's changed safety number only leaves their device out (logged, no banner yet); room archive messages without the sender's real JID are dropped; new members can't read history from before they joined (by design of per-device fan-out).
