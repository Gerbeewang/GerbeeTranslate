# AGENTS.md

## 每次修改后的强制流程

1. **验证**：改完代码必须做一次快速冒烟验证（见下方「本地冒烟检查」），至少保证编译通过；涉及翻译链路时按 `Docs/DEVELOPMENT.md` 用真实截图、真实 OCR 与真实模型验证。
2. **更新版本号**：每次代码改动都要按下方「版本号规则」更新版本号，并与本次改动一起同步进 Git。**这一步无需询问（大版本除外）。**
3. **自动同步 Git**：验证通过后立即把本次相关改动提交到本地 Git（`git add -A` 仅限本次改动的文件；不要提交 `Docs/icon_*.png` 等无关未跟踪文件时先确认），提交信息用中文或 conventional commit 均可，但必须准确描述改动。**这一步无需询问，直接执行。**
4. **询问 GitHub**：本地提交完成后，询问用户"是否推送到 GitHub？"，得到明确同意后才执行 `git push origin main`。未经确认不得 push，不得 force push，不得推送 tag 或创建 Release。

## 版本号规则

版本号格式为 `主版本.次版本.修订号`（`v0.0.0`），当前版本以 `GerbeeTranslate/Resources/Info.plist` 的 `CFBundleShortVersionString` 为准。

- **修 bug**：修订号（末尾）加 1，如 `1.1.4 → 1.1.5`。
- **加功能**：次版本（中间）加 1，如 `1.1.4 → 1.2.0`。
- **大版本更新**：是否升级主版本号由你判断并**先询问用户**，得到确认后再改。
- 每次升版本同时把 `CFBundleVersion`（构建号）加 1。

需要同步修改的位置（保持四处一致）：
- `GerbeeTranslate/Resources/Info.plist`（`CFBundleShortVersionString` + `CFBundleVersion`）
- `Helpers/OCRHelper/Info.plist`、`Helpers/LLMHelper/Info.plist`
- `project.yml` 三个 target 的 `CFBundleShortVersionString` 与 `CFBundleVersion`
- `README.md` 中硬编码的版本号（如下载文件名、构建命令）

版本号变更必须和代码改动放在同一个本地提交里。

> 如果验证失败，先修复再提交；不要提交半成品。若工作区有与本次修改无关的未提交内容，只提交本次相关文件，并在回复中说明。

## 本地冒烟检查

按改动范围由轻到重执行，优先选最快能证明改动有效的检查：

```bash
# 1) 仅改 Swift 业务逻辑时的快速编译检查
xcodebuild build -project GerbeeTranslate.xcodeproj -scheme GerbeeTranslate \
  -configuration Debug -derivedDataPath .build/DerivedData \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO | tail -5

# 2) 改了 Helper / 打包 / 版本相关，运行完整构建（会生成 DMG，不自动安装）
SIGN_MODE=adhoc bash Scripts/build_all.sh

# 3) 更新逻辑相关：签名 DMG 后跑 UpdateTests（完整流程见 Scripts/package_update.sh）
bash Scripts/package_update.sh
```

运行 App 手工验证时记得**完全退出旧进程再启动新构建**，并检查 `~/Library/Application Support/GerbeeTranslate/Logs/gerbee.log` 是否有报错。诊断 PNG（`diagnostics.captureImages`）只在验证时临时开启，验证后关闭。

## 工程约束速查

- **分发**：不得依赖 Apple Developer Program；`SIGN_MODE=adhoc`，本机 Ad-hoc 签名，构建产物为 `build/GerbeeTranslate-<版本>.dmg`（Universal 胖包），发布签名后生成 `GerbeeTranslate-<版本>-universal.dmg` 及兼容旧客户端的 `-arm64.dmg` 别名。
- **平台**：Universal 胖包（arm64 + x86_64），部署目标 macOS 15.0，Swift 6，Xcode 27.2。Apple Silicon 走 Metal/Core ML，Intel 走 CPU（ORT x86_64 固定 1.23.2 并用 `include-1.23` 编译）。
- **依赖**：HuggingFace 下载需代理；`Vendor/` 与模型权重不入库（见 `.gitignore`）。构建前若缺依赖，先运行 `bash Scripts/bootstrap_dependencies.sh`。
- **架构红线**（详见 `Docs/DEVELOPMENT.md`）：Helper 与主程序通过 stdin/stdout 逐行 JSON 通信，不监听端口；PP-OCRv6 字典必须从模型随附 `inference.yml` 提取；rec 预处理保持 BGR + `(x/255-0.5)/0.5`；llama.cpp 固定 b13068 新 API；当前不启用 GBNF grammar。
- **敏感信息**：`~/.gerbee-signing/` 私钥、`.env`、Keychain 中的 API Key 永不提交、不输出到日志或回复。
- **不要提交**：`build/`、`.build/`、`Vendor/`、`*.gguf`、`*.dmg`、`HANDOFF.md`、日志与本机截图。

## 提交与推送

- 只提交本次任务的改动，不夹带无关文件。
- 不创建或推送 tag、不修改 Release、不改写历史。
- 推送前确认当前分支为 `main` 且远端为 `origin`（`https://github.com/Gerbeewang/GerbeeTranslate.git`）。
