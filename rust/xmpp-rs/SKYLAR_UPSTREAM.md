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
