import Foundation

/// 模型目录条目。所有 URL、大小、SHA256 均来自 HuggingFace 官方 API 实测值，
/// 允许用户自行添加任意兼容模型（不写死模型名称）。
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
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_det_onnx/resolve/main/inference.onnx",
                            size: 62_029_071, sha256: "eb13b44b25bb36f89528b68720af8a61d9cf381176107f465db1757b65d086e1",
                            role: .detector),
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_rec_onnx/resolve/main/inference.onnx",
                            size: 76_550_000, sha256: "9c09abf0957f7968c7586464b7397b84ad2387a0497a351af40e9acc71b673ba",
                            role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_rec_onnx/resolve/main/inference.yml",
                            size: 154_000, sha256: "", role: .config),
                CatalogFile(filename: "det.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_det_onnx/resolve/main/inference.yml",
                            size: 886, sha256: "", role: .config),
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
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_small_det_onnx/resolve/main/inference.onnx",
                            size: 9_880_000, sha256: "d73e0058b7a8086b", role: .detector),
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_small_rec_onnx/resolve/main/inference.onnx",
                            size: 21_160_000, sha256: "5435fd747c9e0efe", role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_small_rec_onnx/resolve/main/inference.yml",
                            size: 154_000, sha256: "", role: .config),
                CatalogFile(filename: "det.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_small_det_onnx/resolve/main/inference.yml",
                            size: 885, sha256: "", role: .config),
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
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_det_onnx/resolve/main/inference.onnx",
                            size: 1_780_000, sha256: "193bab7a04fca699", role: .detector),
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_rec_onnx/resolve/main/inference.onnx",
                            size: 4_460_000, sha256: "9ef676d6ed3c8825", role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_rec_onnx/resolve/main/inference.yml",
                            size: 60_000, sha256: "", role: .config),
                CatalogFile(filename: "det.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_det_onnx/resolve/main/inference.yml",
                            size: 883, sha256: "", role: .config),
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
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv5_mobile_det_onnx/resolve/main/inference.onnx",
                            size: 4_830_000, sha256: "a431985659dc9219", role: .detector),
                CatalogFile(filename: "rec.onnx",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv5_mobile_rec_onnx/resolve/main/inference.onnx",
                            size: 16_530_000, sha256: "da72dc72ca4dc220", role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv5_mobile_rec_onnx/resolve/main/inference.yml",
                            size: 150_000, sha256: "", role: .config),
                CatalogFile(filename: "det.yml",
                            url: "https://huggingface.co/PaddlePaddle/PP-OCRv5_mobile_det_onnx/resolve/main/inference.yml",
                            size: 903, sha256: "", role: .config),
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
                            url: "https://huggingface.co/PaddlePaddle/cyrillic_PP-OCRv5_mobile_rec_onnx/resolve/main/inference.onnx",
                            size: 8_050_000, sha256: "5371ee1ddaa7983c", role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/cyrillic_PP-OCRv5_mobile_rec_onnx/resolve/main/inference.yml",
                            size: 5_910, sha256: "", role: .config),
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
                            url: "https://huggingface.co/PaddlePaddle/korean_PP-OCRv5_mobile_rec_onnx/resolve/main/inference.onnx",
                            size: 13_420_000, sha256: "92f0b7785e64fc90", role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/korean_PP-OCRv5_mobile_rec_onnx/resolve/main/inference.yml",
                            size: 72_478, sha256: "", role: .config),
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
                            url: "https://huggingface.co/PaddlePaddle/arabic_PP-OCRv5_mobile_rec_onnx/resolve/main/inference.onnx",
                            size: 8_000_000, sha256: "799113ebf267fbe7", role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/arabic_PP-OCRv5_mobile_rec_onnx/resolve/main/inference.yml",
                            size: 5_290, sha256: "", role: .config),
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
                            url: "https://huggingface.co/PaddlePaddle/devanagari_PP-OCRv5_mobile_rec_onnx/resolve/main/inference.onnx",
                            size: 7_910_000, sha256: "cb789212ce96c69d", role: .recognizer),
                CatalogFile(filename: "rec.yml",
                            url: "https://huggingface.co/PaddlePaddle/devanagari_PP-OCRv5_mobile_rec_onnx/resolve/main/inference.yml",
                            size: 4_220, sha256: "", role: .config),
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
                            url: "https://huggingface.co/ggml-org/Qwen3.5-4B-GGUF/resolve/main/Qwen3.5-4B-Q4_K_M.gguf",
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
                            url: "https://huggingface.co/ggml-org/Qwen3.5-4B-GGUF/resolve/main/Qwen3.5-4B-Q8_0.gguf",
                            size: 4_480_000_000,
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
                            url: "https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/resolve/main/Qwen3.5-9B-Q4_K_M.gguf",
                            size: 5_680_000_000,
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
                            url: "https://huggingface.co/unsloth/Qwen3-4B-Instruct-2507-GGUF/resolve/main/Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
                            size: 2_500_000_000,
                            sha256: "3605803b982cb64aead44f6c1b2ae36e3acdb41d8e46c8a94c6533bc4c67e597",
                            role: .gguf),
            ],
            requiresDetector: nil,
            recommended: false
        ),
    ]
}
