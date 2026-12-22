#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP="/Applications/PhotoPrep.app"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$DIR/Info.plist" "$APP/Contents/Info.plist"

if [ -f "$DIR/icon_1024.png" ]; then
  ICONSET="/tmp/PhotoPrepBuild.iconset"
  rm -rf "$ICONSET" && mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$DIR/icon_1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    s2=$((s * 2))
    sips -z $s2 $s2 "$DIR/icon_1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
  rm -rf "$ICONSET"
elif [ -f "$DIR/make_icon.swift" ]; then
  swift "$DIR/make_icon.swift"
  iconutil -c icns /tmp/PhotoPrep.iconset -o "$APP/Contents/Resources/AppIcon.icns"
  rm -rf /tmp/PhotoPrep.iconset
fi

swiftc -O -swift-version 5 \
  -framework SwiftUI \
  -framework AppKit \
  -framework Vision \
  -framework CoreImage \
  -framework CoreVideo \
  -framework ImageIO \
  -framework UniformTypeIdentifiers \
  "$DIR/main.swift" \
  -o "$APP/Contents/MacOS/PhotoPrep"

codesign --force --deep --sign - "$APP"
touch "$APP"
echo "Installed: $APP"
