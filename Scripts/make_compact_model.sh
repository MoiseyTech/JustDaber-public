#!/usr/bin/env bash
# Makes the compact Hebrew model from the installed full-size one. Local only. The full-size file is not changed.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODELS="$HOME/Library/Application Support/local.justdaber.JustDaber/Models"
OUT="$MODELS/ivrit-turbo-q8/ggml-model-q8_0.bin"
SHA="123a936e686b06d45b52dc1790251a1418841352ca94079ae643d57893ffc9a6"
BUILD="$(mktemp -d /tmp/JustDaberQuantize.XXXXXX)"
trap 'rm -rf "$BUILD"' EXIT
cmake -S "$ROOT_DIR/Vendor/src/whisper.cpp" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
      -DGGML_METAL=OFF -DWHISPER_BUILD_EXAMPLES=ON -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF
cmake --build "$BUILD" --target whisper-quantize -j 4
mkdir -p "$(dirname "$OUT")"
"$BUILD/bin/whisper-quantize" "$MODELS/ivrit-turbo-f16/ggml-model.bin" "$OUT.partial" q8_0
echo "$SHA  $OUT.partial" | shasum -a 256 -c -
mv -f "$OUT.partial" "$OUT"
echo "[OK] $OUT"
