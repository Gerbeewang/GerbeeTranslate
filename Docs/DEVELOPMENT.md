# 开发指南

这是原生 macOS 工程，发布包为 Universal 胖包（Apple Silicon 原生 Metal 加速，Intel Mac 原生 x86_64 运行、LLM 走 CPU）。开始修改前，先阅读 [真实验证范围](VALIDATION.md)，使用真实截图、真实 OCR 和真实语言模型验证涉及翻译的改动。

## 工程与构建

| 目录或文件 | 职责 |
| --- | --- |
| `GerbeeTranslate/Core/` | 快捷键调度、文本输入、框选、截图和翻译流程 |
| `GerbeeTranslate/OCR/` | OCR 服务、模型发现与导入 |
| `GerbeeTranslate/LLM/` | 本地 LLM、API、提示词和结果解析 |
| `GerbeeTranslate/Context/` | 应用领域、窗口上下文和术语 |
| `GerbeeTranslate/UI/` | 原位覆盖、背景修补与译文排版 |
| `GerbeeTranslate/Settings/` | 设置页面 |
| `Helpers/` | OCRHelper 与 LLMHelper 的 C++ 源码 |
| `Scripts/` | 依赖准备、Helper 编译和完整打包 |
| `project.yml` | XcodeGen 工程定义 |

构建命令见 [README](../README.md)，固定依赖见 [DEPENDENCIES.md](DEPENDENCIES.md)。使用支持 Swift 6 的完整 Xcode；当前验证过 Xcode 27.2。Swift 主程序、两个 C++ Helper 与 UpdateHelper 都应为 `arm64 x86_64` 胖包，最低系统版本为 15.0。OCRHelper 的两个架构切片分别使用 `Vendor/ort-lib/include`（ORT 1.32）和 `Vendor/ort-lib/include-1.23`（ORT 1.23.2）编译后再 `lipo` 合并，接口调用保持 ORT 1.23+ 兼容（例如用 `SessionGetEpDeviceForInputs` 查询 EP，不用 1.24 才有的 `SessionGetEpDeviceForOutputs`）。LLMHelper 链接时不显式链接 `-lggml-metal`，Apple Silicon 上由 ggml 自动从 `Contents/Frameworks` 加载 arm64 的 `libggml-metal`，x86_64 上自动回退 CPU。

两个 Helper 使用 stdin/stdout 的逐行 JSON 请求响应协议，不为进程间通信监听网络端口。OCRHelper 使用 ONNX Runtime，LLMHelper 使用 llama.cpp。它们各自拥有生命周期，空闲退出会释放其模型和 GPU 资源；本地 LLM 的空闲时间可配置，默认 60 秒。

完整打包会把 Helper 放进 `Contents/Helpers/`，动态库放进 `Contents/Frameworks/`，并设置相对 rpath。只运行 Xcode 编译不等于完整安装包可用。`build_all.sh` 生成 DMG 后会移除中间 `.app`；安装需从 DMG 单独执行。

检查部署目标时可运行：

```bash
lipo -info build/helpers/OCRHelper build/helpers/LLMHelper build/helpers/UpdateHelper
xcrun vtool -show-build build/helpers/OCRHelper
xcrun vtool -show-build build/helpers/LLMHelper
```

应看到 `minos 15.0`。这个检查只能证明构建目标，不能代替 macOS 15 实机运行。

## 十条已验证的实现约束

### 1. PP-OCRv6 字典须与识别模型匹配

当前 Medium 识别模型输出维度为 18710：blank、18708 个字符和一个空格。曾使用只有 10239 项的通用 `ppocrv6_dict.txt`，导致解码乱码。应从**该模型随附**的 `inference.yml` 中提取完整 `character_dict`，并按 `use_space_char` 约定追加空格。相关实现位于 `OCRModelRegistry.extractDictionary()`；切换模型时重新核对维度，不套用固定字典。

### 2. rec 预处理必须归一化

当前 PaddleOCR 识别路径使用 BGR 顺序，并将像素转换为 `(x / 255 - 0.5) / 0.5`，再组成模型所需张量。不要仅因 `inference.yml` 的预处理段未列出 NormalizeImage，就省略识别预处理；也不要擅自转换为 RGB。

### 3. det 使用 Core ML，rec 保留 CPU 路径

当前 Medium 模型的实测支持这一取舍：det 能利用 Core ML，rec 输入较小，Core ML 增加的加载成本未带来足够收益。判断后端时应看图分区、节点接管及实际推理信息；输出张量报告 CPU 并不能单独证明整张图都在 CPU 上运行。测试其他模型时重新测量。

### 4. llama.cpp b13068 使用新 API

