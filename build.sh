#!/bin/bash
# Builds Deskhand.app next to this script. Needs Xcode (for SwiftUI's macros), nothing else.
set -euo pipefail
cd "$(dirname "$0")"
APP=Deskhand.app
# Use Xcode for this build only; the system-wide setting is left alone.
[ -d /Applications/Xcode.app ] && export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
OBJ=$(mktemp -d); trap 'rm -rf "$OBJ"' EXIT
# This Mac's processor by default. release.sh builds for both kinds.
for a in ${ARCHS:-$(uname -m)}; do
  xcrun swiftc -j "$(sysctl -n hw.ncpu)" -swift-version 5 -target "$a-apple-macosx14.0" Sources/*.swift -o "$OBJ/$a"
done
lipo -create "$OBJ"/* -output "$APP/Contents/MacOS/Deskhand"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.deskhand.app</string>
<key>CFBundleName</key><string>Deskhand</string>
<key>CFBundleExecutable</key><string>Deskhand</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$(cat VERSION)</string>
<key>CFBundleVersion</key><string>$(cat VERSION)</string>
<key>DeskhandRepo</key><string>$(cat REPO)</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Deskhand listens when you press the microphone button.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Deskhand turns your speech into text on this Mac.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
# A fixed local certificate lets macOS keep the app's permissions between builds.
ID=$(security find-identity -p codesigning | awk '/"Deskhand Local Signing"/ {print $2; exit}')
codesign --force --sign "${ID:--}" "$APP"
echo "Built $PWD/$APP"
