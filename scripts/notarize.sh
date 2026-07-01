#!/usr/bin/env bash
#
# Build, Developer ID sign (hardened runtime), NOTARIZE and staple xWhisper into a .dmg that
# opens with no Gatekeeper warnings on any Mac.
#
# One-time setup (stores an app-specific password in your login keychain):
#   1. Create an app-specific password at https://appleid.apple.com
#      -> Sign-In and Security -> App-Specific Passwords -> "+"
#   2. Run:
#        DEVELOPER_DIR=/Users/davey/Downloads/Xcode-beta.app/Contents/Developer \
#          xcrun notarytool store-credentials xwhisper-notary \
#          --apple-id daveyfigueroa@gmail.com --team-id 2HSW7R6ZPG
#      (paste the app-specific password when prompted)
#
# Then just run:  ./scripts/notarize.sh
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="xWhisper"
CONFIG="Release"
BUILD_DIR="${BUILD_DIR:-$REPO/build}"
DMG="$REPO/$APP_NAME.dmg"
TEAM="${DEVELOPMENT_TEAM:-2HSW7R6ZPG}"
PROFILE="${NOTARY_PROFILE:-xwhisper-notary}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Users/davey/Downloads/Xcode-beta.app/Contents/Developer}"

echo "==> Building ${APP_NAME} (${CONFIG}) with Developer ID + hardened runtime..."
xcodebuild build \
  -project "$REPO/Hex.xcodeproj" -scheme Hex -configuration "$CONFIG" \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$BUILD_DIR" \
  -skipPackagePluginValidation -skipMacroValidation \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
  DEVELOPMENT_TEAM="$TEAM" PROVISIONING_PROFILE_SPECIFIER="" \
  ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS="--timestamp"

APP="$BUILD_DIR/Build/Products/$CONFIG/$APP_NAME.app"
[ -d "$APP" ] || { echo "!! Build produced no app at $APP"; exit 1; }

echo "==> Notarizing the app..."
ZIPDIR="$(mktemp -d)"
ZIP="$ZIPDIR/${APP_NAME}.zip"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$APP"
rm -rf "$ZIPDIR"

echo "==> Creating DMG..."
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "${DMG}"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "${DMG}"
rm -rf "$STAGE"

echo "==> Notarizing the DMG..."
xcrun notarytool submit "${DMG}" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "${DMG}"

echo "==> Verifying..."
xcrun stapler validate "${DMG}"
spctl -a -vv "$APP" || true
echo "==> Done: ${DMG} (notarized + stapled)"
