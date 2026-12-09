#!/bin/bash
# Fetch pinned official macOS dependencies. Model weights are not downloaded here.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR_DIR="${VENDOR_DIR:-$ROOT/Vendor}"
DEPENDENCY_CACHE_DIR="${DEPENDENCY_CACHE_DIR:-$ROOT/.build/dependency-cache}"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "error: This project requires macOS and the Xcode command-line tools." >&2
  exit 1
fi
for tool in curl shasum tar unzip ditto lipo; do
  command -v "$tool" >/dev/null || { echo "error: Missing tool: $tool" >&2; exit 1; }
done

mkdir -p "$DEPENDENCY_CACHE_DIR"
STAGE="$(mktemp -d "$DEPENDENCY_CACHE_DIR/bootstrap.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

verify_sha256() {
  local path="$1" expected="$2" actual
  actual="$(shasum -a 256 "$path" | awk '{print $1}')"
  if [ "$actual" != "$expected" ]; then
    echo "error: SHA-256 mismatch: $path" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    echo "Remove the invalid cached file and rerun; it has not been installed." >&2
    return 1
  fi
}

fetch() {
  local name="$1" url="$2" digest="$3"
  if [ -f "$DEPENDENCY_CACHE_DIR/$name" ]; then
    echo "==> Checking cached $name"
    verify_sha256 "$DEPENDENCY_CACHE_DIR/$name" "$digest"
  else
    echo "==> Downloading $name"
    curl --fail --location --retry 3 --connect-timeout 20 --max-time 600 \
      --proto '=https' --proto-redir '=https' \
      --output "$STAGE/$name.download" "$url"
    verify_sha256 "$STAGE/$name.download" "$digest"
    mv "$STAGE/$name.download" "$DEPENDENCY_CACHE_DIR/$name"
  fi
}

fetch "onnxruntime-osx-arm64-1.32.0.tgz" \
  "https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/onnxruntime-osx-arm64-1.32.0.tgz" \
  "8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043"
fetch "llama-b13068-bin-macos-arm64.tar.gz" \
  "https://github.com/ggml-org/llama.cpp/releases/download/b13068/llama-b13068-bin-macos-arm64.tar.gz" \
  "3b833b6852380c8e2d3f64ee4cb7b97f126c444bbc14cd16ee1e06776fa5c0fa"
# The binary archive does not contain development headers. Use the same tag's
# source archive for llama.h and ggml headers, without building Metal shaders.
fetch "llama-b13068-source.tar.gz" \
  "https://codeload.github.com/ggml-org/llama.cpp/tar.gz/refs/tags/b13068" \
  "bdc027797414d8fbf05606bfe1af331b0cdb6cfa9fb0da9fc4d713e3ce828139"
fetch "xcodegen-2.49.0.zip" \
  "https://github.com/yonaskolb/XcodeGen/releases/download/2.49.0/xcodegen.zip" \
  "ae5598b33a19ad1e23e775d6648f97375c3529c970905f489358a21055b65e53"

echo "==> Extracting verified archives"
mkdir -p "$STAGE/unpack" "$STAGE/vendor/ort-lib/lib" \
  "$STAGE/vendor/llama-lib/lib" "$STAGE/vendor/llama-lib/include/ggml" \
  "$STAGE/vendor/tools"
tar -xzf "$DEPENDENCY_CACHE_DIR/onnxruntime-osx-arm64-1.32.0.tgz" -C "$STAGE/unpack"
tar -xzf "$DEPENDENCY_CACHE_DIR/llama-b13068-bin-macos-arm64.tar.gz" -C "$STAGE/unpack"
tar -xzf "$DEPENDENCY_CACHE_DIR/llama-b13068-source.tar.gz" -C "$STAGE/unpack"
unzip -q "$DEPENDENCY_CACHE_DIR/xcodegen-2.49.0.zip" -d "$STAGE/unpack"

ORT="$STAGE/unpack/onnxruntime-osx-arm64-1.32.0"
LLAMA="$STAGE/unpack/llama-b13068"
LLAMA_SOURCE="$STAGE/unpack/llama.cpp-b13068"
ditto "$ORT/include" "$STAGE/vendor/ort-lib/include"
cp "$ORT/LICENSE" "$STAGE/vendor/ort-lib/LICENSE.onnxruntime"
cp "$ORT/ThirdPartyNotices.txt" "$STAGE/vendor/ort-lib/ThirdPartyNotices.onnxruntime.txt"
cp "$ORT/lib/libonnxruntime.1.32.0.dylib" "$STAGE/vendor/ort-lib/lib/"
ln -s libonnxruntime.1.32.0.dylib "$STAGE/vendor/ort-lib/lib/libonnxruntime.1.dylib"
ln -s libonnxruntime.1.dylib "$STAGE/vendor/ort-lib/lib/libonnxruntime.dylib"

ditto "$LLAMA_SOURCE/include" "$STAGE/vendor/llama-lib/include"
ditto "$LLAMA_SOURCE/ggml/include" "$STAGE/vendor/llama-lib/include/ggml"
cp "$LLAMA/LICENSE" "$STAGE/vendor/llama-lib/LICENSE.llama.cpp"
for spec in "libllama:1.1.1" "libllama-common:1.1.1" "libggml:1.2.0" \
  "libggml-base:1.2.0" "libggml-cpu:1.2.0" "libggml-blas:1.2.0" \
  "libggml-metal:1.2.0" "libggml-rpc:1.2.0"; do
  base="${spec%%:*}"
  version="${spec#*:}"
  cp "$LLAMA/$base.$version.dylib" "$STAGE/vendor/llama-lib/lib/"
  ln -s "$base.$version.dylib" "$STAGE/vendor/llama-lib/lib/$base.1.dylib"
  ln -s "$base.1.dylib" "$STAGE/vendor/llama-lib/lib/$base.dylib"
done
ditto "$STAGE/unpack/xcodegen" "$STAGE/vendor/tools/xcodegen"

# Check architecture/layout before touching the destination.
for library in "$STAGE/vendor/ort-lib/lib/"*.dylib "$STAGE/vendor/llama-lib/lib/"*.dylib; do
  lipo -verify_arch arm64 "$library"
done
test -s "$STAGE/vendor/ort-lib/include/onnxruntime_cxx_api.h"
test -s "$STAGE/vendor/llama-lib/include/llama.h"
test -s "$STAGE/vendor/llama-lib/include/ggml/ggml-backend.h"
test -x "$STAGE/vendor/tools/xcodegen/bin/xcodegen"

# Merge only the three dependency directories. No app, model, credential or
# unrelated Vendor file is removed. Repeated runs install the same verified bytes.
mkdir -p "$VENDOR_DIR"
ditto "$STAGE/vendor/ort-lib" "$VENDOR_DIR/ort-lib"
ditto "$STAGE/vendor/llama-lib" "$VENDOR_DIR/llama-lib"
ditto "$STAGE/vendor/tools/xcodegen" "$VENDOR_DIR/tools/xcodegen"
echo "==> Dependencies ready: $VENDOR_DIR"
echo "    ONNX Runtime 1.32.0 / llama.cpp b13068 / XcodeGen 2.49.0"
echo "    Next: SIGN_MODE=adhoc ./Scripts/build_all.sh"
