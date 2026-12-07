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
- Byte-compatible with skylar-crypto v2 while phones still run the C++ build: prove it with its test vectors and live Rust↔C++ tests.
- Every key type wipes itself on drop (`zeroize`).

## Test

```bash
cargo test
```
