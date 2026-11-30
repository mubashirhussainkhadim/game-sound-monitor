#!/bin/zsh
# Builds a universal "Game Sound Monitor.app" and a release zip into ../dist.
set -e
cd "$(dirname "$0")"
DIST=../dist
APP="$DIST/Game Sound Monitor.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
cp ../assets/AppIcon.icns "$APP/Contents/Resources/"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target $arch-apple-macos14.0 main.swift -o "$DIST/gsm-$arch" \
    -framework Cocoa -framework AVFoundation -framework CoreAudio -framework ServiceManagement
done
lipo -create "$DIST/gsm-arm64" "$DIST/gsm-x86_64" -output "$APP/Contents/MacOS/GameSoundMonitor"
rm "$DIST/gsm-arm64" "$DIST/gsm-x86_64"
codesign --force --sign - "$APP"
ditto -c -k --keepParent "$APP" "$DIST/GameSoundMonitor-macOS.zip"
echo "Built: $APP"
