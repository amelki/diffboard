#!/bin/bash
# Builds Diffboard.app. `./build.sh --install` also copies it to ~/Applications and relaunches it.
set -euo pipefail
cd "$(dirname "$0")"

if [ ! -f Resources/AppIcon.icns ]; then
  tmp=$(mktemp -d)
  swift scripts/make-icon.swift "$tmp/icon.png"
  mkdir "$tmp/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$tmp/icon.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$tmp/icon.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$tmp/AppIcon.iconset" -o Resources/AppIcon.icns
  rm -rf "$tmp"
fi

swift build -c release
APP=build/Diffboard.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Diffboard "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP" >/dev/null
echo "Built $APP"

if [ "${1:-}" = "--install" ]; then
  pkill -x Diffboard || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/Diffboard.app
  cp -R "$APP" ~/Applications/
  open ~/Applications/Diffboard.app
  echo "Installed ~/Applications/Diffboard.app"
fi
