# Changelog — ai-usage-widget

All notable changes to the AI Usage macOS desktop widget and its collector.
Versions follow [semver](https://semver.org); see `../VERSIONING.md`.

## 0.1.0 — 2026-12-08

Initial tracked release.

### Added
- WidgetKit desktop widget (small, medium, large) showing Claude, Codex and Gemini
  (Antigravity) plan usage for every account a Mac has logged into, with reset countdowns,
  OLD tags on stale readings, whole-page paging and 7-day sparklines on large.
- Collector LaunchAgent that reads local CLI logins (read-only), keeps logged-out accounts
  updating from its own vault, merges other Macs' readings, and serves `usage.json` on loopback.
- Settings app: peer Macs, shared key, renames, hiding, poll interval, MQTT phone feed.
- ↻ refresh button in the widget header; a refresh never re-polls an account read in the
  last 2 minutes or one waiting out a 429, so repeated taps cost no extra API calls.
- Optional MQTT → Home Assistant feed with discovery; topic prefix set by `mqtt_prefix`.
- Signing values (team ID, bundle ID prefix) come from a git-ignored `Local.xcconfig`.
