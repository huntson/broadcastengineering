# Changelog — github-spend-widget

All notable changes to the GitHub Spend macOS desktop widget.
Versions follow [semver](https://semver.org); see `../VERSIONING.md`.

## 0.1.0 — 2026-12-11

Initial tracked release.

### Added
- WidgetKit desktop widget (small, medium, large) showing a month's usage-based GitHub
  charges: the net total and one row per product. Medium and large have ‹ › arrows to
  step back up to 23 months.
- While GitHub can't be reached (offline, DNS, timeout), the widget keeps showing the
  last numbers it saved for that month instead of the network error.
- Signing values (team ID, bundle ID prefix), and the app group built from them, come
  from a git-ignored `Local.xcconfig`.
