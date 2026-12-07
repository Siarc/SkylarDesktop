# Skylar Desktop plan (updated 2026-12-07)

## Where we are
- Modern UI shell in light and dark (sidebar, chat list, conversation, call stage, link screen, settings).
- Developer sign-in to the local comm-sdk ejabberd (debug builds, `config/dev.json`). Chats run over XMPP (xmpp-rs / tokio-xmpp 6.0) in plain text, with server acks, delivery receipts, read markers and typing indicators.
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

### 3. XMPP layer (xmpp-rs)
1. Answer server queries (ping, disco#info, caps), add timeouts on every request, add reconnect jitter, stop on a wrong password.
2. Roster and the per-device presence map (contacts never show online today).
3. Carbons, then message history (MAM) with duplicate removal.
4. Group chats: occupants, rejoin after reconnect, admin lists.
5. File upload (encrypted first) and avatars.
6. Move receipts, typing, corrections and replies into the encrypted envelope.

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
- **XMPP core extracted** (`rust/xmpp-rs/skylar-xmpp-core`): xmpp-rs copied in at upstream `1710a6f`, our XMPP logic moved out of the Flutter bridge into a shared crate with its own unit tests. The Dart API is unchanged.
- **Audit done**, findings fixed: key providers disposed after calls, join/leave races, offline messages lost before the chat screen opened, failed messages shown as read, error bounces shown as chats, dev secret compiled out of release builds.

## Next up
1. Phase 1: the rest of the primitives (ML-KEM-768, ML-DSA-65), then identity and bundles, PQXDH and the Double Ratchet.
2. Phase 2: call invite/accept with real seeds and the 30–60 s rotation; raise the Windows/Linux key size with LiveKit.
