# Skylar Desktop

The Skylar messenger app for Windows, macOS and Linux, built with Flutter. It is a linked device: it signs in only by scanning a QR code with the Skylar phone app. See [docs/Skylar Messenger Blueprint.md](docs/Skylar%20Messenger%20Blueprint.md) for the whole system and [CLAUDE.md](CLAUDE.md) for project rules (target platforms, secrets, branches).

## Status

UI shell only. The data layers are stand-ins:

- **Linking**: `FakeLinkingService` shows a real QR code; in debug builds a "Simulate phone scan" button completes linking.
- **Chats**: `MockChatRepository` serves sample chats; sent messages walk through the tick states and direct chats auto-reply.
- **Rust**: `rust/skylar_bridge` is a stub crate wired through flutter_rust_bridge. It will host the Skylar encryption core and the xmpp-rs client.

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
