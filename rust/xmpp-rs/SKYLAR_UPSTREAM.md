# Skylar copy of xmpp-rs

This folder is a copy of the xmpp-rs repository, brought in without its git history, plus Skylar's own changes. It will move to its own repository later; everything Skylar adds stays inside this folder so that move is a plain copy.

## Upstream base

| | |
|---|---|
| Repository | https://gitlab.com/xmpp-rs/xmpp-rs |
| Commit | `1710a6f99edd18cd926a2dc5d14ec532a2a6ad72` |
| Commit title and date | "Release all crates", 2026-06-11 |
| Crate versions | tokio-xmpp 6.0.0, xmpp-parsers 0.23.0, xmpp 0.7.0 |
| Imported | 2026-12-07, with `git subtree add --squash` |

Upstream did not tag this release, so the commit is the reference. Update this table whenever a newer upstream version is merged in.

## Skylar changes

Every change Skylar makes to upstream files is listed here, so it can be checked and carried forward on each update.

| Path | Change | Why |
|---|---|---|
| `Cargo.toml` | Added `skylar-xmpp-core` to the workspace `members` | Builds Skylar's crate with the rest of the workspace |
| `skylar-xmpp-core/` | New crate (not upstream) | Skylar's XMPP client logic, shared by the desktop, Android and iOS apps |
| `SKYLAR_UPSTREAM.md` | New file (not upstream) | This record |
| `sasl/src/common/mod.rs` | Added `Secret::OAuth2Token`, `Secret::oauth2_token` and `Credentials::with_oauth2_token` | Lets a device log in with its own revocable ejabberd OAuth token instead of the account password |
| `sasl/src/client/mod.rs` | Added `MechanismError::XOAuth2RequiresUsername` and `XOAuth2RequiresToken` | Errors for the new X-OAUTH2 mechanism |
| `sasl/src/client/mechanisms/mod.rs` | Declared and exported `XOAuth2` | Exposes the new mechanism like the others |
| `sasl/src/client/mechanisms/x_oauth2.rs` | New file: client X-OAUTH2 mechanism (`\0 username \0 token`) with unit tests | Token login against ejabberd |
| `parsers/src/sasl.rs` | Added `Mechanism::XOAuth2` (`X-OAUTH2`) and a parse/serialise test | tokio-xmpp sends `<auth mechanism='X-OAUTH2'>` through this enum |
| `tokio-xmpp/src/client/login.rs` | `auth`: with a token secret, tries only X-OAUTH2; otherwise the upstream order (SCRAM-SHA-256, SCRAM-SHA-1, PLAIN, ANONYMOUS). Mechanisms that cannot use the credentials are skipped instead of `unwrap()`-panicking. `client_auth` takes a `Secret` instead of a password and no longer panics on a JID without a local part | Never send a token through PLAIN/SCRAM; a non-password secret used to panic |
| `tokio-xmpp/src/stanzastream/mod.rs` | Added `StanzaStream::new_c2s_with_secret`; `new_c2s` delegates to it | Carries a token through reconnects |
| `tokio-xmpp/src/client/mod.rs` | Added `Client::new_with_connector_and_secret`, `new_starttls_with_token`, `new_plaintext_with_token`; `new_with_connector` delegates | Public way to build a token-authenticated `Client`; password constructors unchanged |
| `tokio-xmpp/src/lib.rs` | `pub use sasl;` | Callers can name `sasl::common::Secret`/`Credentials` without their own `sasl` dependency |
| `tokio-xmpp/tests/x_oauth2.rs` | New file: offline mechanism-selection tests and ignored live tests against the dev server | Proves token-only X-OAUTH2, unchanged password order, no panics, and a real login |
| `tokio-xmpp/src/stanzastream/worker.rs` | `WorkerEvent::ReconnectAborted` (the connector dropped its slot) ends the stream (`break`) instead of `panic!` | `skylar-xmpp-core` drives `StanzaStream::new` with its own connector, which gives up when the password or token is rejected (upstream issue #163) or when the session closes during a reconnect wait. Upstream panicked there, which kills the app under `panic = "abort"` |
| `tokio-xmpp/src/stanzastream/tests.rs` | Added `aborted_reconnect_ends_the_stream` | Regression test for the change above |
| `tokio-xmpp/src/xmlstream/xmpp.rs` | `XmppStreamElement` gained `CsiActive(csi::Active)` and `CsiInactive(csi::Inactive)` | XEP-0352 client state indication is a nonza, which the stanza stream could not send |
| `tokio-xmpp/src/stanzastream/queue.rs` | `QueueEntry::stanza` is now an `Outgoing` enum (`Stanza` or `Nonza`); added `QueueEntry::nonza` | Lets the transmit queue carry the CSI nonzas in order with stanzas |
| `tokio-xmpp/src/stanzastream/connected.rs` | `poll_writes_inner` sends either kind; nonzas are marked sent but never enter the stream-management queue | Nonzas are not counted by XEP-0198, so counting them would ack the wrong stanzas |
| `tokio-xmpp/src/stanzastream/mod.rs` | Added `StanzaStream::send_client_state(active)` | Public way to send `<active/>` / `<inactive/>` (used by `skylar-xmpp-core`'s `set_client_active`) |
| `tokio-xmpp/src/stanzastream/tests.rs` | Added `client_state_nonzas_are_sent_but_not_counted` | Regression test: nonzas go out in order and `<a h='1'/>` acks the message, not a nonza |
| `parsers/src/sm.rs` | `Failed::h` is an optional attribute (`attribute(default)`) instead of a required one; added the `failed_without_h` test | XEP-0198 makes `h` optional on `<failed/>`, and ejabberd leaves it out when the session to resume is gone (after a server restart). Upstream rejected that `<failed/>` as an invalid nonza and dropped the connection, so the client retried the same resumption forever and never came back online (found by the fault tests, scenario c) |
| `tokio-xmpp/src/stanzastream/connected.rs` | A `<stream:error/>` received on an established stream disconnects (keeping the stream management state) with the error attached, instead of being answered with an `unsupported-stanza-type` stream error of our own | Upstream treated a received stream error as an unknown element, so the reason (e.g. `<conflict/>`) was lost |
| `tokio-xmpp/src/stanzastream/mod.rs` | Added `StreamEvent::Error(StreamError)` | Tells the frontend why the server ended the stream, before `Suspended`; `skylar-xmpp-core` stops on `<conflict/>` (another session took our resource) instead of taking it back forever |
| `tokio-xmpp/src/stanzastream/worker.rs` | On a disconnect caused by a received stream error (established stream or negotiation), sends `StreamEvent::Error` before `Suspended` and the reconnect | As above |
| `tokio-xmpp/src/client/worker.rs` | Ignores `StreamEvent::Error` (the `Client` API is unchanged) | The new variant must be matched |
| `tokio-xmpp/src/stanzastream/tests.rs` | Added `received_stream_error_is_reported_before_the_disconnect` | Regression test for the three changes above |

Upstream files are otherwise unchanged. Keep edits to existing crates small and self-contained, so later upstream merges stay easy and fixes can be offered back to xmpp-rs.

## Seeing what changed

From the root of the SkylarDesktop repository:

```bash
# Skylar's changes since the import (both upstream-file edits and new files):
git diff $(git log -1 --format=%H --grep='git-subtree-split: 1710a6f99edd18cd926a2dc5d14ec532a2a6ad72') -- rust/xmpp-rs

# What upstream changed since our base (needs the upstream remote):
git fetch https://gitlab.com/xmpp-rs/xmpp-rs.git main
git log --oneline 1710a6f99edd18cd926a2dc5d14ec532a2a6ad72..FETCH_HEAD
```

## Taking a newer upstream version

1. Pick the upstream commit (usually a "Release all crates" commit) and read the ChangeLogs of tokio-xmpp and parsers for breaking changes.
2. Merge it in as one squashed commit, kept separate from any Skylar change:
   ```bash
   git subtree pull --prefix=rust/xmpp-rs --squash https://gitlab.com/xmpp-rs/xmpp-rs.git <commit>
   ```
3. Resolve conflicts in the files listed under "Skylar changes", update the "Upstream base" table, and commit that separately.
4. Adapt `skylar-xmpp-core`, then follow "Updating the XMPP library" in the repository's `CLAUDE.md` (bindings, Dart side, dev-server tests, Windows and Linux builds).

## Licence

Upstream xmpp-rs is MPL-2.0 (see `LICENSE`). MPL-2.0 is file-level copyleft: the source of any upstream file Skylar modifies and ships must be made available. Files Skylar adds, such as `skylar-xmpp-core/`, are not upstream files.
