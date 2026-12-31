#!/bin/bash
# Fetch pinned official macOS dependencies for a Universal (arm64 + x86_64) build.
# Model weights are not downloaded here.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR_DIR="${VENDOR_DIR:-$ROOT/Vendor}"
DEPENDENCY_CACHE_DIR="${DEPENDENCY_CACHE_DIR:-$ROOT/.build/dependency-cache}"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "error: This project requires macOS and the Xcode command-line tools." >&2
  exit 1
fi
for tool in curl shasum tar unzip ditto lipo install_name_tool; do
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
# ORT stopped shipping macOS x86_64 after 1.23.2. The x86_64 slice links against ORT 1.23.2
# (with its own 1.23 headers) while the arm64 slice keeps ORT 1.32.0; both are merged into
# libonnxruntime.1.dylib so dyld picks the right slice at runtime.
fetch "onnxruntime-osx-x86_64-1.23.2.tgz" \
  "https://github.com/microsoft/onnxruntime/releases/download/v1.23.2/onnxruntime-osx-x86_64-1.23.2.tgz" \
  "d10359e16347b57d9959f7e80a225a5b4a66ed7d7e007274a15cae86836485a6"
fetch "llama-b13068-bin-macos-arm64.tar.gz" \
  "https://github.com/ggml-org/llama.cpp/releases/download/b13068/llama-b13068-bin-macos-arm64.tar.gz" \
  "3b833b6852380c8e2d3f64ee4cb7b97f126c444bbc14cd16ee1e06776fa5c0fa"
fetch "llama-b13068-bin-macos-x64.tar.gz" \
  "https://github.com/ggml-org/llama.cpp/releases/download/b13068/llama-b13068-bin-macos-x64.tar.gz" \
  "49f63c44c4a053db332a30ab2cc6dc61b3b1e2d0d4a709a83c4f6c26922eeeba"
# The binary archives do not contain development headers. Use the same tag's
# source archive for llama.h and ggml headers, without building Metal shaders.
fetch "llama-b13068-source.tar.gz" \
  "https://codeload.github.com/ggml-org/llama.cpp/tar.gz/refs/tags/b13068" \
  "bdc027797414d8fbf05606bfe1af331b0cdb6cfa9fb0da9fc4d713e3ce828139"
fetch "xcodegen-2.49.0.zip" \
  "https://github.com/yonaskolb/XcodeGen/releases/download/2.49.0/xcodegen.zip" \
  "ae5598b33a19ad1e23e775d6648f97375c3529c970905f489358a21055b65e53"

echo "==> Extracting verified archives"
mkdir -p "$STAGE/unpack" "$STAGE/vendor/ort-lib/lib" \
  "$STAGE/vendor/llama-lib/lib" "$STAGE/vendor/tools"
tar -xzf "$DEPENDENCY_CACHE_DIR/onnxruntime-osx-arm64-1.32.0.tgz" -C "$STAGE/unpack"
tar -xzf "$DEPENDENCY_CACHE_DIR/onnxruntime-osx-x86_64-1.23.2.tgz" -C "$STAGE/unpack"
mkdir -p "$STAGE/unpack/llama-arm64" "$STAGE/unpack/llama-x64"
tar -xzf "$DEPENDENCY_CACHE_DIR/llama-b13068-bin-macos-arm64.tar.gz" -C "$STAGE/unpack/llama-arm64"
tar -xzf "$DEPENDENCY_CACHE_DIR/llama-b13068-bin-macos-x64.tar.gz" -C "$STAGE/unpack/llama-x64"
tar -xzf "$DEPENDENCY_CACHE_DIR/llama-b13068-source.tar.gz" -C "$STAGE/unpack"
unzip -q "$DEPENDENCY_CACHE_DIR/xcodegen-2.49.0.zip" -d "$STAGE/unpack"

