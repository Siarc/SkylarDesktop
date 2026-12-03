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
