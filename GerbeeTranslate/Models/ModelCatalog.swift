import Foundation

/// 下载地址固定到 Hugging Face 仓库版本。权重使用 LFS 的 SHA256，配置文件按原始字节计算。
struct CatalogModel: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var kind: Kind
    var summary: String
    var languages: [String]
    var license: String
    var sourceRepo: String
    /// 组成该模型所需的全部文件
    var files: [CatalogFile]
    /// 仅识别器扩展包：引用一个已安装的检测模型
    var requiresDetector: String?
    /// 推荐标记
    var recommended: Bool
    /// 磁盘占用（字节，用于展示）
    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    /// 沿用已发布版本的安装目录名，兼容现有模型与断点文件。
    var directoryName: String {
        switch kind {
        case .ocrFull, .ocrRecognizer: return name.replacingOccurrences(of: " ", with: "-")
        case .llm: return name.components(separatedBy: " ").first ?? "Custom"
        }
    }

    enum Kind: String, Codable {
        case ocrFull        // 检测 + 识别 + 字典
        case ocrRecognizer  // 仅识别器（语言扩展包）
        case llm            // GGUF
    }
}

struct CatalogFile: Codable, Hashable {
    var filename: String      // 下载后保存的文件名
    var url: String
    var size: Int64
    var sha256: String
    /// 该文件在模型包中的角色
    var role: Role

    enum Role: String, Codable {
        case detector      // det.onnx
        case recognizer    // rec.onnx
        case dictionary    // dict.txt
        case config        // inference.yml（用于提取字典与预处理参数）
        case gguf          // GGUF 权重
    }
}

// MARK: - OCR 目录

