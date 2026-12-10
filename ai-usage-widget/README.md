# AI Usage widget

Native macOS desktop widget (WidgetKit) showing Claude (5h / weekly; per-model
sub-limits are left out), Codex (weekly, 5h when present) and Gemini via Antigravity
(5h / weekly, Gemini model group) plan usage for every account a Mac has logged into,
with reset countdowns and, on large, a 7-day sparkline per limit. Small, medium and
large sizes. When not every account fits, ‹ › arrows in the header flip a whole page
at a time, so no account shows on two pages; the page is shared by every widget of the
same size. A tap swaps the page without WidgetKit's default fade. Each reload (every
~5 min, and after a tap) renders two moments: now, and 15 minutes on, when every
reading it holds has turned OLD. Keep it that short: a 2-hour, 24-entry timeline took
up to 37 s on a busy Mac and twice in a row ran past WidgetKit's 45 s limit, after
which macOS stopped reloading the widget for an hour and it marked signed-in accounts
OLD. Small always shows exactly two accounts per page, each in full: the name shrinks
to fit instead of being cut, each bar has its own reset countdown, and a line under
the bars gives plan · other Mac · Codex credits. Every bar always shows its reported
reset: the time left, or how long ago it passed ("8h ago") when the reading predates
it. A reading over 15 minutes old gets an amber OLD tag beside its reset times (on
small, under them at the end of the plan line); its age isn't shown. The widget's own
copy counts: if its reloads stop, its readings turn OLD 15 minutes after the last one.
On medium and large, a page with an OLD tag keeps that slot on every row, so the
columns line up. A page too crowded for full size steps its text down 1-2 pt
(`ViewThatFits`, `Metrics.tighter`); small uses a 10 pt margin instead of the
system's ~16. Each account carries an orange CLAUDE, violet CODEX or blue GEMINI
badge (CL / CX / GM on small). Accounts read from another Mac carry a blue network
tag with that Mac's name. Edit the widget to show one account instead of all.

Percentages are the share of each limit already used.

## Parts

| Path | What it is |
|---|---|
| `collector/aiusage.py` | Collector. Installed to `~/Library/Application Support/AIUsage/` and run by LaunchAgent `com.user.ai-usage-collector` |
| `collector/lib/` | Optional phone feed (`mqttpub.py` + vendored paho-mqtt), installed beside it as `lib/`. See "Phone (MQTT → Home Assistant)" |
| `App/`, `Widget/`, `Shared/`, `project.yml` | Xcode project (XcodeGen). Edit `project.yml`, not the `.xcodeproj`, then `xcodegen generate` |
| `Config.xcconfig`, `Local.xcconfig.example` | Signing settings. Your team ID and bundle ID prefix go in `Local.xcconfig` (git-ignored) |
| `/Applications/AIUsage.app` | Container app, `<prefix>.aiusage`. Embeds `UsageWidget.appex`, `<prefix>.aiusage.widget` |
| `dist/AIUsage.app` | Last build (git-ignored), for your Macs without Xcode or the signing identity |

The widget is sandboxed, so it can't read the keychain or `~/.codex`. It reads the
collector over loopback, `http://127.0.0.1:8790/usage.json`, which needs no key.
Opening the app shows its settings window and reloads the widget.

## Requirements

- macOS 14 or later.
- The collector runs on `/usr/bin/python3` (Xcode Command Line Tools). No packages to
  install; MQTT support is vendored.
