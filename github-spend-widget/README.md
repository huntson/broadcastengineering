# GitHub Spend widget

Native macOS desktop widget (WidgetKit) showing a month's usage-based GitHub charges:
the month, the net total, and one row per product (Actions, Copilot, Git LFS…). Small,
medium and large sizes: small and medium list the top three products, large lists them
all. Medium and large have ‹ › arrows to step back through earlier months, up to 23;
every GitHub Spend widget shows the month the arrows last picked.

The total is what GitHub bills after discounts: the sum of each usage line's
`netAmount`. Lines that net to zero are left out, and a month with nothing billed shows
`No metered usage`.

## Parts

| Path | What it is |
|---|---|
| `App/`, `Widget/`, `Shared/`, `project.yml` | Xcode project (XcodeGen). Edit `project.yml`, not the `.xcodeproj`, then `xcodegen generate` |
| `Config.xcconfig`, `Local.xcconfig.example` | Signing settings. Your team ID and bundle ID prefix go in `Local.xcconfig` (git-ignored) |
| `install.sh` | Builds the app and installs it in `/Applications` |
| `/Applications/GitHubSpend.app` | Container app, `<prefix>.githubspend`. Embeds the widget, `SpendWidget.appex` (`<prefix>.githubspend.widget`) |
| `~/Library/Group Containers/<team ID>.<prefix>.githubspend/` | App group shared by the app and the widget: `settings.json` (username and token), `month.json` (how many months back to show), `Snapshots/YYYY-MM.json` (last numbers fetched for each month) |

## Requirements

- macOS 14 or later.
- Xcode, and an Apple Development signing identity (any Apple ID signed into Xcode,
  under Settings > Accounts, can create one).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) is optional: when it's installed,
  `install.sh` regenerates the project from `project.yml` first.

## Install

```
cp Local.xcconfig.example Local.xcconfig   # then set DEVELOPMENT_TEAM and GITHUBSPEND_BUNDLE_ID_PREFIX
./install.sh
```

The first install opens the app's setup window: enter your GitHub username and a token
(next section), then Save. Then add the widget: right-click the desktop, Edit Widgets,
search "GitHub Spend". To update, run `./install.sh` again; the token and settings stay.

## Token

Create a **fine-grained personal access token** with one account permission, **Plan:
Read-only**, and nothing else: GitHub → Settings → Developer settings → Personal access
tokens → Fine-grained tokens.

The token is stored as plain JSON in the app group's `settings.json`, not in the
Keychain. To replace it, delete `settings.json` and open the app; the setup window only
appears when no token is saved:

```
rm ~/"Library/Group Containers/<team ID>.<prefix>.githubspend/settings.json"
open /Applications/GitHubSpend.app
```

## How it works

The widget calls GitHub itself; the app doesn't need to be running.

```
GET https://api.github.com/users/{username}/settings/billing/usage?year=YYYY&month=M
Authorization: Bearer <token>
Accept: application/vnd.github+json
X-GitHub-Api-Version: 2022-11-28
```

Each timeline asks WidgetKit for a reload an hour later, and WidgetKit decides when it
actually runs. Once a token is saved, opening the app shows no window: it reloads the
widget and quits, so it doubles as a manual refresh.

**Offline.** Every successful fetch is saved to `Snapshots/YYYY-MM.json`. When GitHub
sends no answer at all (offline, DNS failure, timeout, blocked connection), the widget
shows that month's saved numbers instead of an error, with nothing marking them as old.
The next refresh that reaches GitHub replaces them. An error shows only when nothing is
saved for that month, or when GitHub answers with one:

| Message | Meaning |
|---|---|
| `Open GitHub Spend to add your token` | No username or token saved |
| `Token needs Plan: read` | GitHub returned 403 or 404 (it answers 404 when the token can't read billing) |
| `GitHub returned N` | Any other non-200, e.g. 401 for an expired or revoked token |
| Anything else | macOS's network error text when nothing is saved for that month, or a JSON error |

Saves and offline fallbacks are logged:

```
log show --last 1d --predicate 'subsystem == "<prefix>.githubspend"'
```

## Uninstall

Remove the widget from the desktop first (right-click it, Remove Widget). Then:

```
rm -rf /Applications/GitHubSpend.app
rm -rf ~/"Library/Group Containers/<team ID>.<prefix>.githubspend"   # token and saved numbers
```
