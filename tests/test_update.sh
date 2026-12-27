#!/bin/bash
# Runs the real updater against a local server: one good update and three it must refuse.
set -uo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d); SRV=; trap 'kill $SRV 2>/dev/null; rm -rf "$T"' EXIT
ditto Deskhand.app "$T/base.app"
ID=$(security find-identity -p codesigning | awk '/"Deskhand Local Signing"/ {print $2; exit}')
mk() { # name version identity
  mkdir -p "$T/$1/w" "$T/$1/repos/test/test/releases"; ditto "$T/base.app" "$T/$1/w/Deskhand.app"
  plutil -replace CFBundleShortVersionString -string "$2" "$T/$1/w/Deskhand.app/Contents/Info.plist"
  [ "$3" = none ] || codesign --force --sign "$3" "$T/$1/w/Deskhand.app" 2>/dev/null
  ditto -c -k --keepParent "$T/$1/w/Deskhand.app" "$T/$1/Deskhand.zip"
  echo "{\"tag_name\":\"v99.0.0\",\"assets\":[{\"name\":\"Deskhand.zip\",\"browser_download_url\":\"http://127.0.0.1:18766/$1/Deskhand.zip\"}]}" > "$T/$1/repos/test/test/releases/latest"
}
mk good 99.0.0 "$ID"; mk stranger 99.0.0 -; mk tampered 99.0.0 none; mk old 0.1.0 "$ID"
python3 -m http.server 18766 --bind 127.0.0.1 --directory "$T" >/dev/null 2>&1 & SRV=$!
sleep 1; bad=0
for c in good stranger tampered old; do
  rm -rf "$T/target.app"; ditto "$T/base.app" "$T/target.app"
  out=$(Deskhand.app/Contents/MacOS/Deskhand --selftest update "http://127.0.0.1:18766/$c" "$T/target.app")
  v=$(plutil -extract CFBundleShortVersionString raw "$T/target.app/Contents/Info.plist")
  want=$(cat VERSION); [ $c = good ] && want=99.0.0
  if [ "$v" = "$want" ] && codesign --verify --strict "$T/target.app"; then echo "ok   $c -> $v ($out)"; else echo "FAIL $c -> $v ($out)"; bad=1; fi
done
exit $bad