# Locate llama root regardless of archive top-level folder nesting.
find_llama_dir() {
  local base="$1" f
  for f in "$base"/libllama.1.1.1.dylib "$base"/*/libllama.1.1.1.dylib; do
    if [ -f "$f" ]; then dirname "$f"; return 0; fi
  done
  echo "error: libllama.1.1.1.dylib not found under $base" >&2
  return 1
}
LLAMA_ARM="$(find_llama_dir "$STAGE/unpack/llama-arm64")"
LLAMA_X64="$(find_llama_dir "$STAGE/unpack/llama-x64")"
LLAMA_SOURCE="$STAGE/unpack/llama.cpp-b13068"
ORT_ARM="$STAGE/unpack/onnxruntime-osx-arm64-1.32.0"
ORT_X64="$STAGE/unpack/onnxruntime-osx-x86_64-1.23.2"

# ── ONNX Runtime ──
ditto "$ORT_ARM/include" "$STAGE/vendor/ort-lib/include"
ditto "$ORT_X64/include" "$STAGE/vendor/ort-lib/include-1.23"
cp "$ORT_ARM/LICENSE" "$STAGE/vendor/ort-lib/LICENSE.onnxruntime"
cp "$ORT_ARM/ThirdPartyNotices.txt" "$STAGE/vendor/ort-lib/ThirdPartyNotices.onnxruntime.txt"

# Normalize LC_ID_DYLIB on both slices so lipo and dyld use @rpath/libonnxruntime.1.dylib.
# Each slice keeps its own compatibility version (arm64 1.0.0, x86_64 0.0.0); ld records the
# matching slice's compatibility version for each architecture's object file.
ORT_ARM_COPY="$STAGE/ort-arm64.dylib"
ORT_X64_COPY="$STAGE/ort-x86_64.dylib"
cp "$ORT_ARM/lib/libonnxruntime.1.32.0.dylib" "$ORT_ARM_COPY"
cp "$ORT_X64/lib/libonnxruntime.1.23.2.dylib" "$ORT_X64_COPY"
install_name_tool -id @rpath/libonnxruntime.1.dylib "$ORT_ARM_COPY"
install_name_tool -id @rpath/libonnxruntime.1.dylib "$ORT_X64_COPY"
lipo -create "$ORT_ARM_COPY" "$ORT_X64_COPY" \
  -output "$STAGE/vendor/ort-lib/lib/libonnxruntime.1.32.0.dylib"
ln -s libonnxruntime.1.32.0.dylib "$STAGE/vendor/ort-lib/lib/libonnxruntime.1.dylib"
ln -s libonnxruntime.1.dylib "$STAGE/vendor/ort-lib/lib/libonnxruntime.dylib"

# ── llama.cpp (same b13068 tag on both arches) ──
ditto "$LLAMA_SOURCE/include" "$STAGE/vendor/llama-lib/include"
ditto "$LLAMA_SOURCE/ggml/include" "$STAGE/vendor/llama-lib/include/ggml"
cp "$LLAMA_ARM/LICENSE" "$STAGE/vendor/llama-lib/LICENSE.llama.cpp"
for spec in "libllama:1.1.1" "libllama-common:1.1.1" "libggml:1.2.0" \
  "libggml-base:1.2.0" "libggml-cpu:1.2.0" "libggml-blas:1.2.0" \
  "libggml-metal:1.2.0" "libggml-rpc:1.2.0"; do
  base="${spec%%:*}"
  version="${spec#*:}"
  if [ "$base" = "libggml-metal" ]; then
    # Upstream's macos-x64 binary does not include Metal; keep Metal for Apple Silicon.
    cp "$LLAMA_ARM/$base.$version.dylib" "$STAGE/vendor/llama-lib/lib/"
  else
    lipo -create "$LLAMA_ARM/$base.$version.dylib" "$LLAMA_X64/$base.$version.dylib" \
      -output "$STAGE/vendor/llama-lib/lib/$base.$version.dylib"
  fi
  ln -s "$base.$version.dylib" "$STAGE/vendor/llama-lib/lib/$base.1.dylib"
  ln -s "$base.1.dylib" "$STAGE/vendor/llama-lib/lib/$base.dylib"
done
ditto "$STAGE/unpack/xcodegen" "$STAGE/vendor/tools/xcodegen"

# Check architecture/layout before touching the destination.
verify_fat() {
  local file="$1" archs
  archs="$(lipo -archs "$file")"
  case " $archs " in *" arm64 "*) ;; *) echo "error: $file missing arm64 ($archs)" >&2; return 1;; esac
  case " $archs " in *" x86_64 "*) ;; *) echo "error: $file missing x86_64 ($archs)" >&2; return 1;; esac
}
verify_fat "$STAGE/vendor/ort-lib/lib/libonnxruntime.1.32.0.dylib"
for library in "$STAGE/vendor/llama-lib/lib/"*.1.*.*.dylib; do
  if [[ "$(basename "$library")" == libggml-metal.* ]]; then
    lipo -verify_arch arm64 "$library"
  else
    verify_fat "$library"
  fi
done
test -s "$STAGE/vendor/ort-lib/include/onnxruntime_cxx_api.h"
test -s "$STAGE/vendor/ort-lib/include-1.23/onnxruntime_cxx_api.h"
test -s "$STAGE/vendor/llama-lib/include/llama.h"
test -s "$STAGE/vendor/llama-lib/include/ggml/ggml-backend.h"
test -x "$STAGE/vendor/tools/xcodegen/bin/xcodegen"

# Merge only the three dependency directories. No app, model, credential or
# unrelated Vendor file is removed. Repeated runs install the same verified bytes.
mkdir -p "$VENDOR_DIR"
ditto "$STAGE/vendor/ort-lib" "$VENDOR_DIR/ort-lib"
ditto "$STAGE/vendor/llama-lib" "$VENDOR_DIR/llama-lib"
ditto "$STAGE/vendor/tools/xcodegen" "$VENDOR_DIR/tools/xcodegen"
echo "==> Dependencies ready (Universal arm64 + x86_64): $VENDOR_DIR"
echo "    ONNX Runtime 1.32.0 (arm64) + 1.23.2 (x86_64) / llama.cpp b13068 / XcodeGen 2.49.0"
echo "    Next: SIGN_MODE=adhoc ./Scripts/build_all.sh"
