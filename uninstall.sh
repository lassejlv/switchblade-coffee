#!/bin/bash
# Removes Coffee. Pass --purge to delete your schedules and settings too.
set -euo pipefail

LABEL="dev.switchblade-coffee.helper"
APP="$HOME/Applications/Coffee.app"
SWITCHBLADE="${SWITCHBLADE:-/Applications/Switchblade.app/Contents/MacOS/switchblade}"

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
pkill -f "^$APP/Contents/MacOS/Coffee" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
if [ "$(defaults read "$APP/Contents/Info" CFBundleIdentifier 2>/dev/null)" = "$LABEL" ]; then
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" || true
  rm -rf "$APP"
fi
[ ! -x "$SWITCHBLADE" ] || "$SWITCHBLADE" ext remove coffee || true
if [ "${1:-}" = --purge ]; then rm -rf "$HOME/Library/Application Support/Switchblade Coffee"; fi
echo "Coffee is removed."
