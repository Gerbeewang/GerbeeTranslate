#!/bin/bash
# 构建推理与更新 Helper。
# 先运行 bootstrap_dependencies.sh 将官方 arm64 预编译依赖下载到 Vendor/。
# 需要 Xcode C++ 工具链；无需单独编译 Metal 着色器。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/helpers"
mkdir -p "$OUT"

ORT="$ROOT/Vendor/ort-lib"
LLAMA="$ROOT/Vendor/llama-lib"

echo "==> 构建 OCRHelper (ONNX Runtime + Core ML EP)"
clang++ -arch arm64 -mmacosx-version-min=15.0 -std=c++17 -O2 -o "$OUT/OCRHelper" "$ROOT/Helpers/OCRHelper/main.cpp" \
  -I"$ORT/include" \
  -L"$ORT/lib" -lonnxruntime \
  -framework Accelerate \
  -Wl,-rpath,@loader_path/../Frameworks

echo "==> 构建 LLMHelper (llama.cpp + Metal)"
clang++ -arch arm64 -mmacosx-version-min=15.0 -std=c++17 -O2 -o "$OUT/LLMHelper" "$ROOT/Helpers/LLMHelper/main.cpp" \
  -I"$LLAMA/include" -I"$LLAMA/include/ggml" \
  -L"$LLAMA/lib" -lllama -lggml -lggml-base -lggml-cpu -lggml-blas -lggml-metal -lggml-rpc -lllama-common \
  -Wl,-rpath,@loader_path/../Frameworks

echo "==> 构建 UpdateHelper"
swiftc -O -swift-version 6 -target arm64-apple-macosx15.0 \
  "$ROOT/Helpers/UpdateHelper/main.swift" -o "$OUT/UpdateHelper"

# 校验产物
for h in OCRHelper LLMHelper UpdateHelper; do
  if [ ! -x "$OUT/$h" ]; then
    echo "error: $OUT/$h 未生成" >&2
    exit 1
  fi
  echo "    $(ls -lh "$OUT/$h" | awk '{print $9, $5}')"
done

echo "==> Helper 构建完成"
