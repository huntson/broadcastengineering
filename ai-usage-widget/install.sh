#!/bin/bash
# Installs the collector LaunchAgent and the AI Usage widget app on this Mac.
# Builds the app when Xcode, an Apple Development signing identity and Local.xcconfig
# are present; otherwise installs the copy in dist/ that the last build left there.
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
BASE="$HOME/Library/Application Support/AIUsage"
LA="$HOME/Library/LaunchAgents"
PLIST="$LA/com.user.ai-usage-collector.plist"
PY=/usr/bin/python3
BUILD=/tmp/aiu-build
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
UID_=$(id -u)
[ -x "$PY" ] || { echo "Needs Xcode Command Line Tools: xcode-select --install"; exit 1; }

# --- collector
mkdir -p "$BASE" "$LA"
install -m 755 "$SRC/collector/aiusage.py" "$BASE/aiusage.py"
# lib/: the MQTT phone feed (mqttpub.py + vendored paho-mqtt). Replaced whole.
rm -rf "$BASE/lib"
ditto "$SRC/collector/lib" "$BASE/lib"
find "$BASE/lib" -name __pycache__ -prune -exec rm -rf {} +
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.user.ai-usage-collector</string>
<key>ProgramArguments</key><array><string>$PY</string><string>-I</string><string>$BASE/aiusage.py</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ThrottleInterval</key><integer>30</integer>
<key>StandardOutPath</key><string>$BASE/collector.log</string>
<key>StandardErrorPath</key><string>$BASE/collector.log</string>
</dict></plist>
EOF
launchctl bootout "gui/$UID_/com.user.ai-usage-collector" 2>/dev/null || true
for try in 1 2 3 4 5; do
  launchctl bootstrap "gui/$UID_" "$PLIST" 2>/dev/null && break
  [ $try = 5 ] && { echo "launchctl bootstrap failed"; exit 1; }
  sleep 1
done

# --- widget app
XC=/Applications/Xcode.app/Contents/Developer
IDS=$(security find-identity -v -p codesigning 2>/dev/null || true)
if [ -d "$XC" ] && [[ "$IDS" == *"Apple Development"* ]] && [ -f "$SRC/Local.xcconfig" ]; then
  export DEVELOPER_DIR="$XC"
  command -v xcodegen >/dev/null && (cd "$SRC" && xcodegen generate --quiet)
  xcodebuild -project "$SRC/AIUsage.xcodeproj" -target AIUsage -configuration Release \
    SYMROOT="$BUILD" OBJROOT="$BUILD" build -quiet
  rm -rf "$SRC/dist/AIUsage.app"
  mkdir -p "$SRC/dist"
  ditto "$BUILD/Release/AIUsage.app" "$SRC/dist/AIUsage.app"
  # Don't leave the build product registered: macOS would run the widget from it.
  "$LSREG" -u "$BUILD/Release/AIUsage.app" 2>/dev/null || true
  rm -rf "$BUILD/Release/AIUsage.app"
fi
if [ ! -d "$SRC/dist/AIUsage.app" ]; then
  echo "Can't build the app: it needs Xcode, an Apple Development signing identity and"
  echo "Local.xcconfig (copy Local.xcconfig.example and set your team ID). The collector is"
  echo "installed and running; rerun ./install.sh once those are in place."
  exit 1
fi
for i in $(seq 1 30); do
  curl -sf -o /dev/null http://127.0.0.1:8790/usage.json && break
  sleep 1
done
FIRST=1
[ -d /Applications/AIUsage.app ] && FIRST=0
pkill -x AIUsage 2>/dev/null && sleep 1   # a running copy would swallow the launch below
rm -rf /Applications/AIUsage.app
ditto "$SRC/dist/AIUsage.app" /Applications/AIUsage.app
xattr -dr com.apple.quarantine /Applications/AIUsage.app 2>/dev/null || true
# Keep only the /Applications copy registered: a registered dist/ copy goes stale when
# this folder moves, and macOS then can't draw the widget.
"$LSREG" -u "$SRC/dist/AIUsage.app" 2>/dev/null || true
"$LSREG" -f /Applications/AIUsage.app
pkill -f "UsageWidget.appex" 2>/dev/null || true   # drop a widget process running old code
if [ $FIRST = 1 ]; then
  open /Applications/AIUsage.app
  echo "Installed. Add it: right-click the desktop, Edit Widgets, search AI Usage."
else
  # Reinstall: reload the widget in the background; settings stay closed.
  open -g -j /Applications/AIUsage.app --args --reload-only
  echo "Updated. Open AI Usage from Applications for settings."
fi
