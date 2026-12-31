# 构建依赖

源码仓库不包含第三方二进制依赖或模型权重。在 macOS 上安装 Xcode 并选择其命令行工具后，在仓库根目录执行：

```bash
./Scripts/bootstrap_dependencies.sh
SIGN_MODE=adhoc ./Scripts/build_all.sh
```

脚本使用系统自带的 `curl`、`shasum`、`tar`、`unzip`、`ditto`、`install_name_tool` 和 Xcode 的 `lipo`。下载官方 macOS 预编译库并用 `lipo` 合并为 Universal（arm64 + x86_64）胖包，不需要另外下载 Metal Toolchain 来编译 llama.cpp 着色器。

由于 ONNX Runtime 从 1.24 起停止发布 macOS x86_64 预编译包，而 llama.cpp 官方 `macos-x64` 包不带 `libggml-metal`，胖包采用分架构组合：

- **arm64 切片**：OCR 链接 ORT **1.32.0**（头文件在 `Vendor/ort-lib/include`），LLM 使用 CPU + Metal（`libggml-metal` 为 arm64 动态库，运行时由 ggml 后端加载器按需加载）。
- **x86_64 切片**：OCR 单独用 `Vendor/ort-lib/include-1.23` 头文件链接 ORT **1.23.2**（最后一个提供官方 x86_64 包的版本），LLM 使用 CPU + Accelerate（不链接 `libggml-metal`）。
- 两个 ORT 切片各自的 `LC_ID_DYLIB` 统一改为 `@rpath/libonnxruntime.1.dylib`（x86_64 切片的 `compatibility version` 设为 `0.0.0`）后用 `lipo` 合并成一个 `libonnxruntime.1.32.0.dylib`，由 dyld 在运行时按进程架构自动选择对应切片；7 个核心 llama 动态库直接 `lipo` 合并。

## 固定版本与来源

| 依赖 | 固定版本 | 官方下载 | 用途 |
| --- | --- | --- | --- |
| ONNX Runtime (arm64) | 1.32.0 | [osx-arm64 归档](https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/onnxruntime-osx-arm64-1.32.0.tgz) | arm64 OCR 的 CPU / Core ML 推理 |
| ONNX Runtime (x86_64) | 1.23.2 | [osx-x86_64 归档](https://github.com/microsoft/onnxruntime/releases/download/v1.23.2/onnxruntime-osx-x86_64-1.23.2.tgz) | x86_64 OCR 的 CPU / Core ML 推理 |
| llama.cpp (arm64) | b13068 | [macos-arm64 二进制归档](https://github.com/ggml-org/llama.cpp/releases/download/b13068/llama-b13068-bin-macos-arm64.tar.gz) | Apple Silicon 本地 LLM 的 Metal / CPU 推理 |
| llama.cpp (x86_64) | b13068 | [macos-x64 二进制归档](https://github.com/ggml-org/llama.cpp/releases/download/b13068/llama-b13068-bin-macos-x64.tar.gz) | Intel Mac 本地 LLM 的 CPU 推理（上游无 Metal 版） |
| llama.cpp headers | b13068 | [同一 tag 的源码归档](https://codeload.github.com/ggml-org/llama.cpp/tar.gz/refs/tags/b13068) | 二进制归档不含头文件，从源码提取 `include/` 和 `ggml/include/` |
| XcodeGen | 2.49.0 | [官方归档](https://github.com/yonaskolb/XcodeGen/releases/download/2.49.0/xcodegen.zip) | 根据 `project.yml` 生成 Xcode 工程 |

完整 SHA-256 固定在下载脚本中，解压前和复用缓存时都会校验：

```text
8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043  onnxruntime-osx-arm64-1.32.0.tgz
d10359e16347b57d9959f7e80a225a5b4a66ed7d7e007274a15cae86836485a6  onnxruntime-osx-x86_64-1.23.2.tgz
3b833b6852380c8e2d3f64ee4cb7b97f126c444bbc14cd16ee1e06776fa5c0fa  llama-b13068-bin-macos-arm64.tar.gz
49f63c44c4a053db332a30ab2cc6dc61b3b1e2d0d4a709a83c4f6c26922eeeba  llama-b13068-bin-macos-x64.tar.gz
bdc027797414d8fbf05606bfe1af331b0cdb6cfa9fb0da9fc4d713e3ce828139  llama-b13068-source.tar.gz
ae5598b33a19ad1e23e775d6648f97375c3529c970905f489358a21055b65e53  xcodegen-2.49.0.zip
```

发布准备时已实际下载并计算上述归档的 SHA-256；三个发布资产的结果也与 GitHub Release API 的 `digest` 字段相符。源码归档的校验值来自对固定 tag 下载内容的本地计算。若上游重新生成归档导致校验失败，应先核对上游变更，再明确更新固定值，不能跳过完整性检查。

## 目录与重复运行

默认缓存位于 `.build/dependency-cache/`，安装布局为：

```text
Vendor/
  ort-lib/
    include/          # ORT 1.32.0 头文件（arm64 切片编译用）
    include-1.23/     # ORT 1.23.2 头文件（x86_64 切片编译用）
    lib/              # Universal libonnxruntime.1.32.0.dylib（LC_ID 为 libonnxruntime.1.dylib）
    LICENSE.onnxruntime
    ThirdPartyNotices.onnxruntime.txt
  llama-lib/
    include/ggml/
    lib/
    LICENSE.llama.cpp
  tools/xcodegen/
    bin/xcodegen
    share/xcodegen/
    LICENSE
```

脚本只复制构建所需的九个实际动态库，并创建构建与运行时所需的版本符号链接；不安装 llama.cpp 的 CLI 应用、模型或调试符号。许可证保留在相应依赖目录中，ONNX Runtime 的第三方声明也一并保留。Swift Package Manager 依赖由 `project.yml` 声明并在构建时解析。

重复运行会重新验证缓存，安装相同的已校验文件；不会清空整个 `Vendor/`，也不会删除无关文件。校验失败或下载中断发生在安装前，脚本以非零状态退出。删除提示的无效缓存文件后可重新下载。

可通过 `DEPENDENCY_CACHE_DIR` 更改缓存位置；`VENDOR_DIR` 用于隔离验证下载和安装。常规构建脚本读取仓库根目录下的 `Vendor/`，因此正式构建时应使用默认安装位置。

```bash
VENDOR_DIR="$PWD/.build/dependency-check/Vendor" \
DEPENDENCY_CACHE_DIR="$PWD/.build/dependency-check/cache" \
./Scripts/bootstrap_dependencies.sh
```

若网络需要代理，使用标准的 `https_proxy` 环境变量。脚本不自动读取或写入本机代理配置，不需要 GitHub 令牌。

## 更新依赖

不要只替换 dylib 而保留旧头文件。当前 LLM Helper 使用 b13068 的 `llama_batch_ext_*` 和 `llama_process` 接口，旧版接口不兼容。更改版本时需同步更新归档 URL、完整校验值、头文件、动态库版本名称和打包脚本，并实际运行 OCR / LLM Helper 与应用流程。

模型权重不属于以上构建依赖。它们由用户单独下载或导入，适用各自模型仓库的许可证；本项目的许可证不替代模型许可证。
