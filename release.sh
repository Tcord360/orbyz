#!/bin/bash
# Builds, signs and publishes the version in VERSION as a GitHub release.
set -euo pipefail
cd "$(dirname "$0")"
V=$(cat VERSION)
[ -z "$(git status --porcelain)" ] || { echo "Commit your changes first."; exit 1; }
ARCHS="arm64 x86_64" ./build.sh
SIG=$(codesign -dvv Deskhand.app 2>&1)
[[ $SIG == *"Authority=Deskhand Local Signing"* ]] || { echo "Not signed with the Deskhand certificate."; exit 1; }
Deskhand.app/Contents/MacOS/Deskhand --selftest rules >/dev/null
rm -f Deskhand.zip
ditto -c -k --keepParent Deskhand.app Deskhand.zip
git push origin HEAD
gh release create "v$V" Deskhand.zip --title "Deskhand $V" --generate-notes --target "$(git rev-parse HEAD)"
