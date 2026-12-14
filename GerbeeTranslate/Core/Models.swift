import Foundation
import CoreGraphics

/// OCR 识别出的单行文字
struct OCRLine: Identifiable, Codable, Hashable {
    var id: Int                  // 阅读顺序编号（从 1 开始，全局唯一）
    var text: String
    var confidence: Double
    /// 四边形顶点（图像像素坐标）：左上、右上、右下、左下
    var quad: [CGPoint]
    /// 轴对齐外接矩形
    var boundingBox: CGRect
    /// 所在的应用分组（跨窗口截图时用于区分不同应用）
    var appGroup: String?
    /// 合并前的文字区域；nil 表示仅有 boundingBox。背景修补保留原始区域，避免抹掉框间内容。
    var sourceRegions: [CGRect]?

    enum CodingKeys: String, CodingKey {
        case id, text, confidence, quad, boundingBox, appGroup, sourceRegions
    }

    init(id: Int, text: String, confidence: Double, quad: [CGPoint], appGroup: String? = nil,
         sourceRegions: [CGRect]? = nil) {
        self.id = id
        self.text = text
        self.confidence = confidence
        self.quad = quad
        self.appGroup = appGroup
        self.sourceRegions = sourceRegions
        if quad.count >= 4 {
            let xs = quad.map(\.x), ys = quad.map(\.y)
            let minX = xs.min() ?? 0, maxX = xs.max() ?? 0
            let minY = ys.min() ?? 0, maxY = ys.max() ?? 0
            self.boundingBox = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        } else {
            self.boundingBox = .zero
        }
    }

    /// 文字主方向角度（弧度），用于旋转绘制
    var angle: CGFloat {
        guard quad.count >= 2 else { return 0 }
        let dx = quad[1].x - quad[0].x
        let dy = quad[1].y - quad[0].y
        return atan2(dy, dx)
    }

    /// 文字高度（短边）
    var lineHeight: CGFloat {
        guard quad.count >= 4 else { return boundingBox.height }
        let h1 = hypot(quad[3].x - quad[0].x, quad[3].y - quad[0].y)
        let h2 = hypot(quad[2].x - quad[1].x, quad[2].y - quad[1].y)
        return (h1 + h2) / 2
    }

    /// 文字宽度（长边）
    var lineWidth: CGFloat {
        guard quad.count >= 4 else { return boundingBox.width }
        let w1 = hypot(quad[1].x - quad[0].x, quad[1].y - quad[0].y)
        let w2 = hypot(quad[2].x - quad[3].x, quad[2].y - quad[3].y)
        return (w1 + w2) / 2
    }

    // Codable：CGPoint / CGRect 需要手动编码
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 1
        let pts = try c.decode([[Double]].self, forKey: .quad)
        quad = pts.compactMap { $0.count >= 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
        appGroup = try c.decodeIfPresent(String.self, forKey: .appGroup)
        sourceRegions = try c.decodeIfPresent([[Double]].self, forKey: .sourceRegions)?.compactMap {
            guard $0.count == 4 else { return nil }
            return CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3])
        }
        if quad.count >= 4 {
            let xs = quad.map(\.x), ys = quad.map(\.y)
            boundingBox = CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0,
                                 width: (xs.max() ?? 0) - (xs.min() ?? 0),
                                 height: (ys.max() ?? 0) - (ys.min() ?? 0))
        } else {
            boundingBox = .zero
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(text, forKey: .text)
        try c.encode(confidence, forKey: .confidence)
        try c.encode(quad.map { [$0.x, $0.y] }, forKey: .quad)
        try c.encode(appGroup, forKey: .appGroup)
        try c.encodeIfPresent(sourceRegions?.map { [$0.minX, $0.minY, $0.width, $0.height] },
                              forKey: .sourceRegions)
        try c.encode([boundingBox.origin.x, boundingBox.origin.y,
                      boundingBox.width, boundingBox.height], forKey: .boundingBox)
    }
}

