#!/bin/bash
# Builds build/EdgeToEdge.app with the Command Line Tools (no Xcode project needed) and
# installs it to /Applications.
set -euo pipefail
cd "$(dirname "$0")"

APP=build/EdgeToEdge.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Resources/Info.plist "$APP/Contents/Info.plist"

xcrun swiftc -O -swift-version 5 \
  -target arm64-apple-macos15.0 \
  -sdk "$(xcrun --show-sdk-path)" \
  Sources/*.swift \
  -o "$APP/Contents/MacOS/EdgeToEdge"

# Sign with an Apple Development certificate if one exists, so macOS keeps the Photos and
# Automation permissions across rebuilds. Otherwise sign ad hoc (permissions may be asked again).
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
xattr -cr "$APP" # codesign refuses bundles carrying Finder/provenance attributes
codesign --force --sign "${IDENTITY:--}" "$APP"

echo "Built $APP"

# Install to /Applications, outside the iCloud-synced Documents folder. If EdgeToEdge is running,
# quit it first and start the installed copy afterwards.
DEST=/Applications/EdgeToEdge.app
WAS_RUNNING=false
if pgrep -x EdgeToEdge >/dev/null; then
  WAS_RUNNING=true
  pkill -x EdgeToEdge
  while pgrep -x EdgeToEdge >/dev/null; do sleep 0.1; done
fi
rm -rf "$DEST"
ditto "$APP" "$DEST"
codesign --verify "$DEST"
echo "Installed $DEST"
if $WAS_RUNNING; then
  open "$DEST"
  echo "Restarted EdgeToEdge"
fi
