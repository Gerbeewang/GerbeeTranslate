import Foundation

/// 上下文数据快照：由调用方在 MainActor 上采集后传入，避免非隔离上下文访问单例。
struct PromptContext {
    var appName: String = ""
    var bundleID: String = ""
    var domain: String?
    var windowTitle: String?
    var domainGuidance: String?
    var glossary: [String: String] = [:]

    /// 从 AppContext 与应用配置库构造快照（必须在 MainActor 上调用）
    @MainActor
    static func make(from ctx: AppContext?, useGlossary: Bool) -> PromptContext {
        guard let ctx else { return PromptContext() }
        var p = PromptContext()
        p.appName = ctx.appName
        p.bundleID = ctx.bundleID
        p.domain = ctx.domain
        p.windowTitle = ctx.windowTitle
        if let pid = ctx.profileID,
           let profile = AppProfileStore.shared.profiles.first(where: { $0.id == pid }) {
            p.domainGuidance = profile.customPrompt
            if useGlossary {
                p.glossary.merge(profile.glossary) { _, new in new }
                p.glossary.merge(AppProfileStore.shared.globalGlossary) { _, new in new }
            }
        }
        return p
    }
}

/// 翻译提示词构建器：把 OCR 文字、应用上下文、专业词典组合成模型输入。
enum PromptBuilder {

    /// 默认系统提示词（用户可在设置中修改）
    static let defaultSystemPrompt = """
    You are a professional translation engine for software and documents.

    RULES:
    - Translate every item's "text" into the target language.
    - Return exactly one translation for EACH input id; preserve all ids verbatim.
    - Never merge, split, omit or renumber items, even when a sentence spans multiple items.
    - Translate only the text belonging to each item; do not move text between ids.
    - Understand the meaning from the application context and surrounding text.
    - Prefer the terminology commonly used in the given professional domain.
    - Avoid literal word-by-word translation.
    - Keep software names, brand names and proper nouns unchanged.
    - Keep keyboard shortcuts, numbers, timecodes, code and filenames unchanged.
    - Preserve the original paragraph structure.
    - Do NOT add explanations.
    - Do NOT output any thinking process or reasoning.
    - Output ONLY a JSON object, nothing before or after it.

    Output format (must match exactly):
    {"translations":[{"id":1,"translation":"..."},{"id":2,"translation":"..."}]}
    """

