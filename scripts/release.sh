#!/bin/bash
# Builds a universal, signed and notarized Diffboard.dmg and publishes it as a GitHub release.
#   scripts/release.sh 0.1.0            # everything
#   scripts/release.sh 0.1.0 --no-publish
#
# Needs: a "Developer ID Application" certificate in the keychain, a notarytool keychain profile
# (xcrun notarytool store-credentials <name>), create-dmg (brew install create-dmg), gh.
# Override with SIGN_IDENTITY and NOTARY_PROFILE; SKIP_NOTARIZE=1 for a local dry run.
set -euo pipefail
VERSION="${1:?usage: release.sh <version> [--no-publish]}"
PUBLISH=1
[ "${2:-}" = "--no-publish" ] && PUBLISH=0
cd "$(dirname "$0")/.."

SIGN_IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-vuek8-notary}"
[ -n "$SIGN_IDENTITY" ] || { echo "No Developer ID Application certificate found"; exit 1; }
echo "Signing as: $SIGN_IDENTITY"

DIST=dist
APP="$DIST/Diffboard.app"
DMG="$DIST/Diffboard.dmg"
rm -rf "$DIST" && mkdir -p "$DIST"

# Universal binary (Apple Silicon + Intel).
swift build -c release --arch arm64 --arch x86_64
BIN=.build/apple/Products/Release/Diffboard
lipo -archs "$BIN"

# Bundle.
[ -f Resources/AppIcon.icns ] || ./build.sh >/dev/null
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Diffboard"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(git rev-list --count HEAD)" "$APP/Contents/Info.plist"

# Sign with the hardened runtime (required for notarization).
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

# Disk image with the drag-to-Applications layout. create-dmg lays the window out by scripting
# Finder, which sometimes fails (error -10006): then it is built again without that step.
make_dmg() {
  rm -f "$DMG" "$DIST"/rw.*.dmg
  create-dmg \
    --volname "Diffboard" \
    --window-pos 200 120 \
    --window-size 600 360 \
    --icon-size 110 \
    --icon "Diffboard.app" 160 170 \
    --app-drop-link 440 170 \
    --hide-extension "Diffboard.app" \
    --no-internet-enable \
    --codesign "$SIGN_IDENTITY" \
    "$@" "$DMG" "$APP"
}
make_dmg || { echo "create-dmg failed, retrying without Finder layout"; make_dmg --skip-jenkins; }

# Notarize and staple, so Gatekeeper opens it without a warning, even offline.
if [ "${SKIP_NOTARIZE:-0}" = 1 ]; then
  echo "SKIP_NOTARIZE=1: not notarized, not publishable"
  PUBLISH=0
else
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose "$DMG"
fi
echo "Built $DMG ($VERSION)"

if [ "$PUBLISH" = 1 ]; then
  cp "$DMG" "$DIST/Diffboard-$VERSION.dmg"
  gh release create "v$VERSION" "$DMG" "$DIST/Diffboard-$VERSION.dmg" \
    --title "Diffboard $VERSION" \
    --notes "Download **Diffboard.dmg**, open it and drag Diffboard to Applications. Universal (Apple Silicon and Intel), signed and notarized. Needs macOS 14 or later."
  echo "Published v$VERSION — https://github.com/amelki/diffboard/releases/latest/download/Diffboard.dmg"
fi
