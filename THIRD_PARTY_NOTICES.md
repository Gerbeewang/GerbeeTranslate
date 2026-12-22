# 第三方组件声明

GerbeeTranslate 自有代码采用 [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE)。第三方组件的原始版权及许可声明继续适用；本文件是依赖索引，不替代各组件的完整许可证。

## 固定依赖

| 组件 | 版本 | 用途 | 许可证 | 完整声明位置 |
| --- | --- | --- | --- | --- |
| ONNX Runtime | 1.32.0 | OCR 推理，CPU / Core ML Execution Provider | MIT，另附内部第三方声明 | bootstrap 后的 `Vendor/ort-lib/LICENSE.onnxruntime` 和 `ThirdPartyNotices.onnxruntime.txt` |
| llama.cpp | b13068 | 本地 GGUF 推理、Metal 后端 | MIT | bootstrap 后的 `Vendor/llama-lib/LICENSE.llama.cpp` |
| XcodeGen | 2.49.0 | 从 `project.yml` 生成 Xcode 工程 | MIT | bootstrap 后的 `Vendor/tools/xcodegen/LICENSE` |
| KeyboardShortcuts | 2.4.0 | macOS 快捷键设置与注册 | MIT | [ThirdParty/KeyboardShortcuts-LICENSE](ThirdParty/KeyboardShortcuts-LICENSE) |

ONNX Runtime 的版权归 Microsoft Corporation；llama.cpp 的版权声明署名 The ggml authors；XcodeGen 的版权声明署名 Yonas Kolb；KeyboardShortcuts 的版权声明署名 Sindre Sorhus。具体年份、权利及条件以各完整许可证为准。

预编译运行库及 XcodeGen 不提交到此源码仓库，由 bootstrap 下载并保留上游声明。来源和校验信息见 [依赖说明](Docs/DEPENDENCIES.md)。KeyboardShortcuts 由 Swift Package Manager 获取，项目固定使用 2.4.0。

## 构建产物中的声明

完整构建脚本把以下文件放入 App 的 `Contents/Resources/Licenses/`：

- GerbeeTranslate 的 MIT + NO CLAUDE (MITNC-1.0) 许可证。
- ONNX Runtime 的 MIT 许可证及其内部第三方声明。
- llama.cpp 的 MIT 许可证。
- KeyboardShortcuts 的 MIT 许可证。

XcodeGen 仅用于生成工程，不嵌入 App；其许可证保留在下载的工具目录中。重新分发第三方工具或运行库时，应一并保留相应版权及许可文件。

## 模型与平台框架

模型权重不包含在源码仓库或默认构建产物中。应用支持下载或导入模型，模型权重、配置、字符字典等应按各自发布仓库的许可使用；应用的 MITNC-1.0 许可不会改变这些许可。目录中的模型许可字段只是索引，具体以对应模型版本的发布声明为准。

AppKit、SwiftUI、ScreenCaptureKit、Core ML、Accelerate、Metal 等 Apple 平台框架由系统及 SDK 提供，不作为本仓库的第三方二进制分发。
