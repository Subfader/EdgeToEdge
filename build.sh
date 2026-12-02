#!/bin/bash
# Builds build/EdgeToEdge.app with the Command Line Tools (no Xcode project needed).
# Installing is done by "Update (build and install).command", which builds outside of iCloud.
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