该固定版本导出 `llama_batch_ext_init`、`llama_batch_ext_add_token`、`llama_batch_ext_set_pos`、`llama_batch_ext_set_output_logits`、`llama_process` 和 `llama_batch_ext_free`。旧的 `llama_batch_init`、`llama_batch_free`、`llama_decode`、`llama_batch_get_one` 及 `llama_model_params.use_mmap` 不适用于当前版本。升级时必须同步匹配头文件、动态库及 Helper 调用，不能混用版本。

### 5. 当前不启用 GBNF grammar

曾在 b13068 接受多字节中文 token 时复现 grammar 异常并导致 Helper 进程崩溃。当前通过提示词要求 JSON，再由 `TranslationParser` 容错解析。模型遗漏或合并 ID 时，需要真实重译恢复对应关系，不能用原文占位冒充译文。这是当前固定版本下的决策，不代表其他 llama.cpp 版本均有同样问题。

### 6. Qwen 推理模板需要抑制额外思考输出

当前 Qwen3.5 路径会在 assistant 起始处追加空思考块 `<think>\n\n</think>\n\n`，避免 `<think>` 内容消耗翻译输出预算。这里使用的 `llama_chat_apply_template` 接口没有提供所需的 Jinja `enable_thinking=false` 变量入口。该策略依赖模板，导入其他模型时不能假设通用有效。

### 7. 长提示词按容量分块 prefill

当前 `n_batch` 为 512，提示词超过批容量时需要分块提交给 `llama_batch_ext`。一次塞入完整长提示词会触发容量错误。修改上下文长度、术语或领域提示时，验证超过单批容量的真实输入。

### 8. stdout 只用于协议

llama.cpp 日志若进入 stdout，会破坏 Helper 的 JSON 响应流。保持 `llama_log_set` 日志回调写入 stderr；其他调试输出也应走 stderr。不要为了调试在响应前后打印非 JSON 内容。

### 9. Swift 6 并发边界必须显式

当前工程设置 `SWIFT_STRICT_CONCURRENCY: minimal`，仍需保持 AppKit / SwiftUI 更新在 MainActor，并将上下文快照传给非隔离工作。`HelperResponse` 对 `[String: Any]` 使用 `@unchecked Sendable`，需要人工维护线程安全边界；选择结果等跨任务数据应符合 `Sendable`。Accessibility 的 `AXValueType(rawValue:)` 返回 Optional，调用前需处理有效值，不能把原始值和类型混用。

### 10. 签名身份会影响 TCC 授权

Ad-hoc 产物变化或签名身份变化后，旧的屏幕录制、辅助功能授权可能不再匹配新 App。应检查当前安装的产物、签名和真实权限调用，不能仅凭系统设置中的旧开关判断。稳定的本地签名身份可用于开发，但不代表 Apple Developer ID 公证；不要提交开发者的证书、私钥或本机授权数据库。

## 原位覆盖与全屏行为

框选窗口使用非激活 NSPanel，并设置适合全屏 Space 的 collection behavior。不要为了显示框选而无条件激活主 App，否则可能切走用户正在翻译的全屏软件。涉及多屏时，区分 AppKit 全局坐标、屏幕局部坐标、截图像素坐标与主屏顶部参考线。

单次截图把连续正文合并为段落，保留每个原始 OCR 区域供背景修补。排版使用 TextKit 测量每段的实际高度，避开同栏下方的文字。原位选择和位图输出共用相同的文本容器，文档视图采用以截图左上角为原点的像素坐标。请保留对文本存储的强引用，重译后同时更新文本和命中范围。

单次截图译文可直接拖选复制。实时滚动翻译的画布保持鼠标穿透，临时操作工具栏使用独立 Panel。源界面变化会让覆盖失效，异步 OCR 或翻译返回时需同时检查任务序号和展示 generation，防止旧结果重新出现。移除覆盖时也要清理事件监听和延时任务。

背景修补按纯色、四点双线性渐变、边缘颜色模糊填充分支处理。采样读取不可变的原始图，排除原文框，并保持工作量随处理区域像素数增长；不要恢复为每像素遍历全部采样点的实现。最终画布保留局部 patch 之外的透明区域，避免覆盖整个软件界面。

## 运行验证与日志

验证截图改动时，重新构建、从 DMG 安装并启动，再用截图快捷键（默认 ⌃⇧Q）完成“框选 → OCR → 翻译 → 原文位置覆盖”。确认译文与文字框对应，检查同一行 OCR 片段、选区边缘裁切、全屏、取消和界面变化后的失效处理。编译成功与单独 Helper 成功不能替代这条真实 UI 链路。

阶段日志位于用户应用支持目录中的 `GerbeeTranslate/Logs/gerbee.log`。可通过同一 trace 关联截图、OCR、翻译、渲染阶段及耗时。诊断 PNG 默认关闭；仅在需要检查真实图片时显式开启 `diagnostics.captureImages`，测试结束后关闭。提交问题或 PR 时使用已脱敏的必要片段，不提交个人屏幕截图、完整日志、模型缓存或本机交接文件。
