import Foundation
import CoreGraphics

/// 统一翻译请求。
/// TextTranslationInput 与 ScreenshotOCRInput 最终都输出这个结构，交给同一个调度器。
struct TranslationRequest {
    enum Source {
        /// 选中文字直接翻译（不调用 OCR）
        case text(SelectedTextResult)
        /// 截图 OCR 翻译
        case screenshot(image: CGImage, lines: [OCRLine], screenRect: CGRect, scale: CGFloat)
    }

    var source: Source
    var target: Language
    var engine: TranslationTask.EngineChoice
    var apiConfigID: UUID?
    var context: AppContext?
    /// 任务序号：用于防止连续截图时结果错位
    var sequence: Int

    /// 供模型使用的文字条目
    var items: [(id: Int, text: String)] {
        switch source {
        case .text(let r):
            return [(1, r.text)]
        case .screenshot(_, let lines, _, _):
            return lines.map { ($0.id, $0.text) }
        }
    }

    var isScreenshotMode: Bool {
        if case .screenshot = source { return true }
        return false
    }
}

/// 统一翻译调度器。
/// 负责：选择目标语言、选择本地模型或 API、获取应用领域、添加专业词典、构造提示词、返回结果。
/// 两种模式共用同一套上下文机制。
@MainActor
final class TranslationDispatcher: ObservableObject {
    static let shared = TranslationDispatcher()

    /// 任务序号计数器（单调递增）
    private var sequenceCounter = 0
    /// 当前进行中的任务序号；用于丢弃过期结果
    private var activeSequence = 0

    private init() {}

    func nextSequence() -> Int {
        sequenceCounter += 1
        activeSequence = sequenceCounter
        return sequenceCounter
    }

    /// 检查某个序号的任务是否仍是最新任务（防止结果错位）
    func isCurrent(_ sequence: Int) -> Bool {
        sequence == activeSequence
    }

    // MARK: - 文本模式

    struct TextResult {
        var original: String
        var translation: String
        var context: AppContext?
        var warnings: [String]
        var contextUsed: String?
    }

    /// 翻译选中文字（不调用 OCR）
    func translateText(_ selection: SelectedTextResult,
                       target: Language,
                       engine: TranslationTask.EngineChoice,
                       apiConfigID: UUID?,
                       context: AppContext?,
                       sequence: Int,
                       localModelID: String? = nil) async throws -> TextResult {
        let text = selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw TextSelectionInput.FetchError.noSelection
        }

        // 构造单条 OCRLine 复用同一套提示词与解析流程
        let line = OCRLine(id: 1, text: text, confidence: 1, quad: [])
        let output = try await TranslationCoordinator.shared.translate(
            lines: [line], target: target, context: context,
            engine: engine, apiConfigID: apiConfigID, localModelID: localModelID
        )
        let translation = output.translations[1] ?? text
        var warnings = output.warnings
        if translation == text {
            warnings.append("模型返回的译文与原文相同")
        }
        var ctxUsed: String?
        if let ctx = context, !ctx.appName.isEmpty {
            var parts = [ctx.appName]
            if let d = ctx.domain { parts.append(d) }
            if let t = ctx.windowTitle, !t.isEmpty { parts.append(t) }
            ctxUsed = parts.joined(separator: " · ")
        }
        return TextResult(original: text, translation: translation, context: context,
                          warnings: warnings, contextUsed: ctxUsed)
    }

    // MARK: - 截图模式

    struct ScreenshotResult {
        var lines: [OCRLine]
        var translations: [Int: String]
        var warnings: [String]
        var backend: String
    }

    /// 翻译截图中的文字（调用 OCR）
    func translateScreenshot(lines: [OCRLine],
                             target: Language,
                             engine: TranslationTask.EngineChoice,
                             apiConfigID: UUID?,
                             context: AppContext?,
                             sequence: Int,
                             referenceLines: [String] = [],
                             localModelID: String? = nil) async throws -> ScreenshotResult {
        let output = try await TranslationCoordinator.shared.translate(
            lines: lines, target: target, context: context,
            engine: engine, apiConfigID: apiConfigID,
            referenceLines: referenceLines, localModelID: localModelID
        )
        return ScreenshotResult(lines: lines, translations: output.translations,
                                warnings: output.warnings,
                                backend: OCRService.shared.backendDescription)
    }

    /// 截图视觉直传翻译（Apple Vision 纯几何定位文字框，截图直传多模态 API 识图并翻译）
    func translateScreenshotWithVision(image: CGImage,
                                       lines: [OCRLine],
                                       target: Language?,
                                       apiConfigID: UUID?,
                                       context: AppContext?,
                                       sequence: Int,
                                       trace: String = "") async throws -> ScreenshotResult {
        let output = try await TranslationCoordinator.shared.translateWithVision(
            image: image, lines: lines, target: target, context: context,
            apiConfigID: apiConfigID, trace: trace
        )
        return ScreenshotResult(lines: output.lines, translations: output.translations,
                                warnings: output.warnings,
                                backend: "多模态视觉 API")
    }

    // MARK: - 目标语言决策

    /// 按规则决定目标语言：
    /// - 用户手动指定 → 使用用户选择
    /// - 原文为中文 → 英文
    /// - 原文为非中文 → 简体中文
    static func resolveTarget(userPicked: Bool, current: Language, sourceText: String) -> Language {
        if userPicked { return current }
        return Language.defaultTarget(forSourceText: sourceText)
    }
}
