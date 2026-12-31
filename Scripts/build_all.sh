#!/bin/bash
# 完整构建流程：Helper → Xcode 工程 → GerbeeTranslate.app → 签名 → DMG
#
# 签名模式（SIGN_MODE）：
#   adhoc       本地开发签名 / Ad-hoc，无需 Apple Developer Program（默认）
#   developerid 使用 Developer ID 证书（需付费开发者账号）
#   none        不签名
#
# 公证（NOTARIZE=1）仅在 developerid 模式下可用，需要付费开发者账号。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_NAME="GerbeeTranslate"
BUNDLE_ID="com.gerbee.GerbeeTranslate"
VERSION="$(plutil -extract CFBundleShortVersionString raw GerbeeTranslate/Resources/Info.plist)"
BUILD_DIR="$ROOT/build"
XCODEGEN="$ROOT/Vendor/tools/xcodegen/bin/xcodegen"
# 使用隐藏目录：LaunchServices 不索引以 "." 开头的路径，
# 否则编译产物中的 .app 会在 Launchpad 里显示成重复图标。
DERIVED="$ROOT/.build/DerivedData"
SIGN_MODE="${SIGN_MODE:-adhoc}"
NOTARIZE="${NOTARIZE:-0}"
IDENTITY="${IDENTITY:-}"

echo "═══════════════════════════════════════════════"
echo " GerbeeTranslate 构建  v${VERSION}  (签名模式: ${SIGN_MODE})"
echo "═══════════════════════════════════════════════"

# ── 1. Helper ────────────────────────────────────────────────
echo ""
echo "[1/6] 构建 Helper 运行时"
bash "$ROOT/Scripts/build_helpers.sh"

# ── 2. Xcode 工程 ────────────────────────────────────────────
echo ""
echo "[2/6] 生成 Xcode 工程"
if [ ! -x "$XCODEGEN" ]; then
  echo "error: 找不到 XcodeGen（$XCODEGEN）" >&2
  exit 1
fi
"$XCODEGEN" generate --spec "$ROOT/project.yml" --project "$ROOT" >/dev/null
echo "    GerbeeTranslate.xcodeproj"

# ── 3. 编译 App ──────────────────────────────────────────────
echo ""
echo "[3/6] 编译 GerbeeTranslate.app"
xcodebuild build \
  -project "$ROOT/GerbeeTranslate.xcodeproj" \
  -scheme "$APP_NAME" \
  -configuration Release \
  -derivedDataPath "$DERIVED" \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  | tail -5

APP="$DERIVED/Build/Products/Release/$APP_NAME.app"
if [ ! -d "$APP" ]; then
  echo "error: 未生成 $APP" >&2
  exit 1
fi

# ── 4. 打包运行时库 ───────────────────────────────────────────
echo ""
echo "[4/6] 嵌入 OCR / LLM 运行时"
FRAMEWORKS="$APP/Contents/Frameworks"
HELPERS="$APP/Contents/Helpers"
mkdir -p "$FRAMEWORKS" "$HELPERS"