enum OCRCatalog {
    /// PP-OCRv6 识别模型的字典必须从模型自带 inference.yml 提取：
    /// 官方 ppocrv6_dict.txt 只有 10239 项，而 v6 识别模型输出维度为 18710
    /// （blank + 18708 字典项 + 1 个空格字符），直接使用官方 txt 会导致识别结果全错。
    /// 因此安装流程会解析 inference.yml 的 character_dict 并追加空格字符。
    static let models: [CatalogModel] = [
        CatalogModel(
            id: "ppocrv6-medium",
            name: "PP-OCRv6 Medium",
            kind: .ocrFull,
            summary: "默认模型。中文、繁体、英文、日文及拉丁字母语言，精度最高。",
            languages: ["简体中文", "繁体中文", "English", "日本語", "Français", "Deutsch",
                        "Español", "Italiano", "Português", "Nederlands", "Polski", "Tiếng Việt"],
            license: "Apache-2.0",
            sourceRepo: "PaddlePaddle/PP-OCRv6_medium_det_onnx",
            files: [
                CatalogFile(filename: "det.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_det_onnx/resolve/61323801669c338b7891481ec7bac61ce31b576a/inference.onnx",
                            size: 62_032_837,
                            sha256: "eb13b44b25bb36f89528b68720af8a61d9cf381176107f465db1757b65d086e1",
                            role: .detector),
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_rec_onnx/resolve/50c7eacafc52fa7bcf4194e8cd08e46f8558504b/inference.onnx",
                            size: 76_554_979,
                            sha256: "9c09abf0957f7968c7586464b7397b84ad2387a0497a351af40e9acc71b673ba",
                            role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_rec_onnx/resolve/50c7eacafc52fa7bcf4194e8cd08e46f8558504b/inference.yml",
                            size: 150_580,
                            sha256: "991b700facf5b50a7de193468207d5f4255b538dde0d312ae3b7c7a9b6873129",
                            role: .config),
                CatalogFile(filename: "det.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_det_onnx/resolve/61323801669c338b7891481ec7bac61ce31b576a/inference.yml",
                            size: 886,
                            sha256: "7298d5ead546584af2504d03355f881ac7a7bc0eb1e282d3e159277c1d0af871",
                            role: .config),
            ],
            requiresDetector: nil,
            recommended: true
        ),
        CatalogModel(
            id: "ppocrv6-small",
            name: "PP-OCRv6 Small",
            kind: .ocrFull,
            summary: "轻量模式。体积约为 Medium 的 1/4，速度更快，精度略低。",
            languages: ["简体中文", "繁体中文", "English", "日本語", "拉丁字母语言"],
            license: "Apache-2.0",
            sourceRepo: "PaddlePaddle/PP-OCRv6_small_det_onnx",
            files: [
                CatalogFile(filename: "det.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_small_det_onnx/resolve/28fe5895c24fd108c19eb3e8479f4ab385fbfc62/inference.onnx",
                            size: 9_880_512,
                            sha256: "d73e0058b7a8086bbd57f3d10b8bcd4ff95363f67e06e2762b5e814fe9c9410e",
                            role: .detector),
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_small_rec_onnx/resolve/b8f84f0b80c529de40b4fbb3544b84fa7233a513/inference.onnx",
                            size: 21_159_378,
                            sha256: "5435fd747c9e0efe15a96d0b378d5bd157e9492ed8fd80edf08f30d02fa24634",
                            role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_small_rec_onnx/resolve/b8f84f0b80c529de40b4fbb3544b84fa7233a513/inference.yml",
                            size: 150_579,
                            sha256: "ab078671bb49f06228eadccd34f1bb501e157f7a047095ffb943ba81512c77d1",
                            role: .config),
                CatalogFile(filename: "det.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_small_det_onnx/resolve/28fe5895c24fd108c19eb3e8479f4ab385fbfc62/inference.yml",
                            size: 885,
                            sha256: "193f435274bf9f0b5f71a929bbfbcf148282df7e633b34e7c373e8f44741b516",
                            role: .config),
            ],
            requiresDetector: nil,
            recommended: false
        ),
        CatalogModel(
            id: "ppocrv6-tiny",
            name: "PP-OCRv6 Tiny",
            kind: .ocrFull,
            summary: "极轻量模式。体积最小，适合低内存场景。",
            languages: ["简体中文", "繁体中文", "English", "日本語", "拉丁字母语言"],
            license: "Apache-2.0",
            sourceRepo: "PaddlePaddle/PP-OCRv6_tiny_det_onnx",
            files: [
                CatalogFile(filename: "det.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_det_onnx/resolve/2ba1506c0380b8f0b03dd142459aac66d4421f6c/inference.onnx",
                            size: 1_780_590,
                            sha256: "193bab7a04fca699a6c82e6abb5b81bdb28177f0abd4062552b04908dafb19f8",
                            role: .detector),
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_rec_onnx/resolve/2612ab37152ae0a677521bae4e1e3d4fb4cf7c30/inference.onnx",
                            size: 4_462_639,
                            sha256: "9ef676d6ed3c88256a2d92c640c44f25b0c40947e111b14b8be8f594091563e6",
                            role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_rec_onnx/resolve/2612ab37152ae0a677521bae4e1e3d4fb4cf7c30/inference.yml",
                            size: 55_571,
                            sha256: "66170210bad538e83fff3c4a3867e547d6bf20b50d64b20347c4b913f3034ea1",
                            role: .config),
                CatalogFile(filename: "det.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_det_onnx/resolve/2ba1506c0380b8f0b03dd142459aac66d4421f6c/inference.yml",
                            size: 883,
                            sha256: "3ac018be6f97499a08faa3bbdeb33640968d9307f6736d152902747a9f259593",
                            role: .config),
            ],
            requiresDetector: nil,
            recommended: false
        ),
        CatalogModel(
            id: "ppocrv5-mobile",
            name: "PP-OCRv5 Mobile",
            kind: .ocrFull,
            summary: "上一代移动版模型，兼容性良好，可作为对照。",
            languages: ["简体中文", "繁体中文", "English", "日本語", "拉丁字母语言"],
            license: "Apache-2.0",
            sourceRepo: "PaddlePaddle/PP-OCRv5_mobile_det_onnx",
            files: [
                CatalogFile(filename: "det.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv5_mobile_det_onnx/resolve/e6f4fa85f00e168c862bc462aebca69eef9b3d3d/inference.onnx",
                            size: 4_826_518,
                            sha256: "a431985659dc921974177a95adcfbb90fd9e51989a5e04d70d0b75f597b6e61d",
                            role: .detector),
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv5_mobile_rec_onnx/resolve/ed152b8b495f84de93cda5709d768548a9127622/inference.onnx",
                            size: 16_534_782,
                            sha256: "da72dc72ca4dc220df0dfde68c1dedc31c58d3e76a25871122e5056227d50092",
                            role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv5_mobile_rec_onnx/resolve/ed152b8b495f84de93cda5709d768548a9127622/inference.yml",
                            size: 148_345,
                            sha256: "5dfeb2777f6d0db8177d8128a8acfcf6e6276dc4ac73ea3bf0dc06d6a5e85d8e",
                            role: .config),
                CatalogFile(filename: "det.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv5_mobile_det_onnx/resolve/e6f4fa85f00e168c862bc462aebca69eef9b3d3d/inference.yml",
                            size: 903,
                            sha256: "98069072e1b6b37d727fd9d9f11725faa46d6ea0de012f2ed26caea011c37699",
                            role: .config),
            ],
            requiresDetector: nil,
            recommended: false
        ),
        // ── 语言扩展包：仅识别器，需搭配兼容的检测模型 ──
        CatalogModel(
            id: "ppocrv5-cyrillic",
            name: "PP-OCRv5 Cyrillic",
            kind: .ocrRecognizer,
            summary: "西里尔文字识别扩展包：俄语、乌克兰语等。需搭配已安装的检测模型。",
            languages: ["Русский", "Українська"],
            license: "Apache-2.0",
            sourceRepo: "PaddlePaddle/cyrillic_PP-OCRv5_mobile_rec_onnx",
            files: [
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/cyrillic_PP-OCRv5_mobile_rec_onnx/resolve/2cef88145434beb8afa9dd82d77d799eb1ad7b29/inference.onnx",
                            size: 8_048_799,
                            sha256: "5371ee1ddaa7983cc62d0818d99e982b6804638c85e4f960d59a574094e172e5",
                            role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/cyrillic_PP-OCRv5_mobile_rec_onnx/resolve/2cef88145434beb8afa9dd82d77d799eb1ad7b29/inference.yml",
                            size: 6_991,
                            sha256: "5c76cc91fa98410178a09f498db10050d0ec1634a660053d3005ab7be581f501",
                            role: .config),
            ],
            requiresDetector: "ppocrv6-medium",
            recommended: false
        ),
        CatalogModel(
            id: "ppocrv5-korean",
            name: "PP-OCRv5 Korean",
            kind: .ocrRecognizer,
            summary: "韩语识别扩展包。需搭配已安装的检测模型。",
            languages: ["한국어"],
            license: "Apache-2.0",
            sourceRepo: "PaddlePaddle/korean_PP-OCRv5_mobile_rec_onnx",
            files: [
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/korean_PP-OCRv5_mobile_rec_onnx/resolve/5c6f574b8e2230adf4287b33e736d71b9fabd28e/inference.onnx",
                            size: 13_418_787,
                            sha256: "92f0b7785e64fc9090106a241cf4c1eb97472824558272751b88a2a4476d3a08",
                            role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/korean_PP-OCRv5_mobile_rec_onnx/resolve/5c6f574b8e2230adf4287b33e736d71b9fabd28e/inference.yml",
                            size: 96_039,
                            sha256: "f757fa1c40e99edcf27e9cce879b93eb2a51fa46f5ef39095689b8c37dd75998",
                            role: .config),
            ],
            requiresDetector: "ppocrv6-medium",
            recommended: false
        ),
        CatalogModel(
            id: "ppocrv5-arabic",
            name: "PP-OCRv5 Arabic",
            kind: .ocrRecognizer,
            summary: "阿拉伯语识别扩展包。需搭配已安装的检测模型。",
            languages: ["العربية"],
            license: "Apache-2.0",
            sourceRepo: "PaddlePaddle/arabic_PP-OCRv5_mobile_rec_onnx",
            files: [
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/arabic_PP-OCRv5_mobile_rec_onnx/resolve/14aaedcd75825982689ecf5cd64ab33ee083215a/inference.onnx",
                            size: 7_998_947,
                            sha256: "799113ebf267fbe742deb99eb36e8d42c9ddc5291ceacf92add41b4d52a59110",
                            role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/arabic_PP-OCRv5_mobile_rec_onnx/resolve/14aaedcd75825982689ecf5cd64ab33ee083215a/inference.yml",
                            size: 6_165,
                            sha256: "21368419e6c016c31db55d316d59e11c128e1913e6e6fe10287084710043d3a6",
                            role: .config),
            ],
            requiresDetector: "ppocrv6-medium",
            recommended: false
        ),
        CatalogModel(
            id: "ppocrv5-devanagari",
            name: "PP-OCRv5 Devanagari",
            kind: .ocrRecognizer,
            summary: "天城文识别扩展包：印地语等。需搭配已安装的检测模型。",
            languages: ["हिन्दी"],
            license: "Apache-2.0",
            sourceRepo: "PaddlePaddle/devanagari_PP-OCRv5_mobile_rec_onnx",
            files: [
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/devanagari_PP-OCRv5_mobile_rec_onnx/resolve/251aec19e36739540d35e2cc943f6aa7503b98e5/inference.onnx",
                            size: 7_912_311,
                            sha256: "cb789212ce96c69d3e74728ae4309d179281d68cb3945d0616b67cafab41c986",
                            role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/devanagari_PP-OCRv5_mobile_rec_onnx/resolve/251aec19e36739540d35e2cc943f6aa7503b98e5/inference.yml",
                            size: 5_027,
                            sha256: "9bd172dd26440c8ce94d1cde5d5baea6aefdc7cf3c5c8492e0beedef656d4e54",
                            role: .config),
            ],
            requiresDetector: "ppocrv6-medium",
            recommended: false
        ),
    ]

    /// 希腊语模型在 PaddlePaddle 组织下没有公开 ONNX 仓库（API 返回 401），
    /// 因此不提供虚假的下载入口；用户可自行导入 .gtocr 包或文件夹。
    static let greekUnavailableNote =
        "PaddlePaddle 未公开希腊语 ONNX 识别模型仓库，你可以通过「导入模型」手动添加自定义模型包。"
}

