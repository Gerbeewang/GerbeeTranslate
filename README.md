# GerbeeTranslate

原生 macOS 截图翻译工具，面向 Apple Silicon。框选屏幕文字后，通过 OCR 和语言模型翻译，在原文位置显示译文。

A native macOS screenshot translator for Apple Silicon, with local OCR, local language models, and in-place translation overlays.

这是一个 **MIT 许可的早期源码版本**。仓库不包含 `Vendor/` 预编译依赖、模型权重或安装包。截图翻译已使用真实模型和真实软件界面验证；模型下载、文本模式及部分设置仍有待修复或回归的项目，详见 [验证记录与已知问题](Docs/VALIDATION.md)。

## 功能与使用

| 快捷键 | 功能 |
| --- | --- |
| Option + A | 框选截图 → OCR → 翻译 → 原文位置覆盖 |
| Option + T | 翻译当前选中文字，不调用 OCR；完整回归尚未完成 |
| Option + S | 优先读取选中文字，没有选中文字时进入截图；完整回归尚未完成 |

截图译文以无边框的局部覆盖显示，画布默认鼠标穿透，可继续操作下方软件。按住 **Option** 显示临时操作工具栏；也可从菜单选择“查看截图译文…”查看、复制完整译文。按 **Esc** 或选择“清除截图译文”关闭覆盖。

滚动、切换窗口或操作源界面时，旧覆盖会移除，以免错位；它不会持续跟踪界面或自动重译。需要翻译新内容时，再按 Option + A。

## 从源码构建

需要 Apple Silicon Mac、支持 Swift 6 的完整 Xcode，以及首次下载依赖时的网络连接。当前构建已使用 **Xcode 27.2** 验证；应用和两个 Helper 的部署目标均为 **macOS 15.0 / arm64**，尚未在 macOS 15 实机上做运行验证。仅安装 Command Line Tools 不足以完成整个 App 构建。

克隆仓库并进入项目目录后运行：

```bash
bash Scripts/bootstrap_dependencies.sh
SIGN_MODE=adhoc bash Scripts/build_all.sh
open build/GerbeeTranslate-1.0.0.dmg
```

在打开的 DMG 中，把 `GerbeeTranslate.app` 拖入“应用程序”，然后启动。**构建不会自动安装**；脚本生成 DMG 后会清理中间 `.app`，请通过 DMG 安装。

bootstrap 下载固定版本的构建工具和推理运行库到 `Vendor/`。依赖来源、版本和校验信息见 [依赖说明](Docs/DEPENDENCIES.md)。Xcode 工程由 `project.yml` 生成；完整构建脚本还负责嵌入 Helper、动态库、许可证及签名。

`SIGN_MODE=adhoc` 不需要 Apple Developer Program。若本机已有脚本识别的本地签名身份，会优先使用该身份，否则使用 Ad-hoc 签名；此方式不提供 Apple Developer ID 公证。首次启动的系统安全提示与权限授权需在本机完成。重新构建或更换签名身份后，可能需要重新授权。

## 首次配置

在“系统设置 → 隐私与安全性”中为安装后的应用开启屏幕录制和辅助功能权限。截图需要屏幕录制权限，读取其他应用的选中文字、窗口上下文及部分全局操作需要辅助功能权限。

模型需要单独准备，**源码和构建出的安装包均不附带模型**。当前真实截图主流程使用：

- OCR：PP-OCRv6 Medium。
- 本地语言模型：Qwen3.5-4B 的 `Qwen3.5-4B-Q4_K_M.gguf`。

设置中的 OCR 页提供模型文件夹或 `.gtocr` 包导入，本地 LLM 页提供 GGUF 文件导入。请使用与运行库兼容的模型；列出或允许导入不代表所有模型都经过实测。OCR 模型需要匹配的检测模型、识别模型及字符字典，PP-OCRv6 字典的特殊要求见 [开发指南](Docs/DEVELOPMENT.md)。

应用内也有模型下载入口，但当前仍存在重复任务、进度停留在 0、取消未有效停止任务、部分大小及哈希元数据不完整等问题，**下载流程尚未验收通过**。详细状态见 [验证记录](Docs/VALIDATION.md)。

## 本地数据与可选 API

选择本地引擎时，OCR 和语言模型推理均在本机 Helper 进程中执行，翻译文字和截图不会通过这条推理路径发送给远端服务。首次依赖下载、模型下载会访问相应托管服务。

选择 API 引擎时，OCR 仍在本地执行，识别出的文字或选中文字、翻译提示词会发送到你配置的 API 端点。启用“发送上下文到 API”时，还会附带应用名称、Bundle ID、窗口标题及适用的领域说明、术语等上下文；**当前该开关默认开启**，可在上下文设置中关闭。当前 API 翻译请求不包含截图图片。API Key 存在 macOS Keychain，普通配置文件保存端点、模型名称等设置。

模型、配置、缓存和日志保存在用户的 `~/Library/Application Support/GerbeeTranslate/`。删除 `.app` 不会删除这些数据。运行阶段日志写入 `Logs/gerbee.log`；日志和缓存可能包含模型路径、应用信息或错误详情，分享前请检查。诊断用截图和译文 PNG **默认关闭**，只有显式启用 `diagnostics.captureImages` 才会保存；OCR 处理仍会使用本地临时缓存。

## 开发与许可

- [开发指南](Docs/DEVELOPMENT.md)：架构、构建检查和已踩过的技术问题。
- [依赖说明](Docs/DEPENDENCIES.md)：固定版本与下载校验。
- [验证记录](Docs/VALIDATION.md)：真实测试范围、性能口径与待办。
- [MIT License](LICENSE) 与 [第三方声明](THIRD_PARTY_NOTICES.md)。模型及依赖继续遵循各自许可证。
