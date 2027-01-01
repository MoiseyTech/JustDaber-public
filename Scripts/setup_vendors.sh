#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$ROOT_DIR/Vendor/src" \
         "$ROOT_DIR/Vendor/whisper/include" \
         "$ROOT_DIR/Vendor/whisper/lib" \
         "$ROOT_DIR/Vendor/sherpa-onnx/include/sherpa-onnx/c-api"

if [ ! -d "$ROOT_DIR/Vendor/src/whisper.cpp" ]; then
  git clone --depth 1 --branch v1.9.6 https://github.com/ggml-org/whisper.cpp.git "$ROOT_DIR/Vendor/src/whisper.cpp"
fi

cmake -S "$ROOT_DIR/Vendor/src/whisper.cpp" \
      -B "$ROOT_DIR/Vendor/src/whisper.cpp/build" \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_OSX_ARCHITECTURES=arm64 \
      -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
      -DBUILD_SHARED_LIBS=OFF \
      -DGGML_METAL=ON \
      -DGGML_METAL_EMBED_LIBRARY=ON \
      -DGGML_ACCELERATE=ON \
      -DGGML_BLAS=ON \
      -DWHISPER_BUILD_EXAMPLES=OFF \
      -DWHISPER_BUILD_TESTS=OFF \
      -DWHISPER_BUILD_SERVER=OFF

cmake --build "$ROOT_DIR/Vendor/src/whisper.cpp/build" --config Release -j "$(sysctl -n hw.ncpu)"

find "$ROOT_DIR/Vendor/src/whisper.cpp/build" -name "*.a" -exec cp -f {} "$ROOT_DIR/Vendor/whisper/lib/" \;
cp -f "$ROOT_DIR/Vendor/src/whisper.cpp/include/whisper.h" "$ROOT_DIR/Vendor/whisper/include/"
cp -f "$ROOT_DIR/Vendor/src/whisper.cpp/ggml/include/"*.h "$ROOT_DIR/Vendor/whisper/include/"
mkdir -p "$ROOT_DIR/Sources/CWhisper/include" "$ROOT_DIR/Sources/CSherpaOnnx/include"
cp -f "$ROOT_DIR/Vendor/whisper/include/"*.h "$ROOT_DIR/Sources/CWhisper/include/"

TARBALL="$ROOT_DIR/Vendor/src/sherpa-onnx-v2.0.4-osx-arm64-static-no-tts-lib.tar.bz2"
if [ ! -f "$TARBALL" ]; then
  curl -L --fail -o "$TARBALL" \
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-osx-arm64-static-no-tts-lib.tar.bz2"
fi
tar -xjf "$TARBALL" -C "$ROOT_DIR/Vendor/sherpa-onnx" --strip-components=1

curl -sSL --fail -o "$ROOT_DIR/Vendor/sherpa-onnx/include/sherpa-onnx/c-api/c-api.h" \
  "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v2.0.4/sherpa-onnx/c-api/c-api.h"
cp -f "$ROOT_DIR/Vendor/sherpa-onnx/include/sherpa-onnx/c-api/c-api.h" \
  "$ROOT_DIR/Sources/CSherpaOnnx/include/c-api.h"

# 3. Build Xiph RNNoise (pinned commit 372f7b4b + verified model 0b50c45)
mkdir -p "$ROOT_DIR/Vendor/rnnoise/include" "$ROOT_DIR/Vendor/rnnoise/lib" "$ROOT_DIR/Sources/CRNNoise/include"
if [ ! -d "$ROOT_DIR/Vendor/src/rnnoise" ]; then
  git clone https://github.com/xiph/rnnoise.git "$ROOT_DIR/Vendor/src/rnnoise"
fi
(
  cd "$ROOT_DIR/Vendor/src/rnnoise"
  git checkout 372f7b4b76cde4ca1ec4605353dd17898a99de38
  MODEL_VER="$(tr -d '[:space:]' < model_version)"
  RNN_TAR="rnnoise_data-${MODEL_VER}.tar.gz"
  if [ ! -f "$RNN_TAR" ]; then
    curl -L --fail -o "$RNN_TAR" "https://media.xiph.org/rnnoise/models/${RNN_TAR}"
  fi
  ACTUAL_SHA="$(shasum -a 256 "$RNN_TAR" | awk '{print $1}')"
  if [ "$ACTUAL_SHA" != "4ac81c5c0884ec4bd5907026aaae16209b7b76cd9d7f71af582094a2f98f4b43" ]; then
    echo "RNNoise weights SHA-256 mismatch!" >&2
    exit 1
  fi
  tar -xzf "$RNN_TAR"
  rm -rf build_objs && mkdir -p build_objs
  for srcfile in denoise.c rnn.c pitch.c kiss_fft.c celt_lpc.c nnet.c nnet_default.c parse_lpcnet_weights.c rnnoise_data.c rnnoise_tables.c; do
    clang -O3 -arch arm64 -mmacosx-version-min=14.0 -DRNNOISE_BUILD -Iinclude -Isrc -c "src/$srcfile" -o "build_objs/${srcfile%.c}.o"
  done
  ar rcs "$ROOT_DIR/Vendor/rnnoise/lib/librnnoise.a" build_objs/*.o
  cp -f include/rnnoise.h "$ROOT_DIR/Vendor/rnnoise/include/rnnoise.h"
  cp -f include/rnnoise.h "$ROOT_DIR/Sources/CRNNoise/include/rnnoise.h"
)

echo "[OK] Vendor libraries ready."
