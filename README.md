# Skylar Desktop

The Skylar messenger app for Windows, macOS and Linux, built with Flutter. It is a linked device: it signs in only by scanning a QR code with the Skylar phone app. See [docs/Skylar Messenger Blueprint.md](docs/Skylar%20Messenger%20Blueprint.md) for the whole system and [CLAUDE.md](CLAUDE.md) for project rules (target platforms, secrets, branches).

> **Moving to Kotlin Multiplatform.** This Flutter app will be retired; its replacement is a KMP app (ciphone-client on CommSdk). Since 2026-12-09 the two Rust cores live in the rust-core repository (https://oms.brotecs.com:3000/Brotecs/rust-core, `rust/xmpp-rs` and `rust/encryption-core`), with their history. `rust/xmpp-rs` and `rust/skylar_core` here are frozen copies: make Rust changes in rust-core only. The E2EE wire formats (`docs/E2EE_ENVELOPE.md`, `docs/E2EE_ATTACHMENTS.md`) now live in rust-core's `docs/formats/`. This repo stays as the reference for the port (`docs/kmp-port/PORTING.md` in rust-core).

## Status

UI shell only. The data layers are stand-ins:

- **Linking**: `FakeLinkingService` shows a real QR code; in debug builds a "Simulate phone scan" button completes linking.
- **Chats**: `MockChatRepository` serves sample chats; sent messages walk through the tick states and direct chats auto-reply.
- **Rust**: `rust/skylar_bridge` holds the XMPP client (tokio-xmpp: sign-in, reconnect, ping, plain messages) and will host the Skylar encryption core.
- **Calls**: a LiveKit test room on the dev server, without call encryption yet.

Research spikes live in [docs/spikes/](docs/spikes/).

## Setup

1. Flutter 3.50.1 (stable).
2. Rust stable via rustup:
   ```bash
   brew install rustup && rustup default stable          # macOS
   rustup target add aarch64-apple-darwin x86_64-apple-darwin
   ```
   On Windows use the rustup installer; on Linux your distro's rustup or rustup.rs.
3. Linux only: `clang cmake ninja-build pkg-config libgtk-3-dev`.
4. Enable the secret-scanning hook (see CLAUDE.md):
   ```bash
   brew install gitleaks && git config core.hooksPath .githooks
   ```

## Local dev servers

The app can sign in to the local comm-sdk ejabberd and join LiveKit rooms (debug builds only). Start both stacks first (see their own READMEs), using this Mac's LAN IP:

```bash
cd "<docker>/docker ejabberd" && PUBLIC_HOST=$(ipconfig getifaddr en0) docker compose up -d --no-build
cd "<docker>/livekit"        && NODE_IP=$(ipconfig getifaddr en0) docker compose up -d
```

Then create `config/dev.json` from [config/dev.example.json](config/dev.example.json) (it is git-ignored; the LiveKit secret must match the LiveKit `.env`) and run:

```bash
flutter run -d macos --dart-define-from-file=config/dev.json
```

- **Developer sign-in** appears under the QR code: sign in with a dev account (`alice`, `bob`, `tonmoy`, `topu`, password `pass1234`).
- **Settings** shows the XMPP status, a ping, a plain-text test message and the connection log.
- **Calls** opens a LiveKit test room. Everyone who enters the same room name joins the same room. The app signs its own join token with the dev secret, standing in for the Skylar API's room pass; release builds ignore all dev settings.

End-to-end checks against the running servers:

```bash
flutter test integration_test/dev_server_test.dart -d macos --dart-define-from-file=config/dev.json
(cd rust/skylar_bridge && SKYLAR_XMPP_HOST=$(ipconfig getifaddr en0) cargo test -- --ignored)
```

## Run and test

```bash
flutter pub get          # also generates lib/l10n/generated
flutter run -d macos     # or windows / linux
flutter analyze && flutter test
(cd rust/skylar_bridge && cargo test)
```

## Layout

```
lib/
  app.dart                 MaterialApp, theme, localization
  core/                    router, theme, settings, native bridge access
  features/
    linking/               QR linking (service, controller, screen)
    chats/                 models, repository + mock, list and conversation panes
    calls/  settings/
  l10n/                    app_en.arb, app_ar.arb (generated code is git-ignored)
  src/rust/                flutter_rust_bridge output (generated, committed)
rust/skylar_bridge/        Rust crate exposed to Dart
rust_builder/              Cargokit glue that builds the crate with Flutter
```

## Changing the Rust API

Edit `rust/skylar_bridge/src/api/`, then regenerate the bindings and commit the output:

```bash
cargo install flutter_rust_bridge_codegen --version 2.13.0 --locked
flutter_rust_bridge_codegen generate
```

## Translations

Add strings to `lib/l10n/app_en.arb` and the same keys to every other `.arb` file. The Arabic file exists to exercise right-to-left layout; the real translations will come from the Android app's string resources.
