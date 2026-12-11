#!/bin/bash
# Builds GitHub Spend and installs it in /Applications. Needs Xcode, an Apple
# Development signing identity and Local.xcconfig (copy Local.xcconfig.example).
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
APP=/Applications/GitHubSpend.app
BUILD=/tmp/gsw-build
XC=/Applications/Xcode.app/Contents/Developer
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

[ -d "$XC" ] || { echo "Needs Xcode in /Applications."; exit 1; }
if [ ! -f "$SRC/Local.xcconfig" ]; then
  echo "Needs Local.xcconfig: copy Local.xcconfig.example to Local.xcconfig and set"
  echo "DEVELOPMENT_TEAM and GITHUBSPEND_BUNDLE_ID_PREFIX."
  exit 1
fi
IDS=$(security find-identity -v -p codesigning 2>/dev/null || true)
if [[ "$IDS" != *"Apple Development"* ]]; then
  echo "Needs an Apple Development signing identity: sign in under Xcode > Settings > Accounts."
  exit 1
fi

export DEVELOPER_DIR="$XC"
if command -v xcodegen >/dev/null; then (cd "$SRC" && xcodegen generate --quiet); fi
rm -rf "$BUILD"
xcodebuild -project "$SRC/GitHubSpend.xcodeproj" -target GitHubSpend -configuration Release \
  SYMROOT="$BUILD" OBJROOT="$BUILD" build -quiet

FIRST=1
[ -d "$APP" ] && FIRST=0
pkill -x GitHubSpend 2>/dev/null || true
rm -rf "$APP"
ditto "$BUILD/Release/GitHubSpend.app" "$APP"
# Keep only the /Applications copy registered, or macOS may run the widget from the
# build folder. Order matters: unregistering any copy also drops the widget's App
# Intents (the month arrows) until the copy that stays is registered again.
"$LSREG" -u "$BUILD/Release/GitHubSpend.app" 2>/dev/null || true
rm -rf "$BUILD"
"$LSREG" -f "$APP"
pkill -f "SpendWidget.appex" 2>/dev/null || true   # drop a widget process running old code
open "$APP"   # first run: token setup; after that it reloads the widget and quits
if [ $FIRST = 1 ]; then
  echo "Installed. Save your GitHub username and token in the window that opened, then add"
  echo "the widget: right-click the desktop, Edit Widgets, search GitHub Spend."
else
  echo "Updated."
fi
