# Project rules

## Target platforms

This project is the Skylar desktop app. It targets only:

- macOS
- Windows
- Linux
- Web, as a secondary target, only where it works without compromising the desktop app

Mobile (Android and iOS) is out of scope. The blueprint (`docs/Skylar Messenger Blueprint.md`) covers mobile, but the phone apps are separate native projects, not this one.

- Do not write Android- or iOS-specific code, platform channels, plugins, configuration or build steps.
- Do not add packages that support only mobile. When choosing a package, check that it supports macOS, Windows and Linux.
- Do not add mobile builds to CI.
- Web support is best-effort. If a feature cannot work on web (for example native FFI to the Rust core, xmpp-rs, or OS key storage), keep it desktop-only behind a `kIsWeb` check or conditional import rather than blocking desktop work. The blueprint plans the production web client as a separate React app, so do not bend the desktop architecture to fit Flutter web.

## Rust encryption core

`rust/skylar_core` is the Skylar encryption core. It lives here for now but must stay ready to move to its own repository:

- It never depends on Flutter, flutter_rust_bridge, `skylar_bridge` or any other part of this repo. Apps and bindings depend on it, never the reverse.
- Everything it needs (tests, test vectors, `Cargo.lock`) stays inside its folder.
- Commit changes to `rust/skylar_core/` separately from app changes, so `git subtree split` gives it a clean history.
- Never copy or read libsignal's code (AGPL). Its dependency crates (libcrux, dalek, RustCrypto) are fine.

## Updating the XMPP library

The XMPP client is xmpp-rs (`tokio-xmpp` + `xmpp-parsers`), pinned to exact versions in `rust/skylar_bridge/Cargo.toml`. It ships a breaking release roughly once a year. An update is never Rust-only: always carry it through to the app side in the same change.

- **Rust:** `rust/skylar_bridge/src/api/xmpp.rs` is the only file that may use xmpp-rs. Keep its public API (`XmppSession`, `XmppConfig`, `XmppEvent`, `XmppEventKind`) stable where possible, and absorb library changes inside it.
- **Bindings:** if that API changes, run `flutter_rust_bridge_codegen generate` and commit the regenerated `lib/src/rust/` and `rust/skylar_bridge/src/frb_generated.rs`.
- **Dart:** update everything that consumes the API:
  - `lib/features/xmpp/` (`XmppClient`, `XmppController`);
  - `lib/features/chats/data/xmpp_chat_repository.dart`;
  - the UI that shows connection state (Settings dev panel, sidebar).
- **Fakes:** update the test fakes that implement those interfaces (`test/xmpp_controller_test.dart`, `test/xmpp_chat_repository_test.dart`).
- **Verify against the dev server, not only unit tests:**
  - `cargo test -- --ignored` in `rust/skylar_bridge` (with `SKYLAR_XMPP_HOST` set);
  - `flutter test`;
  - `integration_test/dev_server_test.dart` and `integration_test/app_e2e_test.dart` on macOS.
- **Other platforms:** check that the native build still works on Windows and Linux, since earlier xmpp-rs releases broke the Windows build.
- **Docs:** note behaviour changes (reconnect, stream resumption, new or removed features) in `docs/spikes/xmpp-rs-features.md`.

## Never commit secrets

Sensitive information must never be stored in this repository or shipped inside the app bundle. This covers, among others:

- API keys, access tokens, OAuth client secrets, webhook URLs with tokens
- Passwords, database connection strings, private URLs with credentials
- Private keys and certificates (`.pem`, `.key`, `.p12`, `.pfx`, `.jks`, `.keystore`, `.mobileprovision`)
- Signing material (Apple Developer ID certificates, Windows code-signing certificates, Android keystores and `key.properties`)
- `.env` files and any config file holding real credentials
- Service account files (e.g. `google-services.json` with private keys, `*-credentials.json`)

How to handle them instead:

- Keep local secrets in files matched by `.gitignore` (e.g. `.env`, `secrets.json`) and commit only a `*.example` template with placeholder values.
- In CI, use GitHub Actions encrypted secrets (`${{ secrets.NAME }}`), never hard-coded values.
- Pass build-time values with `--dart-define` / `--dart-define-from-file` pointing at an ignored file. Anything compiled into the Flutter app can be extracted from the binary, so real server-side secrets must not be embedded in the client at all.
- Before committing, check `git diff --staged` for anything that looks like a key or token.
- If a secret is committed by mistake, treat it as leaked: revoke and rotate it first, then remove it from history. Deleting it in a later commit is not enough.

### Pre-commit secret check

`.githooks/pre-commit` runs gitleaks on staged changes and blocks the commit if it finds a secret. Every developer must enable it once per clone:

```bash
brew install gitleaks            # or: winget install gitleaks / release binary on Linux
git config core.hooksPath .githooks
```

Do not bypass it with `git commit --no-verify`. For a confirmed false positive, add a `gitleaks:allow` comment on that line.

### CI secret check

The `secret-scan` job in `.github/workflows/desktop-build.yml` runs gitleaks whenever code reaches `main` and fails the build if it finds a secret. Since it does not run on `develop`, check your own commits before pushing there.

## Branches

- `develop`: day-to-day work. All changes are committed and pushed here. GitHub Actions does not run on this branch.
- `main`: release branch. Code reaches it only by merging `develop` into `main`. Each merge triggers the desktop build workflow (secret scan, then Windows, Linux and macOS builds). Pushing a `v*` tag also publishes a GitHub Release.
