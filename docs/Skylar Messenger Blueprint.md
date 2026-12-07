Blueprint

[How Skylar works](#overview) [Call encryption](#call-options) [User flows](#flows) [Server architecture](#server) [Scaling plan](#scaling) [Platforms](#platforms) [WhatsApp features](#features)

Product & engineering plan · native Android & iOS · Flutter desktop · React web · Rust core · ejabberd · LiveKit

# Skylar Messenger Blueprint

What it takes to turn Skylar into a WhatsApp-class messenger on Android, iOS, Windows, macOS, Linux and the web: end-to-end encrypted chat on ejabberd, voice and video calls (1:1 and group) on LiveKit with end-to-end encrypted media, and the server pieces (API, database, push, media, LiveKit) that tie them together. Every status below comes from a scan of the Skylar app, comm-sdk and the comm-sdk docker server.

**LiveKit**1:1 and group calls, end-to-end encrypted media

**4 apps**native Android and iOS, Flutter desktop, React web, one Rust core

**Per-sender key**call media locked on the phones, key replaced every 30–60 seconds and on every join and leave

**Post-quantum from day one**PQXDH and the Double Ratchet at launch; the Triple Ratchet follows as protocol v3

## How Skylar works, end to end

One picture of the whole system, three ways through it. **Make a call** shows every part of Skylar working together, from tapping Call to hanging up. **Send a message** follows a message to every device: device lists, sessions, groups and receipts. **How encryption works** opens up the Rust core and shows how a message is locked and unlocked, from first contact to the post-quantum Triple Ratchet. Alice's phone is on the left, the Skylar server in the middle and Bob's phone on the right. Press Play, or step through with Next and Back. Green means locked end to end: only the phones can open it, never the server.

**Decided.** Launch uses the v2 protocol that Android runs today (PQXDH and the Double Ratchet, with sender keys for groups), ported from the skylar-crypto C++ library to our own Rust core. The Triple Ratchet (adding SPQR) follows as protocol v3; the version in every header lets apps upgrade without breaking older ones. No AGPL code: we write the Rust core from the published specifications and our own C++ code, and open-source it, while the apps and server stay closed. An external security audit is done before launch. Calls use a **per-sender call key**: LiveKit’s built-in frame encryption (AES-256) locks each sender’s voice and video with their own key, derived from a fresh seed on every join and leave and every 30–60 seconds (see [Call encryption](#call-options)). *Updated 7 Dec 2026.*

Step 1 of 18

#### Alice taps Call

Green is locked end to end. Dashed lines are connections; a line lights up when something travels on it, and a lock on the moving dot means only the phones can open it. "Holds" shows which keys and passes each phone has at that moment. Everything inside the green outline runs on one Skylar server. This is the planned design: the app today places calls over SIP and IAX.

Call steps in writing1:1 and group

### Voice / video call

1. Both apps keep an XMPP connection to ejabberd: TLS to the server, signed in with the phone's login pass, or a linked device's device pass (phone-to-server only)
2. Tap the call icon in chat
3. App sends a start-call request over XMPP (an IQ to calls.skylar: the Skylar API, connected to ejabberd as a component); the API opens a LiveKit room, notes in Redis who is in the call, makes a **room pass** for each person, and sends back, as the IQ reply, one package locked with the caller's public key: the caller's pass, the callee's pass locked for the callee, the call ID and the callee's **public keys**
4. First call between them: the caller's Rust core starts an end-to-end session (PQXDH, then the Double Ratchet; the Triple Ratchet in v3) with each of the callee's devices; the invite carries the handshake, and the session is complete when the callee opens it
5. Caller unlocks the pass and joins; the phone makes its **call key** and gives it to LiveKit's encryption
6. The **call ID, the callee's locked pass and the call key** go to the callee inside an E2EE invite through ejabberd (never in plain text)
7. All of the callee's devices ring (push if the app is closed)
8. The device that answers opens the invite and its **room pass** with its private key, joins and sends its own call key back E2EE (only if the pass has expired does it ask the API for a fresh one, over XMPP); the others stop ringing
9. Media flows through LiveKit; every frame is locked with the sender's call key, and each side sends a fresh key every 30–60 seconds. The room pass only opens the door
10. Call ends → call entry in chat and call log

### Group call

1. Tap call in a group → the same XMPP request to calls.skylar; the API creates a LiveKit room and a **room pass** for each member, each locked with that member's public key, and sends the caller one package locked with her public key
2. Invite with the call ID, that member's locked pass and the caller's call key goes to each member device as an E2EE message through ejabberd
3. Members open their own **room pass** and join (late joiners ask the API for one with the same XMPP request); each member sends their own call key to the others the same way
4. When someone joins or leaves, and every 30–60 seconds, every sender makes a fresh call key and sends it E2EE
5. Banner shows the ongoing call; anyone can rejoin

Notes3 points

**Three lanes, three jobs**Call setup (Skylar API) decides who may join. Chat (ejabberd) carries the invite. The call room (LiveKit) carries the voice and video. Each lane goes to its own server part, so the diagram reads row by row.

**Pass and keys, two jobs**The room pass only opens the door to the room; the server locks it with its owner's public key. The call key locks the voice and video. Every sender has their own, and it is replaced when someone joins or leaves and every 30–60 seconds. The call keys travel inside locked chat messages, so the server passes them on without being able to read them.

**Group calls**These work the same way with up to 32 people. The server gives every member their own locked room pass, and each sender's call key goes to every member device as a locked message, like sender keys in group chats. When someone joins or leaves, every sender makes a new key, so a newcomer can't hear earlier talk and a leaver can't hear later talk.

Step 1

Green is locked end to end: only the phones can open it. A lock on a moving dot means the server carries it without being able to read it. "Holds" shows which keys each phone has, "Sessions" shows the Triple Ratchet session with each device, and the panel in the server shows what the server can see and what a locked message is made of. How the keys work inside the Rust core is in the How encryption works tab. The full call flow is in the Make a call tab.

Notes3 points

**Chat (XMPP)**The first message to each device uses that device's public keys (PQXDH, post-quantum) to start a session. After that the Double Ratchet (the Triple Ratchet from v3) makes a fresh key for every message, so one leaked key can't open older or newer messages. Group chats use sender keys, shared through these one-to-one sessions. A message's body is locked once; each of Bob's devices, and Alice's own other devices, gets a small key locked through its own session.

**Typing, receipts, presence**Typing indicators and read and delivery receipts travel inside the locked envelope like any message, so the server sees only that a small message passed. Presence (online, last seen) stays visible to the server, which needs it to route messages, and follows the user's privacy settings.

**What the server sees**Only locked text and locked packets, plus who talks to whom and when. Private keys never leave the devices, and call keys travel only inside locked chat messages.

Step 1

Inside the Rust core, from first contact to a reply. Green chips are keys the phone holds; private halves never leave the phone. The middle shows exactly what travels and what the server can read. The same core runs in every Skylar app.

Notes4 points

**Why “Triple”**Three ratchets work together. The symmetric chain gives every message a new key. The Diffie-Hellman ratchet mixes in a fresh X25519 secret every time the conversation turns, so a stolen key stops working. SPQR (Sparse Post-Quantum Ratchet) mixes in fresh ML-KEM secrets, so that recovery also holds against a future quantum computer. Each message key is derived from both the Double Ratchet and SPQR.

**Why two kinds of key agreement**PQXDH combines X25519 (well tested today) with ML-KEM-768 (built to resist quantum computers). An attacker has to break both to read anything, so a flaw in either one alone isn’t enough.

**Why the payload is locked once**The text, photo key or call key is locked once with a random payload key. Only that 32-byte key is locked again for each device, so a person with several devices costs about 100 bytes more per device, not a full copy.

**Our own implementation**Written by us in Rust from Signal’s published specifications (PQXDH, Double Ratchet, SPQR), with no libsignal code, on audited building blocks. See Encryption details for the crates and how it is checked.

## Encryption details

How call media is locked (a per-sender call key), and the shared Rust core that does all the locking in every app. How a message and a call are locked is shown in the walk-throughs at the top.

### Call encryption: per-sender call key

Voice and video are locked on the phones before they reach LiveKit. Each person in a call has their own call key for what they send, made by the Rust core and handed to LiveKit’s built-in frame encryption. The keys travel only inside locked chat messages, so the server never holds them.

|  | How it works |
| --- | --- |
| How keys are made | The Rust core makes a random 32-byte seed for each sender and derives the frame key from it (HKDF-SHA256). A fresh random seed (not derived from the old one) replaces it when someone joins or leaves and at a random interval of 30–60 seconds, and goes to everyone else in the call as a small locked chat message. The first seeds travel in the encrypted call invite and accept. |
| Who locks the frames | LiveKit’s built-in frame encryption (AES-256-GCM), fed with our keys through its key provider (16 key slots), configured identically on every client: per-participant keys, raw key bytes, HKDF, 256-bit, ratchet salt `"SkylarCallFrameKey/v1"`, LiveKit’s own ratchet off, VP8 video and Opus without RED. |
| If a key leaks | It opens that sender’s media until the next change, at most 30–60 seconds. Used keys are deleted, so earlier media stays safe. |
| Joiners and leavers | New keys on every join and leave: newcomers can’t hear earlier talk, leavers can’t hear later talk. |
| Work per platform | Small key-provider code on each platform using official LiveKit SDK calls. One exception: LiveKit’s Flutter plugin (`flutter_webrtc`) does not pass the 256-bit key size to WebRTC, so desktop carries a small patch until it is upstreamed (see the note below). |
| Upkeep | Follows LiveKit’s normal releases. Known pitfall: after setting a new key, each sender’s key index must be switched too, only once everyone has the new key. |
| Key size | AES-256 on every client, with HKDF key derivation. LiveKit Android (2.31+) and the Apple WebRTC framework support it today; Flutter needs the patch above, and on Windows and Linux also a rebuilt WebRTC library. |
| Server message load | Every sender sends a new key to everyone in the call every 30–60 seconds. At 10 million users this adds roughly 5–7K messages per second through ejabberd at peak (see the Scaling plan). |

Notes and research3 points · sources

**What others do**The IETF standard for encrypting call frames, SFrame (RFC 9605), keeps frame encryption separate from key management and requires every key to belong to one sender. As far as we know, most encrypted calling replaces per-sender keys on join, leave and over time rather than every frame; this was not confirmed for every product.

**Why a per-sender key**It works on every platform through LiveKit’s official SDKs, with no forks to maintain once the 256-bit key size reaches LiveKit’s Flutter plugin. Because each new key comes from a fresh random seed, a phone whose memory leaked is locked out again within 30–60 seconds. The interval was 10–30 seconds in the first plan; 30–60 seconds halves the message load, and joins and leaves still change keys at once. A new key for every frame would add little real protection: whoever can read one frame key from memory can usually read what makes the next ones.

**Checked (Dec 2026)**LiveKit’s Flutter SDK supports its encryption on Windows, macOS and Linux (`lkPlatformSupportsE2EE`), and its native layer supports HKDF. The 256-bit key size is the gap: the Apple WebRTC framework accepts it but `flutter_webrtc` never passes it, and the prebuilt WebRTC library for Windows and Linux (m150.7871.09) has no key-size option at all. Desktop therefore needs a patched `flutter_webrtc`, plus a rebuilt or upstream-fixed WebRTC library for Windows and Linux. Details in `docs/spikes/livekit-e2ee-desktop.md`.

Research, Nov 2026: [LiveKit encryption](https://docs.livekit.io/transport/encryption/start/) · [LiveKit key provider options](https://docs.livekit.io/reference/client-sdk-js/types/KeyProviderOptions.html) · [LiveKit e2ee reference](https://docs.livekit.io/reference/python/livekit/rtc/e2ee.html) · [key index pitfall](https://github.com/mindroom-ai/mindroom/pull/4240) · [flutter-webrtc E2EE](https://github.com/flutter-webrtc/flutter-webrtc/blob/main/Documentation/E2EE.md) · [WebRTC Android FrameEncryptor](https://webrtc.googlesource.com/src/+/HEAD/sdk/android/api/org/webrtc/FrameEncryptor.java) · [WebRTC iOS RTCRtpSender](https://webrtc.googlesource.com/src/+/HEAD/sdk/objc/api/peerconnection/RTCRtpSender+Native.h) · [RFC 9605 SFrame](https://www.rfc-editor.org/rfc/rfc9605) · [Signal group calls](https://signal.org/blog/how-to-build-encrypted-group-calls/)

### Shared encryption core (Rust)

Step 1

One Rust library holds the whole encryption protocol, for messages and call keys alike. Each platform wraps it in its own language and supplies key storage, the chat connection and the LiveKit SDK. Shared test vectors keep every build byte-for-byte compatible.

Notes6 points

**Our own implementation**The protocol (PQXDH, the Double Ratchet, sender keys, envelope; SPQR and the Triple Ratchet in v3) is written by us from Signal’s published specifications and ported from our own skylar-crypto C++ v2 engine, which Android runs today. Clean-room: the people writing it don’t read libsignal’s AGPL code; the open-source crates libsignal depends on are fine to use. The core is published as open source under Apache-2.0 or MIT, so anyone can check the encryption; the apps, server and API stay closed.

**Why Rust**One codebase builds for every platform. It is memory-safe when it reads messages from other people, and the pure-Rust crypto crates compile to WebAssembly without extra work. The core also builds and reads the `<skylar-enc>` envelope, so all four XMPP libraries (Smack, Martin, xmpp-rs and the web's JavaScript library) carry identical bytes.

**Call key manager**Makes each sender's call seed and key, replaces them on join, leave and every 30–60 seconds, packs it into a locked key-update message for ejabberd, and hands the key and its slot number to LiveKit's key provider (see [Call encryption](#call-options)).

**Chat client outside the core**The core does no networking. Android, iOS and web use their own XMPP libraries; only the Flutter desktop app uses a Rust XMPP client, xmpp-rs, kept as a separate Rust package next to the core.

**The web is weaker, but contained**The browser downloads the app's code from the server on every visit, and has no hardware key storage, so a compromised server could ship code that reads messages on that browser. Because web is a linked device, the damage stays small: it has its own keys (never the phone's), can't link other devices, holds only recent history, and the phone can unlink it at any time. To narrow it further: prefer the signed Windows, Mac or Linux app, publish a hash of every web release with a verifier like WhatsApp's Code Verify, keep web keys non-extractable, alert the phone when a device is linked, and log web out when idle.

**Linked devices**The phone is the main device; Windows, Mac, Linux, web and tablets are linked to it by QR code. The core keeps a separate session for every device, locks each message's body once and adds a small key locked for each device, and checks the device list your phone signed, so a server can't slip in a device of its own.

Building blocks6 crates

| Job | Crate | Note |
| --- | --- | --- |
| ML-KEM-768 | `libcrux-ml-kem` (Cryspen), or RustCrypto `ml-kem` | libcrux is formally verified (Apache-2.0). Confirm the audit status of `ml-kem` and that the chosen crate builds for WebAssembly |
| X25519 | `x25519-dalek` | Audited, BSD-3 |
| Signatures | `ed25519-dalek`; `ml-dsa` if we sign device lists post-quantum too | Identity key signs prekeys and the device list |
| AES-256-GCM | `aes-gcm` | Audited by NCC Group |
| HKDF, HMAC, SHA-2 | `hkdf`, `hmac`, `sha2` | RustCrypto |
| Wiping keys from memory | `zeroize` | Every key type clears itself when dropped |

How we keep it safe7 rules

- **Follow the specs exactly:** PQXDH, Double Ratchet, SPQR and the Triple Ratchet as Signal published them. No changes of our own to the protocol
- **Clean room:** written from the specs and papers only, never from libsignal’s code
- **A version in every header,** so the protocol can be fixed or upgraded without breaking older apps
- **Test vectors and cross-platform tests:** the same input gives the same bytes on Android, iOS, desktop and web
- **Fuzzing and constant-time checks** on everything that reads data from other people
- **Keys in secure hardware** where the platform has it; `zeroize` everywhere else
- **External audit before launch** (for example NCC Group, Trail of Bits or Cure53), booked early. It covers the v2 protocol shipped at launch; the Triple Ratchet (v3) gets its own audit before it ships

## User flows

The main journeys, step by step.

### Sign up and sign in

Step 1

Next time you open the app there is nothing to type: your phone signs in with its saved pass. Green stays secret on your phone; amber happens only when you move to a new phone.

Sign-up screens, step by step8 steps

1. Welcome, terms consent (exists)
2. Enter phone number, country picker
3. SMS code (6 digits, 60 s resend); Play Integrity check
4. If the number has a registration lock: enter PIN
5. Restore backup? (recovery code or PIN)
6. Profile name and photo
7. Contacts permission → discover friends on Skylar
8. App creates keys, uploads prekeys; API provisions the XMPP account

### Link a computer or browser

Step 1

Up to 4 linked devices. Your phone can unlink any of them at any time, and they log out by themselves if the phone isn't used for 14 days. Signing up again on a new phone logs out the old phone and every linked device. No password can add a device: only a scan from your phone can.

Linking, step by step5 steps

1. Open Skylar on Windows, Mac, Linux, web or a tablet → QR code
2. Phone → Linked devices → scan
3. Phone signs the new device into the device list
4. New device creates its keys; recent history sent end-to-end encrypted
5. Unlink any time from the phone; auto-logout after 14 days without the phone

Linked devices: edge cases6 cases

| Case | What happens |
| --- | --- |
| Link a new device | The device list changes and the phone signs the new list. keys.skylar sends a small “device list changed” notice over XMPP to people who chat with you, so their apps fetch the new list. Senders start a session with the new device. Contacts see no “security code changed”, because the account’s identity key didn’t change |
| Unlink a device | The phone signs a list without it; senders stop locking keys for it |
| New phone, same number | New account identity key. The old phone and all linked devices are logged out; contacts see “security code changed” |
| Groups | Each device has its own sender key, sent to every member device through one-to-one sessions |
| Calls | The invite carries a key for each of the callee’s devices, so all of them ring; the one that answers joins |
| Safety number | Made from the account (phone) identity key, so linking devices doesn’t change it |

More everyday flowssend, receive while closed, groups, new phone, verify · 5

### Send a message

1. Open chat (or tap a contact)
2. Type / record / attach
3. First message: app fetches the contact's device list and a prekey bundle per device over XMPP (keys.skylar) and starts an encrypted session with each device
4. Single tick when the server accepts, double when delivered, blue when read
5. Offline contact: ejabberd stores it, push wakes their phone
6. Typing and read receipts are locked like messages; presence (online, last seen) is visible to the server

### Receive while app is closed

1. ejabberd sees no active session → mod_push → push service
2. Android: FCM data push (no content) wakes the app, which connects, pulls offline messages and decrypts
3. iOS: the APNs push carries the locked message; the Notification Service Extension decrypts it with the Rust core and shows it. Calls ring through PushKit and CallKit
4. On iOS the extension and the app share the session store, with a lock so both can't move the same session forward at once
5. Desktop keeps its chat connection open; web uses Web Push
6. Shows a notification with sender, text preview, reply and mark-read

### Create a group

1. New group → pick members → name and photo
2. API checks limits; app creates the MUC room
3. Sender keys distributed to every member device
4. Share invite link or QR (exists)

### New phone, same number

1. Sign up with OTP (+ PIN if locked)
2. The old phone and all linked devices are logged out; contacts see "security code changed"
3. Restore the encrypted backup with the recovery code or PIN
4. Media downloads in the background

### Verify a contact

1. Contact info → Encryption
2. Compare the 60-digit number or scan their QR
3. Mark verified; any later key change shows a warning

## Server architecture

Services to run in production. ejabberd, the Skylar API, LiveKit, PostgreSQL, Redis and the push service run together on one Skylar server (object storage and SMS are external); ejabberd keeps routing messages (and routes call-start and key requests to the Skylar API, which joins it as an XMPP component), the new Skylar API owns accounts, keys, devices, provisioning and call setup, and LiveKit carries calls.

Step 1

Everything in the green outline runs on one machine. Green arrows are locked end to end: messages and call packets are locked on the phones, and the server passes them along but can't read them. The room pass only opens the call room.

Notes5 points

**What phones talk to**Chat (ejabberd) delivers messages and keeps them for friends who are offline. It also carries call invites and call key updates, which hold the call ID and the call's media keys inside the locked message. Accounts (Skylar API) handles sign-up, uploading public keys, linking devices and files over HTTPS. It is also connected to ejabberd as an XMPP component, so the time-critical requests go over the phone’s open XMPP connection: starting a call (calls.skylar) and fetching someone’s device list and key bundles (keys.skylar). The replies come back the same way. Calls (LiveKit) carries voice and video.

**What the call server can and can't do**The room pass only decides who may join: Accounts makes one for each person on the call, locked with their public key, and LiveKit checks it. Every voice and video packet arrives already locked on the phones, with keys that travel only inside locked chat messages. LiveKit never gets those keys, so it forwards packets it cannot open, the same way ejabberd handles messages.

**Helpers on the same machine**Notifications wakes phones that are asleep. The database (PostgreSQL) keeps accounts and locked message history. Quick memory (Redis) holds short-lived things like sign-up codes and live call rooms.

**Push on iOS**On Android the wake-up carries no content. iOS doesn't reliably wake apps for silent pushes, so its APNs push carries the locked message and the Notification Service Extension decrypts and shows it (it has about 24 MB of memory, which the small Rust core fits in). Calls ring through VoIP PushKit and CallKit.

**Outside the server**Google and Apple deliver the wake-up to phones. File storage keeps locked photos and nightly backups. An SMS service texts sign-up codes.

## Scaling plan

How the same services grow from 1 thousand to 10 million users, and how traffic is spread across machines. The design doesn't change as it grows: the same services are split onto their own machines, then run as clusters, then copied into more regions. All numbers are planning estimates to confirm with load tests.

### Starting assumptions

|  | 1 thousand users | 1 million users | 10 million users |
| --- | --- | --- | --- |
| Active each day (\~40%) | 400 | 400K | 4M |
| Connected at the busiest time (\~15%) | 150 | 150K | 1.5M |
| Messages per day (\~60 per active user, ×1.5 deliveries to linked devices; each stored once) | \~36K | \~36M | \~360M |
| Messages per second at the busiest time | under 5 | \~2K | \~20K |
| People in calls at the busiest time (\~1–2%) | 10–20 | 10–20K | 100–200K |

Calls cost the most. A one-to-one video call uses about 1.5–2 Mbps per person in each direction through LiveKit, so 20K people in video calls is roughly 30–40 Gbps of server traffic. Chat at the same scale is small by comparison. Plan call bandwidth and LiveKit nodes first.

### Four phases

| Phase | Users | Setup |
| --- | --- | --- |
| 1. One machine | up to \~20K | Everything on one strong server (16 vCPU, 64 GB), as in [Server architecture](#server). Nightly backups and monitoring |
| 2. Split the services | \~20K–200K | ejabberd, Skylar API, PostgreSQL, Redis and LiveKit each on their own machine, with a spare for each critical part |
| 3. Clusters | \~200K–3M | Every service runs on several machines behind load balancers (the diagram below) |
| 4. More regions | 3M–10M+ | The same setup copied into more than one region, close to users, especially for calls |

### How traffic is spread

Step 1

The setup from phase 3 (about 200K users) onwards. Stacked boxes run on many machines. Every balancer, cluster and database has at least one spare, so losing one machine doesn't stop the service. Encryption doesn't change: the servers still only pass along locked data.

Numbers per service8 services

| Service | 1 thousand | 1 million | 10 million |
| --- | --- | --- | --- |
| ejabberd (chat) | 1 node | Cluster of 3–5 nodes (\~50K connections each, with room to spare). Sessions in Redis, offline messages in PostgreSQL | 15–30 nodes, possibly split by region |
| Skylar API | 1 copy | 4–10 copies, stateless, added automatically | 20–50 copies, added automatically |
| PostgreSQL | 1 database | Primary + 2 read replicas, PgBouncer for connections. Big tables (offline messages, prekeys) split into partitions | Split by user, for example with Citus, or separate databases by job. Delivered messages deleted quickly to keep it small |
| Redis | 1 copy | Primary + replica with automatic failover (Sentinel) | Redis Cluster across several nodes |
| LiveKit (calls) | 1 node | \~20–40 nodes, sized by bandwidth | 150–300 nodes in several regions, near users |
| TURN (calls on strict networks) | Built into LiveKit | Separate TURN servers | TURN in each region |
| Push | Inside the API | Separate workers reading from a queue | Queue cluster with more workers |
| Files and photos | Object storage | Object storage + CDN | The same, with a CDN in each region |

Which balancer for which traffic7 traffic types

| Traffic | Balancer | How |
| --- | --- | --- |
| XMPP chat (long-lived TCP) | Layer 4: HAProxy or a cloud network balancer | Least connections, so new phones go to the emptiest node. Inside the cluster any ejabberd node can deliver to a user on another node |
| Web chat (WebSocket, port 443) | Layer 7: HAProxy, NGINX or a cloud HTTP balancer | Same idea, with WebSocket support |
| Skylar API (HTTPS) | Layer 7 | Round robin across stateless copies, more added on CPU load |
| LiveKit signalling | Layer 7 | The phone connects through the balancer; LiveKit tells it which node holds the room |
| LiveKit voice and video (UDP) | **None** | Each node has its own public IP and phones send media straight to it. LiveKit's Redis routing puts everyone in a room on the same node |
| Skylar API ↔ ejabberd (calls.skylar, keys.skylar) | None | Each API copy opens its own component connection to ejabberd inside the server network; phones never reach it directly. Check that ejabberd spreads requests across the connections |
| PostgreSQL | PgBouncer | Writes go to the primary, reads can go to replicas |

Things to plan forencryption load, call keys, reconnect storms, regions · 4

### What end-to-end encryption adds

- A message body is locked once; each extra device adds only a small locked key, about 100 bytes. ejabberd stores the message once and delivers it to each connected device, which the estimates count as ×1.5 deliveries
- The first message to a device carries the PQXDH handshake, about 1.1 KB more (the ML-KEM ciphertext); later messages don’t
- Group messages use sender keys, so a group message is locked and sent once, not once per member
- Every new chat takes a one-time prekey from PostgreSQL, so the prekey table needs fast reads and deletes
- The server keeps little: messages are deleted once delivered, so the database stays much smaller than a cloud-history service

### Call key traffic

- Every sender sends a new call key to everyone in the call every 30–60 seconds, as a locked message through ejabberd
- A 1:1 call adds about 0.05 messages per second; a 32-person call about 25
- At 10 million users that is roughly 5–7K extra messages per second at peak, about a third on top of ejabberd’s peak load
- Ways to cut it further: an even longer timer (the interval is one constant in the Rust core, tuned after load tests), the timer only in group calls, or sending key updates over LiveKit’s data channel, still locked end to end
- Call start and key requests also go through ejabberd: one IQ and one reply per call start, device list or bundle fetch, handed to the Skylar API connected as a component. Small next to messages, but run the component connection from several API copies and check that ejabberd spreads requests across them

### Reconnect storms

- If a chat node restarts, all its users reconnect at once
- Apps wait a short random delay before reconnecting, and longer after each failure
- XMPP stream resumption lets a phone pick up where it left off instead of reloading everything
- Restart nodes one at a time during quiet hours

### Where to put servers

- The app supports Bangla, Hindi and Arabic, so the first region should be near South Asia and the Middle East
- LiveKit nodes matter most for distance: call delay grows with every hop
- GeoDNS sends each phone to the nearest region once there is more than one

### Before trusting these numbers

- Load-test chat with Tsung or ejabberd's benchmark tools: connections per node and messages per second
- Load-test calls with LiveKit's `lk load-test`: people and bandwidth per node
- Alert on connections, CPU, bandwidth and database delay, and add machines at about 60% use

## Platforms

Skylar runs on Android, iOS, Windows, macOS, Linux and the web. The plan: native apps on phones, one Flutter app for desktop, a separate React web app, and all encryption in one shared Rust core.

Step 1

Four apps, one security core. Green is the encryption code, written and tested once in Rust. The web box is amber because it is the weakest platform: the browser loads its code from the server on every visit.

|  | Android | iOS | Desktop · Windows, macOS, Linux | Web |
| --- | --- | --- | --- | --- |
| Screens | Kotlin · Jetpack Compose (today's app) | Swift · SwiftUI | Flutter | React · TypeScript |
| Chat (XMPP) | Smack | Martin | xmpp-rs (Rust) | JavaScript library over WebSocket |
| Calls | LiveKit Android SDK + ConnectionService | LiveKit Swift SDK + CallKit / PushKit | LiveKit Flutter SDK | LiveKit JS SDK |
| Rust core binding | `uniffi` | `uniffi` | `flutter_rust_bridge` | `wasm-bindgen` |
| Key storage | Keystore / StrongBox | Keychain / Secure Enclave | DPAPI · Keychain · Secret Service | IndexedDB + WebCrypto, non-extractable keys |
| Push | FCM, no content | APNs with the locked message, decrypted in the Notification Service Extension | Chat connection stays open | Web Push |
| Call encryption | LiveKit key provider | LiveKit key provider | LiveKit key provider | LiveKit key provider |

Why this splitnative phones, Flutter desktop, React web, costs

### Native phones

- Today's Android app, comm-sdk and Smack carry on instead of being rewritten
- The best call handling: incoming-call screen, lock-screen ringing, Bluetooth and car audio, staying alive in the background (ConnectionService, CallKit + PushKit)
- iOS decrypts pushes in the Notification Service Extension with the small Rust core
- Lower memory and battery use, which matters on low-end Android phones
- LiveKit's Kotlin and Swift SDKs are its most mature and get fixes first

### Flutter desktop

- One codebase for Windows, macOS and Linux
- LiveKit's Flutter SDK is official on all three, so no wrapping of SDKs
- Chat through xmpp-rs, a Rust XMPP client kept in its own package next to the core
- Better than Tauri, which relies on the system's web engine with weak calling support (especially on Linux), or Electron, which is heavy

### Separate web app (React)

- LiveKit's JavaScript SDK is its most mature and gets fixes first; call encryption works in the browser without the extra worker build Flutter web needs
- Fast first load. Flutter web downloads its whole rendering engine before anything shows
- Feels like a website: text selection, find in page, right-click, links, autofill and screen readers all work
- Mature JavaScript XMPP libraries over WebSocket, which ejabberd supports. Flutter web would need xmpp-rs to work over WebSocket in the browser, which is unconfirmed
- A small codebase is easier to lock down: strict Content Security Policy, pinned script hashes, a published hash for every release, non-extractable keys
- Keeps browser limits out of the desktop app, and web developers are easy to hire
- Scope stays small: a linked device with chat and calls; sign-up and backups stay on the phone

### Costs and how we handle them

- Four sets of screens (Compose, SwiftUI, Flutter, React) can drift apart: one feature spec, and a feature ships on every platform together
- The Mac app doesn't share code with the iOS app (Flutter and SwiftUI)
- Four XMPP libraries: one wire spec and shared test fixtures (below)
- Three binding tools wrap the Rust core: keep its API small and stable
- Martin has a small team behind it, and xmpp-rs' high-level client is less complete: check stream resumption and message history support before committing

**One wire spec, four XMPP libraries.** Every app speaks the same XMPP. One written spec defines the `<skylar-enc xmlns="urn:skylar:e2ee">` envelope (a protocol version in every header, one `<key rid>` per device and a payload locked once; the layout follows OMEMO, but with PQXDH and the Triple Ratchet, so it is not the OMEMO standard and plain XMPP clients can't read it), the start-call request (an IQ to calls.skylar), the device list and key bundle requests (IQs to keys.skylar), the call invite and call key messages, and the XMPP extensions every app must support: stream management, message carbons, message history (MAM), delivery receipts, push and group chats. The Rust core builds and reads the envelope, so all four libraries carry identical bytes. Shared test fixtures run in every app's CI, and each library must send and accept exactly the same stanzas.

Other options considered6 options

| Option | Phones | Desktop | Web | Reuses today's Android app |
| --- | --- | --- | --- | --- |
| Native phones + Flutter desktop + React web Chosen | Native, best call handling | Flutter, official LiveKit SDK, Linux included | React on LiveKit's JS SDK | **Yes** |
| Native phones + Flutter desktop and web | Native | Flutter | Flutter web: shares desktop code, but heavier first load and a weaker browser feel | Yes |
| Flutter everywhere | Flutter + native call plugins | Flutter | Flutter web | No, screens are rewritten |
| Native phones + React for web and desktop | Native | Tauri: weak calling in the system web engine, especially Linux. Electron: heavy | React | Yes |
| Kotlin Multiplatform + Compose | Yes, but Smack doesn't run on iOS | Runs on Java with no LiveKit SDK; we'd wrap LiveKit's Rust SDK | Young target; we'd wrap LiveKit's JS SDK ourselves | Most |
| React Native | Yes | No LiveKit SDK on Windows or macOS | Separate web build | No |

LiveKit's SDK lineup and how its encryption works are as researched in Nov 2026; confirm against LiveKit's current docs before committing.

## WhatsApp features

The WhatsApp features Skylar aims to match, and where each one stands today.

Have built and working Partial exists but incomplete To build in this plan Later after launch

All 52 features20 Have 9 Partial 21 To build 2 Later

### Account & profile

- Sign up with phone number (SMS code)To build
- Find friends from phone contactsTo build
- Profile photo, name and aboutPartial
- Two-step verification PINTo build
- Change number, delete accountTo build
- Privacy: last seen, profile photoHave
- Block contactsHave

### Chats

- One-to-one and group chatsHave
- Group admin tools, invite links and QRHave
- Photos, voice notes, documents, contactsHave
- Polls, stickers, live locationHave
- View-once photosHave
- Reply, forward, react, edit, delete for everyoneHave
- @mentions and chat searchHave
- Disappearing messagesHave
- Mute and wallpapersHave
- Video messages from the cameraPartial
- GIF searchPartial
- Link previewsTo build
- Starred messagesTo build
- Pin and archive chatsTo build
- Export chatTo build
- Broadcast listsTo build
- Status (stories)Later
- Communities and channelsLater

### Delivery & notifications

- Sent, delivered and read ticksHave
- Typing, online and last seenHave
- Messages arrive after being offlineHave
- Chat history catch-upHave
- Message notifications with replyTo build
- Wake up when the app is closed (push)Partial

### Calls

- Voice call to a contactPartial
- Video callsTo build
- Group calls (up to 32)To build
- Ring when the app is closedPartial
- Call from a chat, call linksTo build
- Call historyHave

### Security & privacy

- End-to-end encrypted messages (post-quantum)Have
- Rust encryption core (v2 port; Triple Ratchet later)To build
- End-to-end encrypted callsTo build
- Verify a contact (safety number, QR)Partial
- Encrypted backupPartial
- App lock and chat lockTo build
- Linked devices: Windows, Mac, Linux, web, tablet (up to 4)To build
- Report spamPartial

### App

- Light and dark themes, colour themesHave
- 10 languages incl. Bangla, Hindi, ArabicHave
- Tablet layoutHave
- Windows appTo build
- Mac appTo build
- Linux appTo build
- Web appTo build

Sources: Skylar app (`app/src/main/java/com/sb/app/compose`), comm-sdk modules, `comm-sdk/docker/ejabberd.yml.tpl`, `SECURITY_REVIEW_ISSUES.md`, `PRODUCTION_READINESS.md`. Status as of 25 Nov 2026; plan updated 30 Nov 2026 · Today: the Android app (Kotlin, Compose) uses comm-sdk for XMPP chat, encryption and SIP/IAX calls. Planned: native Android and iOS apps, one Flutter app for Windows, macOS and Linux, a separate React web app, calls on LiveKit with media locked on the devices (a per-sender call key), and all encryption in a shared Rust core; SIP/IAX stays in comm-sdk and is not used for the new calls.