// MARK: - LLM 目录（GGUF）

enum LLMCatalog {
    static let models: [CatalogModel] = [
        CatalogModel(
            id: "qwen3.5-4b-q4km",
            name: "Qwen3.5-4B (Q4_K_M)",
            kind: .llm,
            summary: "推荐入门模型。约 3GB，速度快，适合日常截图翻译。",
            languages: ["多语言"],
            license: "Apache-2.0",
            sourceRepo: "ggml-org/Qwen3.5-4B-GGUF",
            files: [
                CatalogFile(filename: "Qwen3.5-4B-Q4_K_M.gguf",
                            url: "https://huggingface.co/ggml-org/Qwen3.5-4B-GGUF/resolve/8d43d974efc48399cb58957ad49c8b26bf5a109c/Qwen3.5-4B-Q4_K_M.gguf",
                            size: 3_032_091_584,
                            sha256: "217002fa8008ef4fc6d548353a3aebef055a96e6ff8e0e2c0953ef8254a89c14",
                            role: .gguf),
            ],
            requiresDetector: nil,
            recommended: true
        ),
        CatalogModel(
            id: "qwen3.5-4b-q8",
            name: "Qwen3.5-4B (Q8_0)",
            kind: .llm,
            summary: "4B 高精度量化。质量更好，体积约 4.5GB。",
            languages: ["多语言"],
            license: "Apache-2.0",
            sourceRepo: "ggml-org/Qwen3.5-4B-GGUF",
            files: [
                CatalogFile(filename: "Qwen3.5-4B-Q8_0.gguf",
                            url: "https://huggingface.co/ggml-org/Qwen3.5-4B-GGUF/resolve/8d43d974efc48399cb58957ad49c8b26bf5a109c/Qwen3.5-4B-Q8_0.gguf",
                            size: 4_482_403_264,
                            sha256: "1b19cef95f45262988c3a82319cc0018022ef4a930ee11182425023587cd2ca5",
                            role: .gguf),
            ],
            requiresDetector: nil,
            recommended: false
        ),
        CatalogModel(
            id: "qwen3.5-9b-q4km",
            name: "Qwen3.5-9B (Q4_K_M)",
            kind: .llm,
            summary: "更大模型。翻译质量更好，需要约 5.7GB 内存，24GB 设备可流畅运行。",
            languages: ["多语言"],
            license: "Apache-2.0",
            sourceRepo: "unsloth/Qwen3.5-9B-GGUF",
            files: [
                CatalogFile(filename: "Qwen3.5-9B-Q4_K_M.gguf",
                            url: "https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/resolve/3885219b6810b007914f3a7950a8d1b469d598a5/Qwen3.5-9B-Q4_K_M.gguf",
                            size: 5_680_522_464,
                            sha256: "03b74727a860a56338e042c4420bb3f04b2fec5734175f4cb9fa853daf52b7e8",
                            role: .gguf),
            ],
            requiresDetector: nil,
            recommended: false
        ),
        CatalogModel(
            id: "qwen3-4b-instruct-q4km",
            name: "Qwen3-4B-Instruct-2507 (Q4_K_M)",
            kind: .llm,
            summary: "非思考模式指令模型，响应直接，适合纯翻译任务。",
            languages: ["多语言"],
            license: "Apache-2.0",
            sourceRepo: "unsloth/Qwen3-4B-Instruct-2507-GGUF",
            files: [
                CatalogFile(filename: "Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
                            url: "https://huggingface.co/unsloth/Qwen3-4B-Instruct-2507-GGUF/resolve/a06e946bb6b655725eafa393f4a9745d460374c9/Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
                            size: 2_497_281_120,
                            sha256: "3605803b982cb64aead44f6c1b2ae36e3acdb41d8e46c8a94c6533bc4c67e597",
                            role: .gguf),
            ],
            requiresDetector: nil,
            recommended: false
        ),
    ]
}
