#!/bin/bash
# Redraws AppIcon.icns and icon.png from the orb (Sources/Icons.swift). Run build.sh first, and again afterwards.
set -euo pipefail
cd "$(dirname "$0")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
Orbyz.app/Contents/MacOS/Orbyz --selftest icons "$T"
iconutil -c icns "$T/AppIcon.iconset" -o AppIcon.icns
cp "$T/AppIcon.iconset/icon_256x256.png" icon.png
[ -z "${SHEET:-}" ] || cp "$T/icons.png" "$SHEET"