cp -f "$BUILD_DIR/helpers/OCRHelper" "$HELPERS/OCRHelper"
cp -f "$BUILD_DIR/helpers/LLMHelper" "$HELPERS/LLMHelper"
cp -f "$BUILD_DIR/helpers/UpdateHelper" "$HELPERS/UpdateHelper"
chmod +x "$HELPERS"/*

# ONNX Runtime（arm64=1.32.0 + x86_64=1.23.2 的 Universal 二进制，install_name 统一为 libonnxruntime.1.dylib）
cp -f "$ROOT/Vendor/ort-lib/lib/libonnxruntime.1.32.0.dylib" "$FRAMEWORKS/libonnxruntime.1.dylib"
ln -sf libonnxruntime.1.dylib "$FRAMEWORKS/libonnxruntime.dylib"

# llama.cpp 全套（7 个核心库为 arm64+x86_64 胖包；libggml-metal 仅含 arm64，由 arm64 后端动态加载）
for f in libllama.1.1.1 libllama-common.1.1.1 libggml.1.2.0 libggml-base.1.2.0 \
         libggml-cpu.1.2.0 libggml-blas.1.2.0 libggml-metal.1.2.0 libggml-rpc.1.2.0; do
  cp -f "$ROOT/Vendor/llama-lib/lib/$f.dylib" "$FRAMEWORKS/"
done
for spec in "libllama:1.1.1" "libllama-common:1.1.1" "libggml:1.2.0" "libggml-base:1.2.0" \
            "libggml-cpu:1.2.0" "libggml-blas:1.2.0" "libggml-metal:1.2.0" "libggml-rpc:1.2.0"; do
  base="${spec%%:*}"; ver="${spec#*:}"
  ln -sf "$base.$ver.dylib" "$FRAMEWORKS/$base.1.dylib"
  ln -sf "$base.1.dylib" "$FRAMEWORKS/$base.dylib"
done

# 许可证
mkdir -p "$APP/Contents/Resources/Licenses"
cp -f "$ROOT/Vendor/ort-lib/LICENSE.onnxruntime" "$APP/Contents/Resources/Licenses/"
cp -f "$ROOT/Vendor/ort-lib/ThirdPartyNotices.onnxruntime.txt" "$APP/Contents/Resources/Licenses/"
cp -f "$ROOT/Vendor/llama-lib/LICENSE.llama.cpp" "$APP/Contents/Resources/Licenses/"
cp -f "$ROOT/ThirdParty/KeyboardShortcuts-LICENSE" "$APP/Contents/Resources/Licenses/"
cp -f "$ROOT/LICENSE" "$APP/Contents/Resources/Licenses/GerbeeTranslate-LICENSE"

# 图标：把 PNG 打成 icns，供 CFBundleIconFile 使用
ICONSET="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
SRC="$ROOT/GerbeeTranslate/Resources/Assets.xcassets/AppIcon.appiconset"
for s in 16 32 128 256 512; do
  cp "$SRC/icon_${s}x${s}.png" "$ICONSET/icon_${s}x${s}.png"
  cp "$SRC/icon_${s}x${s}@2x.png" "$ICONSET/icon_${s}x${s}@2x.png"
done
cp "$SRC/icon_1024.png" "$ICONSET/icon_512x512@2x.png" 2>/dev/null || true
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null || \
  echo "    (icns 生成跳过，Assets 中的 AppIcon 已可用)"

echo "    Helper: $(ls "$HELPERS" | tr '\n' ' ')"
echo "    Frameworks: $(ls "$FRAMEWORKS"/*.dylib 2>/dev/null | wc -l | tr -d ' ') 个 dylib"

# 校验胖包切片：主程序、3 个 Helper 与核心运行库必须同时包含 arm64 与 x86_64
for bin in "$APP/Contents/MacOS/$APP_NAME" "$HELPERS/OCRHelper" "$HELPERS/LLMHelper" "$HELPERS/UpdateHelper" \
           "$FRAMEWORKS/libonnxruntime.1.dylib" \
           "$FRAMEWORKS/libllama.1.1.1.dylib" "$FRAMEWORKS/libllama-common.1.1.1.dylib" \
           "$FRAMEWORKS/libggml.1.2.0.dylib" "$FRAMEWORKS/libggml-base.1.2.0.dylib" \
           "$FRAMEWORKS/libggml-cpu.1.2.0.dylib" "$FRAMEWORKS/libggml-blas.1.2.0.dylib" "$FRAMEWORKS/libggml-rpc.1.2.0.dylib"; do
  archs="$(lipo -archs "$bin")"
  [[ "$archs" == *arm64* && "$archs" == *x86_64* ]] || { echo "error: $bin 不是 Universal 胖包 ($archs)" >&2; exit 1; }
done
echo "    Universal 架构校验通过（arm64 + x86_64）"

# ── 5. 签名 ──────────────────────────────────────────────────
echo ""
echo "[5/6] 签名（${SIGN_MODE}）"
case "$SIGN_MODE" in
  adhoc)
    # Ad-hoc 签名（`-`）每次构建都会产生新的 CDHash，而 TCC（屏幕录制 / 辅助功能）
    # 的授权记录绑定 CDHash，因此重编译后系统会把应用视为「另一个应用」而使授权失效。
    # 优先使用本地自签名证书（身份固定），授权在重编译后依然保留。
    if [ -z "$IDENTITY" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q "GerbeeTranslate Local Signing"; then
      IDENTITY="GerbeeTranslate Local Signing"
    fi
    if [ "$IDENTITY" = "-" ]; then
      echo "    使用 Ad-hoc 签名（未经 Apple 公证）"
      SIGN_ARGS=(-s - --force --timestamp=none)
    elif [ -n "$IDENTITY" ]; then
      echo "    使用本地签名证书：${IDENTITY}（TCC 授权在重编译后保留）"
      SIGN_ARGS=(-s "$IDENTITY" --force --timestamp=none)
    else
      echo "    未找到本地证书，使用纯 Ad-hoc 签名（每次重编译需重新授权）"
      SIGN_ARGS=(-s - --force --deep --timestamp=none)
    fi
    ;;
  developerid)
    if [ -z "$IDENTITY" ]; then
      echo "error: developerid 模式需要设置 IDENTITY 环境变量" >&2
      exit 1
    fi
    SIGN_ARGS=(-s "$IDENTITY" --force --options runtime --timestamp)
    ;;
  none)
    SIGN_ARGS=()
    ;;
  *)
    echo "error: 未知的 SIGN_MODE: $SIGN_MODE" >&2
    exit 1
    ;;
esac

if [ ${#SIGN_ARGS[@]} -gt 0 ]; then
  # 自内向外签名：先 dylib，再 Helper，最后 App
  for dylib in "$FRAMEWORKS"/*.dylib; do
    [ -L "$dylib" ] && continue
    codesign "${SIGN_ARGS[@]}" "$dylib"
  done
  for h in "$HELPERS"/*; do
    codesign "${SIGN_ARGS[@]}" "$h"
  done
  codesign "${SIGN_ARGS[@]}" "$APP"
  echo "    已签名"
  codesign --verify --deep --strict "$APP"
  echo "    签名校验通过"
else
  echo "    跳过签名"
fi

# ── 6. DMG ───────────────────────────────────────────────────
echo ""
echo "[6/6] 生成 DMG"
DMG="$BUILD_DIR/$APP_NAME-$VERSION.dmg"
# 暂存目录放在系统临时目录下：若放在工程目录里，macOS 的 LaunchServices
# 会把其中的 .app 副本也索引进 Launchpad，导致同一个应用出现多个图标。
STAGE="$(mktemp -d)/$APP_NAME-stage"
rm -rf "$DMG"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
# Applications 快捷方式，方便用户拖拽安装
ln -s /Applications "$STAGE/Applications"

cat > "$STAGE/安装说明.txt" <<'TXT'
GerbeeTranslate 安装说明
========================

1. 把 GerbeeTranslate.app 拖到 Applications 文件夹。
2. 首次启动时，在「系统设置 → 隐私与安全性」中授权：
   • 屏幕录制（截图 OCR 翻译必需）
   • 辅助功能（读取选中文字时需要）
3. 默认快捷键（可在「设置 → 常规」调整）：
   Control + Shift + W  翻译当前选中文字
   Control + Shift + Q  截图区域翻译
   Control + Shift + I  打开文本翻译输入框
   Control + Shift + L  开始或停止实时翻译
   Control + Shift + J  打开 AI 对话

说明：
• 支持 Apple Silicon（arm64）与 Intel（x86_64）芯片，应用部署目标为 macOS 15.0。
  Apple Silicon 使用 Metal GPU 加速；Intel 芯片使用 CPU 推理（不支持 Metal 加速，速度相对较慢）。
• 本地 OCR 和语言模型在本机推理。切换到 API 模式会向所选服务发送待处理文字。
• 安装包不附模型权重。请在设置中导入模型或配置支持的 API。
• 设置 → 检查更新 → 一键更新，可自动安装新版并重启。
• 模型文件保存在 ~/Library/Application Support/GerbeeTranslate/，删除应用不会删除模型。
TXT

if [ "$SIGN_MODE" != "developerid" ] || [ "$NOTARIZE" != "1" ]; then
  cat >> "$STAGE/安装说明.txt" <<'TXT'

此构建未经过 Apple 公证。首次尝试启动后，macOS 可能会提示无法验证开发者。
请先核对发布页的 SHA-256。确认来源可信后，可查看 Apple 的单个应用打开说明：
https://support.apple.com/zh-cn/102445
TXT
fi

hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$(dirname "$STAGE")"   # 清理暂存目录，避免残留 .app 被索引
echo "    $DMG"
echo "    大小: $(du -h "$DMG" | awk '{print $1}')"

# 可选公证（需要付费开发者账号）
if [ "$NOTARIZE" = "1" ]; then
  if [ "$SIGN_MODE" != "developerid" ]; then
    echo "    跳过公证：需要 developerid 签名模式与付费开发者账号"
  else
    echo "    提交公证…"
    xcrun notarytool submit "$DMG" --keychain-profile "${NOTARY_PROFILE:-default}" --wait
    xcrun stapler staple "$DMG"
    echo "    公证完成"
  fi
fi

# 删除编译产物中的 .app：LaunchServices 会索引工程目录下任何 .app（含隐藏目录），
# 导致 Launchpad 出现与 /Applications 中重复的图标。完整应用已在 DMG 中，产物无需保留。
rm -rf "$APP"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
  "$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
fi

echo ""
echo "═══════════════════════════════════════════════"
echo " 构建完成"
echo "   App: 已清理编译产物（完整应用在 DMG 中）"
echo "   DMG: $DMG"
echo "═══════════════════════════════════════════════"
