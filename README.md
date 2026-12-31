# GerbeeTranslate

原生 macOS 截图翻译工具，提供 **Universal 胖包**（同时支持 Apple Silicon 与 Intel Mac）。框选屏幕文字后，通过 OCR 和语言模型翻译，在原文位置显示译文。

A native macOS screenshot translator for Apple Silicon and Intel Macs, with local OCR, local language models, and in-place translation overlays.

这是一个 **MIT + NO CLAUDE License (MITNC-1.0) 许可的早期版本**。GitHub Releases 提供通用（Universal）DMG 安装包。项目使用真实截图和模型验证了截图翻译与实时增量翻译，仍有待修复或回归的项目。 [验证记录与已知问题](Docs/VALIDATION.md)

## 下载与安装

下载最新版 `GerbeeTranslate-1.4.0-universal.dmg` 后打开镜像（`GerbeeTranslate-1.4.0-arm64.dmg` 为同一胖包的兼容别名），将 `GerbeeTranslate.app` 拖入「应用程序」，然后按下方的首次配置授权、导入模型或配置 API。安装包包含推理运行库，模型权重需单独获取。 [最新版](https://github.com/Gerbeewang/GerbeeTranslate/releases/latest) · [国内镜像](http://www.gerbee.top:18888/mirror/) · [发布记录](https://github.com/Gerbeewang/GerbeeTranslate/releases)

从 **v1.1.4** 起，点击设置窗口左下角、常规页或菜单栏中的「检查更新」。有新版时，点「一键更新」即可下载、校验、安装并自动重启。下载期间可取消。更新只替换应用包，保留已安装的模型、API 配置、翻译历史和快捷键。从 **v1.2.0** 起，检查与下载更新优先连接 GitHub，超过 10 秒无响应或失败时自动切换至国内镜像站（`http://www.gerbee.top:18888/mirror/Gerbeewang/GerbeeTranslate/`），并强制校验 `SHA256SUMS.txt` 与发布签名。

v1.1.3 及更早的版本需要先手动安装一次新版。请从有写入权限的文件夹运行应用，不能直接在 DMG 内更新。公开包使用 Ad-hoc 签名，macOS 可能要求重新授权辅助功能或屏幕录制。

公开安装包采用 Ad-hoc 签名，未经 Apple 公证。首次启动时 macOS 可能要求手动确认。请按 Release 附带的 `SHA256SUMS.txt` 核对下载文件，并查看 Apple 的打开说明。 [Apple 支持](https://support.apple.com/zh-cn/102445)

## 功能与使用

| 快捷键 | 功能 |
| --- | --- |
| ⌃⇧Q | 框选截图 → OCR → 翻译 → 原文位置覆盖 |
| ⌃⇧W | 翻译当前选中文字，不调用 OCR |
| ⌃⇧I | 打开文本翻译窗口，选择语言和模型后按回车翻译 |
| ⌃⇧L | 开始或停止实时滚动翻译，在当前窗口内框选监测区域 |
| ⌃⇧J | 打开独立 AI 对话，直接问问题并连续追问 |

⌃⇧ 表示 Control + Shift。上表为当前源码的默认值，可在「设置 → 常规」修改。升级时会替换旧默认快捷键，自定义组合会保留。

截图译文会覆盖在原文位置。密集正文按段落换行，双栏文档分栏排版。需要复制时，可直接在原位操作。

- 在段落内拖选文字后按 **⌘C**，或单击选中整段后按 **⌘C**。
- 在译文上点右键，可复制所选文字、本段或全部译文，也可打开详情继续追问。
- 按住 **Option** 显示临时工具栏，按 **Esc** 清除覆盖，恢复操作下方软件。
- 如果放大字体后译文超出屏幕底部，在译文区域内滚动即可阅读剩余内容。

滚动原页面、切换应用或操作源界面时会移除单次截图覆盖，以免错位。需要翻译新内容时，再按 ⌃⇧Q。

划词翻译时，可在浮窗顶部切换目标语言，应用会用同一段原文重新翻译。划词和截图分别记住上次选择的语言，选择「自动」可恢复自动判断。

在文本翻译窗口内，Shift + 回车插入换行。「最近记录」保留最近 30 条以内的结果，可从窗口清除。手动输入沿用现有语言和模型配置，并尝试在窗口打开前识别源应用和专业领域。

实时滚动翻译只监测框选时的源窗口。滚动时默认每秒采集，已翻译文字移动到新位置时复用译文，新文字才发给模型。在控制条上可暂停、继续、切换语言或模型、清空缓存和停止。常规设置中可调整监测间隔和全局快捷键。

AI 对话可以随时打开。输入例如「目标在项目管理里是什么意思？」并按回车发送，然后直接追问。对话支持本地模型和 API。使用 API 时，会把你输入的内容和最近对话发给所选服务；窗口不主动读取屏幕、选中文字或剪贴板。

在截图详情、实时「选择译文」和文本结果中，分段菜单包含复制、查看原文、重译、解释和继续提问。追问窗口可临时切换模型，本次任务结束时会清除临时对话。

## 从源码构建

可以在 Apple Silicon 或 Intel Mac 上构建，需要支持 Swift 6 的完整 Xcode，以及首次下载依赖时的网络连接。当前构建已使用 **Xcode 27.2** 验证；应用和三个 Helper 的部署目标均为 **macOS 15.0**，产物为包含 **arm64 + x86_64** 的 Universal 胖包，尚未在 macOS 15 实机上做运行验证。仅安装 Command Line Tools 不足以完成整个 App 构建。

运行时差异：Apple Silicon 上本地 LLM 使用 Metal GPU 加速、OCR det 使用 Core ML；Intel Mac 上官方预编译运行库不提供 Metal 后端，本地 LLM 自动使用 CPU（Accelerate）推理，OCR 仍优先 Core ML（不可用时回退 CPU）。

克隆仓库并进入项目目录后运行：

```bash
bash Scripts/bootstrap_dependencies.sh
SIGN_MODE=adhoc bash Scripts/build_all.sh
open build/GerbeeTranslate-1.4.0.dmg
```

在打开的 DMG 中，把 `GerbeeTranslate.app` 拖入“应用程序”，然后启动。**构建不会自动安装**；脚本生成 DMG 后会清理中间 `.app`，请通过 DMG 安装。

bootstrap 下载固定版本的构建工具和推理运行库到 `Vendor/`。依赖来源、版本和校验信息见 [依赖说明](Docs/DEPENDENCIES.md)。Xcode 工程由 `project.yml` 生成；完整构建脚本还负责嵌入 Helper、动态库、许可证及签名。

### 发布支持一键更新的版本

维护者在发布机器上构建公开 DMG 后，运行 `bash Scripts/package_update.sh`。将输出目录中的 `GerbeeTranslate-<版本号>-universal.dmg`、`GerbeeTranslate-<版本号>-arm64.dmg`（同一胖包的兼容别名，供 1.3.x 及更早客户端更新）、各自的 `.sig` 签名文件和 `SHA256SUMS.txt` 一起上传到 GitHub Releases，以 `v主版本.次版本.修订号` 标记为最新正式版。客户端核对下载大小、GitHub 返回的 SHA-256、独立的 Ed25519 签名及应用标识和版本。缺少签名的版本不能在应用内安装。

签名私钥保存在发布机器的 `~/.gerbee-signing/GerbeeTranslate-updates.ed25519`，应单独安全备份，切勿上传或随包分发。独立分支若要自建更新源，可在自己的发布机器上用 `swift Scripts/sign_update.swift --generate-key` 生成专属密钥，并在首次发布前替换内置公钥及 GitHub 仓库地址。日常构建不需要私钥。

`SIGN_MODE=adhoc` 不需要 Apple Developer Program。若本机已有脚本识别的本地签名身份，会优先使用该身份，否则使用 Ad-hoc 签名；此方式不提供 Apple Developer ID 公证。首次启动的系统安全提示与权限授权需在本机完成。重新构建或更换签名身份后，可能需要重新授权。

## 首次配置

在“系统设置 → 隐私与安全性”中为安装后的应用开启屏幕录制和辅助功能权限。截图需要屏幕录制权限，读取其他应用的选中文字、窗口上下文及部分全局操作需要辅助功能权限。

模型需要单独准备，**源码和构建出的安装包均不附带模型**。当前真实截图主流程使用：

- OCR：PP-OCRv6 Medium。
- 本地语言模型：Qwen3.5-4B 的 `Qwen3.5-4B-Q4_K_M.gguf`。

设置中的 OCR 页提供模型文件夹或 `.gtocr` 包导入，本地 LLM 页提供 GGUF 文件导入。请使用与运行库兼容的模型；列出或允许导入不代表所有模型都经过实测。OCR 模型需要匹配的检测模型、识别模型及字符字典，PP-OCRv6 字典的特殊要求见 [开发指南](Docs/DEVELOPMENT.md)。

也可以在设置中下载模型。内置目录固定了下载版本，下载完成后会核对文件大小和 SHA-256。已在部分模型上实测下载、取消与重试，覆盖范围见 [验证记录](Docs/VALIDATION.md)。

## 本地数据与可选 API

选择本地引擎时，OCR 和语言模型推理均在本机 Helper 进程中执行，翻译文字和截图不会通过这条推理路径发送给远端服务。首次依赖下载、模型下载会访问相应托管服务。点击「检查更新」会请求 GitHub 的最新正式版信息，选择「一键更新」后才下载签名和安装包。更新过程不会上传截图或译文。

选择 API 引擎时，默认仍先在本地执行 OCR，仅将识别出的文字或选中文字与翻译提示词发送到你配置的 API 端点（不上传截图）。如果你在单个 API 配置中显式开启了**「支持视觉识图（截图直传图片）」**，单次截图翻译会跳过本地 ONNX OCR，仅使用系统 Apple Vision 定位文字框，并将带编号标框的截图直接发送给所选多模态 API 识图并翻译（保留像素级原位覆盖，同时识别准确度更高、本地资源占用更低）；实时滚动翻译仍使用本地 OCR 增量缓存。启用“发送上下文到 API”时，还会附带应用名称、Bundle ID、窗口标题及适用的领域说明、术语等上下文；**当前该开关默认开启**，可在上下文设置中关闭。API Key 存在 macOS Keychain，普通配置文件保存端点、模型名称等设置。

模型、配置、手动翻译记录、缓存和日志保存在用户的 `~/Library/Application Support/GerbeeTranslate/`。删除 `.app` 不会删除这些数据。运行阶段日志写入 `Logs/gerbee.log`；日志和缓存可能包含模型路径、应用信息或错误详情，分享前请检查。诊断用截图和译文 PNG **默认关闭**，只有显式启用 `diagnostics.captureImages` 才会保存；OCR 处理仍会使用本地临时缓存。

## 开发与许可

如果 GerbeeTranslate 对你有帮助，可以在设置侧栏「智能上下文」下方打开「请作者喝杯咖啡」，查看微信支付和支付宝收款码。App 菜单也提供这个入口。

- [开发指南](Docs/DEVELOPMENT.md)：架构、构建检查和已踩过的技术问题。
- [依赖说明](Docs/DEPENDENCIES.md)：固定版本与下载校验。
- [验证记录](Docs/VALIDATION.md)：真实测试范围、性能口径与待办。
- [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) 与 [第三方声明](THIRD_PARTY_NOTICES.md)。模型及依赖继续遵循各自许可证。
