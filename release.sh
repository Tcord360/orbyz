#!/bin/bash
# Builds, signs and publishes the version in VERSION as a GitHub release.
set -euo pipefail
cd "$(dirname "$0")"
V=$(cat VERSION)
[ -z "$(git status --porcelain)" ] || { echo "Commit your changes first."; exit 1; }
ARCHS="arm64 x86_64" ./build.sh
SIG=$(codesign -dvv Orbyz.app 2>&1)
[[ $SIG == *"Authority=Deskhand Local Signing"* ]] || { echo "Not signed with the Orbyz certificate."; exit 1; }
Orbyz.app/Contents/MacOS/Orbyz --selftest rules >/dev/null
rm -f Orbyz.zip
ditto -c -k --keepParent Orbyz.app Orbyz.zip
git push origin HEAD
gh release create "v$V" Orbyz.zip --title "Orbyz $V" --generate-notes --target "$(git rev-parse HEAD)"
