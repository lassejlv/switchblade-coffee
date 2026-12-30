#!/bin/bash
# Installs the Coffee plugin into Switchblade and the Coffee helper into ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

LABEL="dev.switchblade-coffee.helper"
APP="$HOME/Applications/Coffee.app"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
SWITCHBLADE="${SWITCHBLADE:-/Applications/Switchblade.app/Contents/MacOS/switchblade}"

[ "$(uname -s)" = Darwin ] || { echo "Coffee needs macOS." >&2; exit 1; }
[ -x "$SWITCHBLADE" ] || { echo "Switchblade isn't in /Applications. Set SWITCHBLADE to its executable." >&2; exit 1; }
xcrun --find swiftc >/dev/null 2>&1 || { echo "Install Apple's command line tools first: xcode-select --install" >&2; exit 1; }
if [ -e "$APP" ] && [ "$(defaults read "$APP/Contents/Info" CFBundleIdentifier 2>/dev/null)" != "$LABEL" ]; then
  echo "$APP is a different app, so nothing was installed." >&2
  exit 1
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
echo "Building the Coffee helper…"
mkdir -p "$STAGE/Coffee.app/Contents/MacOS"
cp helper/Info.plist "$STAGE/Coffee.app/Contents/"
xcrun swiftc -swift-version 5 -O -parse-as-library -target "$(uname -m)-apple-macos15.0" helper/*.swift \
  -o "$STAGE/Coffee.app/Contents/MacOS/Coffee"
codesign --force --sign - "$STAGE/Coffee.app" 2>/dev/null

"$SWITCHBLADE" ext install plugin "$@"

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
pkill -f "^$APP/Contents/MacOS/Coffee" 2>/dev/null || true
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$APP"
mv "$STAGE/Coffee.app" "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"

rm -f "$AGENT"
plutil -create xml1 "$AGENT"
plutil -insert Label -string "$LABEL" "$AGENT"
plutil -insert ProgramArguments -array "$AGENT"
plutil -insert ProgramArguments.0 -string "$APP/Contents/MacOS/Coffee" "$AGENT"
plutil -insert RunAtLoad -bool true "$AGENT"
plutil -insert KeepAlive -dictionary "$AGENT"
plutil -insert KeepAlive.SuccessfulExit -bool false "$AGENT"
plutil -insert ProcessType -string Interactive "$AGENT"
for attempt in 1 2 3 4 5; do
  launchctl bootstrap "gui/$UID" "$AGENT" 2>/dev/null && break
  [ "$attempt" = 5 ] && { echo "macOS didn't start the helper. Open $APP yourself." >&2; exit 1; }
  sleep 1
done

for _ in 1 2 3 4 5 6 7 8 9 10; do
  if curl -fs -m 2 -H 'X-Coffee: 1' http://127.0.0.1:47391/status >/dev/null; then
    echo "Coffee is running. Open Switchblade and search for Caffeinate."
    exit 0
  fi
  sleep 0.5
done
echo "Coffee is installed but isn't answering. Check that nothing else uses port 47391." >&2
exit 1
