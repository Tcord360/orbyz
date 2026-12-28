#!/bin/bash
# Builds Orbyz.app next to this script. Needs Xcode (for SwiftUI's macros), nothing else.
set -euo pipefail
cd "$(dirname "$0")"
APP=Orbyz.app
# Use Xcode for this build only; the system-wide setting is left alone.
[ -d /Applications/Xcode.app ] && export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/" # drawn by icon.sh
./engine/fetch.sh
OBJ=$(mktemp -d); trap 'rm -rf "$OBJ"' EXIT
# This Mac's processor by default. release.sh builds for both kinds.
for a in ${ARCHS:-$(uname -m)}; do
  xcrun swiftc -O -wmo -j "$(sysctl -n hw.ncpu)" -swift-version 5 -target "$a-apple-macosx14.0" -import-objc-header engine/bridge.h Sources/*.swift -o "$OBJ/$a"
done
lipo -create "$OBJ"/* -output "$APP/Contents/MacOS/Orbyz"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.deskhand.app</string>
<key>CFBundleName</key><string>Orbyz</string>
<key>CFBundleExecutable</key><string>Orbyz</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
  <key>CFBundleShortVersionString</key><string>$(cat VERSION)</string>
<key>CFBundleVersion</key><string>$(cat VERSION)</string>
<key>OrbyzRepo</key><string>$(cat REPO)</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Orbyz listens when you talk to the orb, press the microphone button, or pause a task.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Orbyz turns your speech into text on this Mac.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
# A fixed local certificate lets macOS keep the app's permissions between builds.
ID=$(security find-identity -p codesigning | awk '/"Orbyz Signing"/ {print $2; exit}')
[ -n "${UNSIGNED:-}" ] && ID= # for quick test builds
mkdir -p "$APP/Contents/Frameworks"; cp .engine/*.dylib "$APP/Contents/Frameworks/"
codesign --force --sign "${ID:--}" "$APP"/Contents/Frameworks/*.dylib "$APP"
echo "Built $PWD/$APP"