    /// 构建发送给模型的用户消息（JSON 结构）
    static func buildUserMessage(lines: [OCRLine],
                                 target: Language,
                                 promptContext: PromptContext,
                                 includeContext: Bool,
                                 maxContextChars: Int,
                                 referenceLines: [String] = []) -> String {
        var payload: [String: Any] = [:]

        // 应用上下文
        if includeContext, !promptContext.appName.isEmpty || promptContext.domain != nil {
            var app: [String: Any] = [:]
            if !promptContext.appName.isEmpty { app["name"] = promptContext.appName }
            if !promptContext.bundleID.isEmpty { app["bundle_id"] = promptContext.bundleID }
            if let domain = promptContext.domain, !domain.isEmpty { app["domain"] = domain }
            if let title = promptContext.windowTitle, !title.isEmpty { app["window_title"] = title }
            if !app.isEmpty { payload["application"] = app }

            // 应用专属提示词
            if let guidance = promptContext.domainGuidance, !guidance.isEmpty {
                payload["domain_guidance"] = guidance
            }

            // 专业术语词典（辅助模型，不是机械替换）
            if !promptContext.glossary.isEmpty {
                // 只保留实际出现在 OCR 文字中的词条，避免提示词膨胀
                let allText = lines.map(\.text).joined(separator: " ").lowercased()
                let relevant = promptContext.glossary.filter { allText.contains($0.key.lowercased()) }
                if !relevant.isEmpty {
                    payload["glossary"] = relevant
                    payload["glossary_note"] = "Use these terms when the context matches. Do not force-replace words whose meaning differs in context."
                }
            }
        }

        payload["translation"] = [
            "source_language": "auto",
            "target_language": target.rawValue,
            "target_language_name": target.promptName,
        ]

        // OCR 文字块：保留唯一 ID 与阅读顺序
        var blocks: [[String: Any]] = []
        var budget = maxContextChars
        for line in lines.sorted(by: { $0.id < $1.id }) {
            guard budget > 0 else { break }
            let text = String(line.text.prefix(max(1, budget)))
            blocks.append(["id": line.id, "text": text])
            budget -= text.count
        }
        payload["ocr_context"] = ["blocks": blocks]
        if !referenceLines.isEmpty {
            var remaining = 800
            payload["reference_only"] = referenceLines.prefix(8).compactMap { line -> String? in
                guard remaining > 0 else { return nil }
                let excerpt = String(line.prefix(min(remaining, 240)))
                remaining -= excerpt.count
                return excerpt.isEmpty ? nil : excerpt
            }
            payload["reference_rule"] = "Use reference_only for continuity. Never translate it or return IDs for it. Return only the requested ocr_context.blocks."
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let data = try? enc.encode(AnyEncodable(payload)),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        // 回退：手工拼装
        let items = lines.map { "{\"id\":\($0.id),\"text\":\(quoted($0.text))}" }.joined(separator: ",")
        return "{\"translation\":{\"target_language\":\"\(target.rawValue)\"},\"ocr_context\":{\"blocks\":[\(items)]}}"
    }

    /// 构建带上下文的完整系统提示词
    static func buildSystemPrompt(base: String, target: Language,
                                  promptContext: PromptContext,
                                  includeContext: Bool) -> String {
        var prompt = base
        prompt += "\n\nTARGET LANGUAGE: \(target.promptName)."

        if includeContext, !promptContext.appName.isEmpty {
            prompt += "\n\nCURRENT APPLICATION: \(promptContext.appName)"
            if let domain = promptContext.domain, !domain.isEmpty {
                prompt += "\nPROFESSIONAL DOMAIN: \(domain)"
            }
            if let title = promptContext.windowTitle, !title.isEmpty {
                prompt += "\nWINDOW TITLE: \(title)"
            }
            prompt += """

            Translate using the vocabulary of this domain. Understand each term from how the
            software actually works and from the surrounding text. Use the professional
            translation commonly used in this industry. Do not translate word by word.
            Keep software names, brand names, shortcuts, numbers, timecodes, code and filenames.
            """
        }
        if includeContext, let guidance = promptContext.domainGuidance, !guidance.isEmpty {
            prompt += "\n\nDOMAIN GUIDANCE:\n\(guidance)"
        }
        return prompt
    }

    private static func quoted(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s], options: [])) ?? Data("[\"\"]".utf8)
        let str = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(str.dropFirst().dropLast())
    }
}

/// 任意值编码包装
struct AnyEncodable: Encodable {
    private let encodeFunc: (Encoder) throws -> Void
    init(_ value: [String: Any]) {
        encodeFunc = { encoder in
            var container = encoder.singleValueContainer()
            try container.encode(AnyDict(value))
        }
    }
    func encode(to encoder: Encoder) throws { try encodeFunc(encoder) }
}

private struct AnyDict: Encodable {
    let dict: [String: Any]
    init(_ d: [String: Any]) { dict = d }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicKey.self)
        for (k, v) in dict {
            let key = DynamicKey(stringValue: k)
            switch v {
            case let s as String: try c.encode(s, forKey: key)
            case let i as Int: try c.encode(i, forKey: key)
            case let d as Double: try c.encode(d, forKey: key)
            case let b as Bool: try c.encode(b, forKey: key)
            case let arr as [[String: Any]]: try c.encode(AnyArray(arr), forKey: key)
            case let arr as [String]: try c.encode(arr, forKey: key)
            case let dict as [String: String]: try c.encode(dict, forKey: key)
            case let dict as [String: Any]: try c.encode(AnyDict(dict), forKey: key)
            default: try c.encodeNil(forKey: key)
            }
        }
    }
}

private struct AnyArray: Encodable {
    let arr: [[String: Any]]
    init(_ a: [[String: Any]]) { arr = a }
    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        for item in arr { try c.encode(AnyDict(item)) }
    }
}

private struct DynamicKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
