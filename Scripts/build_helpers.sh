#!/bin/bash
# 构建推理与更新 Helper（Universal：arm64 + x86_64 胖包）。
# 先运行 bootstrap_dependencies.sh 将双架构预编译依赖下载到 Vendor/。
# 需要 Xcode C++ 与 Swift 工具链；无需单独编译 Metal 着色器。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/helpers"
TMP="$OUT/.universal-tmp"
rm -rf "$TMP"
mkdir -p "$OUT" "$TMP"
trap 'rm -rf "$TMP"' EXIT

ORT="$ROOT/Vendor/ort-lib"
LLAMA="$ROOT/Vendor/llama-lib"

compile_ocr() {
  local arch="$1" inc="$2" out="$3"
  clang++ -arch "$arch" -mmacosx-version-min=15.0 -std=c++17 -O2 \
    -I"$ROOT/Helpers/OCRHelper" \
    -I"$inc" \
    "$ROOT/Helpers/OCRHelper/main.cpp" \
    -L"$ORT/lib" -lonnxruntime \
    -framework Accelerate \
    -Wl,-rpath,@loader_path/../Frameworks \
    -o "$out"
}

compile_llm() {
  local arch="$1" out="$2"
  clang++ -arch "$arch" -mmacosx-version-min=15.0 -std=c++17 -O2 \
    -I"$LLAMA/include" -I"$LLAMA/include/ggml" \
    "$ROOT/Helpers/LLMHelper/main.cpp" \
    -L"$LLAMA/lib" -lllama -lggml -lggml-base -lggml-cpu -lggml-blas -lggml-rpc -lllama-common \
    -Wl,-rpath,@loader_path/../Frameworks \
    -o "$out"
}

echo "==> 构建 OCRHelper (Universal：arm64=ORT 1.32 / x86_64=ORT 1.23.2，Core ML EP)"
compile_ocr arm64 "$ORT/include" "$TMP/OCRHelper-arm64"
compile_ocr x86_64 "$ORT/include-1.23" "$TMP/OCRHelper-x86_64"
lipo -create "$TMP/OCRHelper-arm64" "$TMP/OCRHelper-x86_64" -output "$OUT/OCRHelper"

echo "==> 构建 LLMHelper (Universal：arm64=CPU+Metal / x86_64=CPU+Accelerate)"
compile_llm arm64 "$TMP/LLMHelper-arm64"
compile_llm x86_64 "$TMP/LLMHelper-x86_64"
lipo -create "$TMP/LLMHelper-arm64" "$TMP/LLMHelper-x86_64" -output "$OUT/LLMHelper"

echo "==> 构建 UpdateHelper (Universal)"
swiftc -O -swift-version 6 -target arm64-apple-macosx15.0 \
  "$ROOT/Helpers/UpdateHelper/main.swift" -o "$TMP/UpdateHelper-arm64"
swiftc -O -swift-version 6 -target x86_64-apple-macosx15.0 \
  "$ROOT/Helpers/UpdateHelper/main.swift" -o "$TMP/UpdateHelper-x86_64"
lipo -create "$TMP/UpdateHelper-arm64" "$TMP/UpdateHelper-x86_64" -output "$OUT/UpdateHelper"

# 校验产物
for h in OCRHelper LLMHelper UpdateHelper; do
  if [ ! -x "$OUT/$h" ]; then
    echo "error: $OUT/$h 未生成" >&2
    exit 1
  fi
  [[ "$(lipo -archs "$OUT/$h")" == *arm64* && "$(lipo -archs "$OUT/$h")" == *x86_64* ]]
  echo "    $(lipo -archs "$OUT/$h"): $(ls -lh "$OUT/$h" | awk '{print $9, $5}')"
done

echo "==> Helper 构建完成（arm64 + x86_64）"
