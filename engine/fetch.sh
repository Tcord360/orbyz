#!/bin/bash
# Downloads the speech engine that build.sh puts inside the app, and checks it.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f .engine/libonnxruntime.dylib ] && [ -f .engine/libsherpa-onnx-c-api.dylib ] && exit 0
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
curl -fL --progress-bar -o "$T/e.tar.bz2" https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-osx-universal2-shared-lib.tar.bz2
echo "d8d86685fdc42ee5b335d7bf1192b17d07a40bb53171d4dd9422b121befabce5  $T/e.tar.bz2" | shasum -a 256 -c - >/dev/null
tar -xjf "$T/e.tar.bz2" -C "$T"
mkdir -p .engine
cp "$T"/*/lib/libsherpa-onnx-c-api.dylib "$T"/*/lib/libonnxruntime.dylib .engine/