/// 一次截图翻译任务
struct TranslationTask: Identifiable {
    let id: UUID
    var image: CGImage
    /// 截图在屏幕上的位置（用于定位悬浮窗口）
    var screenRect: CGRect
    /// 截图所在屏幕的缩放因子
    var scale: CGFloat
    var lines: [OCRLine]
    var translations: [Int: String] = [:]
    var appContext: AppContext?
    var targetLanguage: Language
    var engine: EngineChoice
    var status: Status
    var errorMessage: String?
    /// 任务序号，用于防止连续截图时结果错位
    var sequence: Int

    enum Status {
        case capturing
        case recognizing
        case translating
        case rendering
        case done
        case failed
    }

    enum EngineChoice: String, Codable, CaseIterable {
        case local
        case api

        var displayName: String {
            switch self {
            case .local: return "本地模型"
            case .api: return "API 模型"
            }
        }
    }

    var allTranslatedText: String {
        lines.sorted { $0.id < $1.id }
            .compactMap { translations[$0.id] }
            .joined(separator: "\n")
    }
}

/// 支持的目标语言
enum Language: String, Codable, CaseIterable, Identifiable {
    case simplifiedChinese = "zh-CN"
    case traditionalChinese = "zh-TW"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"
    case french = "fr"
    case german = "de"
    case russian = "ru"
    case spanish = "es"
    case portuguese = "pt"
    case italian = "it"
    case arabic = "ar"

    var id: String { rawValue }

    /// 显示用的本族语言名称
    var displayName: String {
        switch self {
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁体中文"
        case .english: return "English"
        case .japanese: return "日本語"
        case .korean: return "한국어"
        case .french: return "Français"
        case .german: return "Deutsch"
        case .russian: return "Русский"
        case .spanish: return "Español"
        case .portuguese: return "Português"
        case .italian: return "Italiano"
        case .arabic: return "العربية"
        }
    }

    /// 发送给模型的完整语言名称
    var promptName: String {
        switch self {
        case .simplifiedChinese: return "Simplified Chinese (简体中文)"
        case .traditionalChinese: return "Traditional Chinese (繁體中文)"
        case .english: return "English"
        case .japanese: return "Japanese (日本語)"
        case .korean: return "Korean (한국어)"
        case .french: return "French (Français)"
        case .german: return "German (Deutsch)"
        case .russian: return "Russian (Русский)"
        case .spanish: return "Spanish (Español)"
        case .portuguese: return "Portuguese (Português)"
        case .italian: return "Italian (Italiano)"
        case .arabic: return "Arabic (العربية)"
        }
    }

    /// 是否为中文（用于默认目标语言规则）
    var isChinese: Bool {
        self == .simplifiedChinese || self == .traditionalChinese
    }

    /// 文字是否从右到左
    var isRTL: Bool { self == .arabic }

    /// 默认目标语言：原文为中文 → 英文；否则 → 简体中文
    static func defaultTarget(forSourceText text: String) -> Language {
        if Language.containsChinese(text) { return .english }
        return .simplifiedChinese
    }

    static func containsChinese(_ text: String) -> Bool {
        var hasHan = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3041...0x3096, 0x30A1...0x30FA, 0xFF66...0xFF9F, // kana
                 0x1100...0x11FF, 0x3131...0x318E, 0xAC00...0xD7A3: // Hangul
                return false
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
                 0x20000...0x2FA1F, 0x30000...0x323AF:
                hasHan = true
            default:
                continue
            }
        }
        return hasHan
    }
}

/// 应用上下文（智能应用识别）
struct AppContext: Codable, Hashable {
    var appName: String
    var bundleID: String
    var pid: Int32
    var windowTitle: String?
    var windowBounds: CGRect?
    /// 匹配到的应用配置 id（nil 表示通用翻译模式）
    var profileID: String?
    /// 专业领域描述
    var domain: String?
    /// 覆盖面积占比（截图区域与窗口的交集比例）
    var coverage: Double
    /// 多个应用窗口同时被截取时，各自的覆盖情况
    var allWindows: [WindowInfo]

    struct WindowInfo: Codable, Hashable {
        var appName: String
        var bundleID: String
        var pid: Int32
        var title: String?
        var bounds: CGRect
        var intersection: CGRect
        var coverage: Double
    }

    var isGeneric: Bool { profileID == nil || domain == nil }
}
