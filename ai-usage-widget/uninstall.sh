#!/bin/bash
# Removes the collector LaunchAgent and the app. Pass --purge to also delete stored
# logins, history and config. Remove the widget from the desktop first.
UID_=$(id -u)
launchctl bootout "gui/$UID_/com.user.ai-usage-collector" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/com.user.ai-usage-collector.plist"
rm -rf /Applications/AIUsage.app
[ "${1:-}" = "--purge" ] && rm -rf "$HOME/Library/Application Support/AIUsage"
echo "Uninstalled."