- To build the app: Xcode, an Apple Development signing identity (any Apple ID signed
  into Xcode, under Settings > Accounts, can create one), and `Local.xcconfig`.
  [XcodeGen](https://github.com/yonaskolb/XcodeGen) is optional: when it's installed,
  `install.sh` regenerates the project from `project.yml` first.

## Install (each Mac)

```
cp Local.xcconfig.example Local.xcconfig   # then set DEVELOPMENT_TEAM and AIUSAGE_BUNDLE_ID_PREFIX
./install.sh
```

The script installs and starts the collector. With Xcode, the signing identity and
`Local.xcconfig` it also builds the app (output in `/tmp/aiu-build`, copied to
`dist/`); otherwise it installs `dist/AIUsage.app`. It then installs to
`/Applications`. On a first install it opens the app; on a reinstall it quits any
running copy and reloads the widget in the background, leaving settings closed. Add the
widget: right-click the desktop, Edit Widgets, search "AI Usage".

Keep the same bundle ID prefix once the widget is installed: a new prefix installs as a
different app, and the widget has to be added to the desktop again.

Remove with `./uninstall.sh` (add `--purge` to also delete stored logins, history
and config). Remove the widget from the desktop first.

## How accounts are tracked

- Every cycle (default 180 s), the collector reads the live Claude Code login
  (keychain `Claude Code-credentials*`) and every Codex `auth.json` in
  `codex_homes`. It only ever reads these; it never refreshes or writes them.
  Claude logins live in `~/.claude` and in every Claude account set up in T3 Code
  (each one's folder, e.g. `~/.claude-bg`), plus any other `~/.claude-*` folder.
  When one has expired because nothing used it for hours, the collector starts
  Claude Code for that account the way T3 Code's own check does: no prompt is sent,
  so it uses none of the plan, and Claude Code renews and saves the login itself.
  Gemini: the Antigravity sign-in file (`gemini_tokens` globs; T3 Code's profile by default) is read
  and its `retrieveUserQuotaSummary` quota shown. Its token lasts an hour. When an account
  hasn't been used for that long, the collector copies the file into a scratch folder,
  has Antigravity renew the copy (it opens a session there, with no prompt), reads the
  new token and deletes the folder. The real file, T3 Code's profile and its chats are
  never touched, and the real sign-in keeps working (Google doesn't rotate it).
- Codex: Codex renews its own login whenever it runs; the token lasts about 10 days.
  The collector doesn't renew it, because OpenAI rotates the login on every renewal and a
  copy renewed elsewhere would sign Codex out. A card for a Codex account unused that long
  shows OLD until Codex runs once.
- It copies each login it sees into `vault/` (0600). After `/login` or
  `codex login` switches to another account, the old account's copy belongs to the
  collector, which refreshes it so that account's usage keeps updating.
- A vault copy whose refresh token matches a live login is never refreshed. A
  refresh the server rejects is never retried; the card says "login revoked" until
  you log into that account again.
- When an endpoint answers 429, the collector waits out `Retry-After` and doubles
  the wait on each repeat 429, up to 1 h. The card keeps its last reading
  (marked old) instead of showing an error.
- If a live Codex login has expired (the CLI hasn't run for hours), or a Claude
  login couldn't be renewed (tried again every 30 min), the card keeps its last
  numbers, marked as old, until you run that CLI once.
- An account logged in in more than one place (`~/.claude` and a `CLAUDE_CONFIG_DIR`,
  or two Codex homes) is read with its freshest login, so a place left idle doesn't
  mark it old while another is in use.
- The ↻ in the widget's header asks the collector to check now and redraws the widget
  when it's done. Tapping it again and again costs no extra API calls: a check it
  starts skips any account read in the last 2 minutes and any account waiting out a
  429, so those taps just redraw from the latest numbers. Accounts from another Mac
  show that Mac's latest reading.

Tokens go only to the service that issued them. Other Macs and the phone feed get
usage numbers, account names and plans, never tokens. The usage endpoints are the ones
the official CLIs use, not a documented public API, so a provider change can break a card.

## Settings (the AI Usage app)

Open AI Usage from Applications. Everything is set there; nothing needs editing by
hand.

- **This Mac**: its name and IP address (the IP is what other Macs enter), whether
  other Macs may show this Mac's accounts, an optional shared key, and how often to
  check usage.
- **Other Macs**: type another Mac's IP address or name and press Add. Each entry
  shows a green dot with that Mac's name and account count, or a red dot with the
  reason (wrong address/firewall, collector not running there, key mismatch or
  sharing off there). Remove drops it.
- **Accounts**: type over an account to rename it on the widget (Return saves);
  the switch hides or shows it.

Sharing is on by default: anything on your network that can reach port 8790 can read
this Mac's account names, plans and usage (never tokens). Turn sharing off, or set a
shared key on every Mac, under This Mac.

Accounts that come from another Mac show a blue network tag with that Mac's name.
For each account, the newest reading wins. The other Mac needs AI Usage installed
with sharing on, and its firewall may ask once whether to allow incoming
connections for python3.

The app is sandboxed. It changes settings through the collector's loopback-only
`/config` endpoint, which saves them to
`~/Library/Application Support/AIUsage/config.json` and applies them at once.
`/config` isn't reachable from other Macs.

Logs: `collector.log`. History: `history.sqlite` (`samples` table). Endpoints the
collector uses: `api.anthropic.com/api/oauth/usage` + `/profile`,
`chatgpt.com/backend-api/wham/usage`,
`(daily-)cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary`; token
refresh at `platform.claude.com/v1/oauth/token` and `auth.openai.com/oauth/token`.

## Phone (MQTT → Home Assistant)

This is optional. The collector can send every account the widget shows, other Macs'
included, to an MQTT broker with Home Assistant discovery, so Home Assistant turns
them into sensors you can see in its phone app.

- Set it up in the app's **Phone (MQTT → Home Assistant)** section, then press Save:
  - the broker URL (`mqtt://`, `mqtts://`, `ws://` or `wss://`);
  - this Mac's MQTT login. The username also names this Mac's topics, so give each
    Mac its own;
  - for a `wss://` broker behind Cloudflare Access, the service token's client ID and
    secret.

  The status line then shows "Connected", or the broker's error.
- Every account the widget shows is sent, the other Macs' accounts included. Turn it on
  for **one Mac only**: two Macs sharing the same accounts would put each account in
  Home Assistant twice. While the sending Mac sleeps, every account on the phone
  freezes at its last reading and shows its age. Tokens never leave the Mac.
- Topics, all retained:
  - `<prefix>/<login>/status` is `online` or `offline`. `offline` is the Last Will, so it
    flips when the Mac sleeps or the collector stops; the account numbers stay up with
    their age.
  - `<prefix>/<login>/aiusage/<provider>_<hash>/state` holds each account's numbers.
  - Home Assistant discovery configs go under `homeassistant/+/<login>/…`.

  `<prefix>` is `mqtt_prefix` in `config.json` (default `aiusage`; set it by hand,
  then restart the collector or save in the app). It also starts every Home Assistant
  unique_id, so changing it later creates new entities.
- Entity ids are fixed, whatever the account is named:
  `sensor.ai_<provider>_<hash>_{5h,week}_{used,resets}`, `_plan`, `_updated`, `_error`,
  `_credits` (Codex only), plus `binary_sensor.ai_collector_<login>_online`. Each
  account is a device named "<account> (Claude|Codex|Gemini)", made by Anthropic,
  OpenAI or Google. A sensor an account no longer gets is cleared from Home Assistant
  on the next publish.
- Hiding an account, or it dropping out of the widget's view (e.g. its Mac is removed under
  Other Macs), clears its topics, so Home Assistant drops it. The list of what was sent is
  kept in `mqtt-published.json`.
- The code is `collector/lib/mqttpub.py`, with paho-mqtt 2.1.0 vendored in `collector/lib/paho`
  (PyPI wheel; EPL-2.0 or EDL-1.0 (BSD-3-Clause), license in the dist-info folder). The
  collector runs `/usr/bin/python3 -I`, which ignores site-packages, so `lib/` is added to
  `sys.path` explicitly. Without `lib/`, the widget keeps working and the app says to
  rerun install.sh.
- `config.json` is written 0600, because it holds the MQTT password and the shared key.

## Verify

```
pluginkit -mAvvv -i <prefix>.aiusage.widget
```

```
curl -s http://127.0.0.1:8790/usage.json | head -c 400
```
