# skylar_core

Skylar's end-to-end encryption core in Rust: message encryption (PQXDH, Double Ratchet, groups, attachments, local encryption at rest) and the call key schedule. It is a port of skylar-crypto's C++ v2 engine and will replace it on every platform. The Triple Ratchet comes later as protocol v3.

## Kept ready to become its own repository

This crate lives in the Skylar Desktop repo for now, but is set up so it can move to its own repository unchanged:

- **Standalone:** no dependency on Flutter, flutter_rust_bridge, `skylar_bridge` or anything else in this repo. Apps depend on it, never the other way round.
- **Self-contained:** its own `Cargo.toml`, `Cargo.lock`, tests and test vectors, all inside this folder. Nothing here refers to paths outside it.
- **Platform neutral:** no UI, networking or storage. Bindings (`flutter_rust_bridge`, `uniffi`, `wasm-bindgen`) live in separate crates.
- **Its own history:** keep commits that touch this folder separate from app commits, so `git subtree split --prefix=rust/skylar_core` produces a clean history when it moves.

## Rules

- Written from the published specifications and our own C++ code. Never from libsignal's code (AGPL). Using the crates libsignal depends on is fine: libcrux ML-KEM, the dalek crates, RustCrypto.
- Follows skylar-crypto's v2 specification (`MESSAGE_CRYPTO_V2_DESIGN.md`, `MESSAGE_CRYPTO_V2_FORMATS.md`). Working with the C++ engine is not a goal right now (decided 2026-12-07): the Rust core must work with itself. The spec's reference vectors are still checked, as an independent proof that the implementation is right.
- Every key type wipes itself on drop (`zeroize`).

## What works (phase 1, first part)

- Primitives: SHA-256, HMAC, HKDF, AES-256-GCM, X25519, Ed25519 (`primitives`), ML-KEM-768 and ML-DSA-65 through libcrux (`pq`).
- Device keys: X25519 identity, ML-DSA-65 signing key, signed prekeys and last-resort ML-KEM prekeys that rotate every 7 days, sealed-sender keys, one-time prekey batches signed once through a Merkle root (`v2::keys`, `v2::device`).
- Bundles: signed, checked for user, device, expiry and a pinned signing key ("safety number changed").
- Session start: PQXDH v2 (X25519 + ML-KEM-768), signed by the initiator with ML-DSA-65 (`v2::session_start`).
- Double Ratchet v2 with a post-quantum step every 50 messages or 24 hours per direction, out-of-order delivery (up to 2,000 skipped keys), replay refusal, and transactional state: a refused message never changes the state (`v2::ratchet`).
- Padding to size buckets, and storage formats for device keys and sessions.
- Multi-device envelope (`v2::envelope`, a Skylar extension; the spec has one message per device): the padded content is encrypted once under a random message key, and each recipient device gets that key through its own session, with a key commitment and a binding to the header (sender, conversation, recipient list). Up to 1,000 recipient devices, so group messages reuse it as per-device fan-out. A `SessionRecord` keeps up to 3 sessions per peer device, so simultaneous session starts and reinstalls converge. Format and derivations are in the module docs.
- Attachments (`v2::attachment`, FORMATS D15 / F5-D6): a random 32-byte key per file, AES-256-GCM in 64 KiB chunks, the chunk index and a last-chunk flag in each nonce and the header in each chunk's AD, so cut, reordered, spliced or re-headed files fail. Streaming in both directions (`encrypt_stream`, `decrypt_stream` over `Read`/`Write`, one chunk in memory) with the SHA-256 of the encrypted file for the message; chunk-by-chunk `Encryptor`/`Decryptor` for callers that do their own I/O. Matches the spec's `files.txt` attachment vectors byte for byte.
- Call key schedule (`call`).

Apps use `v2::Device` (own keys and bundles) and `v2::Session` (one per peer device): `Session::initiate`, `Device::accept`, `Session::encrypt` / `decrypt`, and `encode` / `decode` for storage. To send one message to many devices they use `envelope::seal` and `envelope::open` with a `SessionRecord` per peer device.

Not yet: sealed sender, archives, local storage encryption, safety-number display. Group messages use the envelope's per-device fan-out (decided), not sender keys.

## Test

```bash
cargo test
```

- `tests/vectors_v1.rs`, `tests/vectors_v2.rs`: the spec's reference vectors, byte for byte (ML-KEM, ML-DSA, encoding, every derivation, bundles, batches, session start, a 26-step ratchet conversation including every stored state, attachments).
- `tests/conversation.rs`: two devices talking through the public API with real randomness: restarts, loss, reordering, duplicates, tampering, handshake replay, a changed signing key, post-quantum steps and key rotation.
- `tests/attachment.rs`: attachments at every chunk boundary, empty and 20 MiB files, short reads, chunks in any order, every header byte and a spread of chunk bytes flipped, a wrong key, truncation (also with a matching forged header), extra bytes, swapped and foreign chunks, a re-headed file, a digest mismatch.
- `tests/envelope.rs`: the envelope between two users with two to three devices each: first message, replies, every device reading every message, tampering (every byte), a wrong recipient, replays, a missing session or bundle, devices added and removed, simultaneous session starts, a reinstalled peer, restarts, a forged key that doesn't match the commitment, limits, and a 40-device fan-out with its size per device.
