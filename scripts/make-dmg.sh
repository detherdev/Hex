#!/usr/bin/env bash
#
# Package xWhisper into a distributable .dmg (drag-to-Applications).
#
# Usage:
#   ./scripts/make-dmg.sh                       # uses the signing team configured in the project
#   DEVELOPMENT_TEAM=ABCDE12345 ./scripts/make-dmg.sh   # sign with your Apple Developer Team ID
#
# Find your Team ID:  Xcode ▸ Settings ▸ Accounts ▸ (your team) ▸ Team ID,
#                     or:  security find-identity -v -p codesigning
#
# The result runs on your own Mac. To let OTHER Macs open it without Gatekeeper warnings you
# must sign with a "Developer ID Application" certificate and notarize (see notes at bottom).

set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="xWhisper"
CONFIG="Release"
BUILD_DIR="$REPO/build"
DMG="$REPO/$APP_NAME.dmg"

# Point at the beta Xcode (override by exporting DEVELOPER_DIR yourself).
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Users/davey/Downloads/Xcode-beta.app/Contents/Developer}"

team_args=()
[[ -n "${DEVELOPMENT_TEAM:-}" ]] && team_args=(DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM")

echo "==> Building $APP_NAME ($CONFIG) with $(xcodebuild -version | head -1)…"
xcodebuild build \
  -project "$REPO/Hex.xcodeproj" \
  -scheme Hex \
  -configuration "$CONFIG" \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$BUILD_DIR" \
  -skipPackagePluginValidation \
  -skipMacroValidation \
  -allowProvisioningUpdates \
  "${team_args[@]}"

APP="$BUILD_DIR/Build/Products/$CONFIG/$APP_NAME.app"
[[ -d "$APP" ]] || { echo "!! Build produced no app at $APP"; exit 1; }

echo "==> Staging DMG contents…"
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

echo "==> Creating $DMG…"
rm -f "$DMG"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"

echo "==> Done: $DMG"
echo "    Drag xWhisper into Applications. First launch: right-click ▸ Open (unless notarized)."

# --- Sharing with others (optional) ---
# 1. Sign with a Developer ID cert (requires paid Apple Developer Program):
#      Build with a "Developer ID Application" identity, then:
#      codesign --deep --force --options runtime --sign "Developer ID Application: NAME (TEAMID)" "$APP"
# 2. Notarize + staple:
#      xcrun notarytool submit "$DMG" --apple-id you@example.com --team-id TEAMID --password APP_PW --wait
#      xcrun stapler staple "$DMG"
