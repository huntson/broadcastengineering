# Repo instructions for Claude

## This repo

**broadcastengineering** — a monorepo of 6 subprojects: `ai-usage-widget`, `check-smb-sharemount`,
`github-spend-widget`, `gv-surface-datetime-fix`, `k-frame backup-restore`, `k-frame status`.
Mix of shell and PowerShell scripts and two macOS desktop widgets.

`fs-emu` used to live here. It moved to the `broadcastglue` monorepo when it
became a licensed customer product; the `fs-emu/v0.2.0` tag remains as
history. Work on it there, not here.

`k-frame-quartz-bridge` was removed 2026-12-08: it is superseded by
`broadcastglue/k-frame-quartz-aux-control`, its licensed successor. Its tags
(`k-frame-quartz-bridge/v*`, the older `k-frame-quartz-bridge-v*`, `v1.0.1`…`v1.0.23`,
`-latest`) and GitHub Releases (the free v1.0.x EXEs) remain as history.

**Mode:** monorepo. Each subproject has its own `VERSION` file and its own
tag namespace (`<subproject>/vX.Y.Z`). Note `k-frame status` and `k-frame backup-restore` have a space
in their directory names; `release.sh` slugs it to `k-frame-status` for tags
(git refs can't contain spaces).

**Release command** (run before ending a session that made commits):
```sh
scripts/release.sh <subproject>     # for EACH subproject you touched
```

The script is idempotent — silent no-op when nothing releasable.

## Commit format — REQUIRED (enforced by .githooks/commit-msg)

```
<subproject>: <type>[(scope)][!]: <description>
```

Or, for repo-wide changes:
```
<type>[(scope)][!]: <description>
```

Valid types: `feat` `fix` `perf` `refactor` `docs` `chore` `test` `build`
`ci` `style` `revert`. Append `!` or include `BREAKING CHANGE: ...` in the
body for breaking changes.

**Choose the type accurately.** `scripts/release.sh` parses the type to
decide the version bump:

| Type | Bump (stable ≥1.0) | Bump (pre-stable 0.x) |
|---|---|---|
| `feat`                   | MINOR | MINOR |
| `fix`, `perf`            | PATCH | PATCH |
| `!` / `BREAKING CHANGE:` | MAJOR | MINOR |
| everything else          | none  | none  |

## Tag format

`<slug>/vMAJOR.MINOR.PATCH`, where slug is the subproject directory
name lowercased with spaces replaced by `-`.

## Full protocol

See `VERSIONING.md`.

## First-time setup in a fresh clone

```sh
scripts/install-hooks.sh
```

This sets `core.hooksPath=.githooks` so the commit-msg hook is active.
