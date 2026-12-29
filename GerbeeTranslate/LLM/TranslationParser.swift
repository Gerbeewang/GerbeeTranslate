import Foundation

/// 翻译结果容错解析器。
///
/// 处理模型返回的各种异常情况，确保译文不会与原文错位：
/// - JSON 前后混有思考过程、代码块标记、说明文字
/// - JSON 语法错误（尾逗号、单引号、截断）
/// - 缺失 ID、重复 ID、ID 类型错误
/// - 条目不完整（缺少 translation 字段）
/// - ID 与原始 OCR 不对应（越界、未知 ID）
enum TranslationParser {

    struct ParseResult {
        var translations: [Int: String]
        /// 多模态识图模式下模型读取到的原文（可选，存在时用于更新原文显示与追问上下文）
        var sources: [Int: String] = [:]
        /// 模型明确标记为非文字/空区域的 ID（不计入缺失，也不做原位擦除）
        var skippedIDs: Set<Int> = []
        var warnings: [String]
        /// 未能对应的 OCR 行 ID
        var missingIDs: [Int]

        init(translations: [Int: String],
             sources: [Int: String] = [:],
             skippedIDs: Set<Int> = [],
             warnings: [String],
             missingIDs: [Int]) {
            self.translations = translations
            self.sources = sources
            self.skippedIDs = skippedIDs
            self.warnings = warnings
            self.missingIDs = missingIDs
        }
    }

    /// 从模型输出中提取并解析翻译结果
    static func parse(_ raw: String, expectedIDs: [Int], sourceTexts: [Int: String] = [:]) -> ParseResult {
        var warnings: [String] = []
        var result: [Int: String] = [:]
        var sources: [Int: String] = [:]
        var skippedIDs = Set<Int>()

        // 1) 剥离思考过程与代码块标记
        var text = stripThinking(raw)
        text = stripCodeFence(text)

        // 2) 只从正文提取结果，避免将思考过程中的示例当成译文。
        guard let jsonText = extractJSONObject(text) else {
            warnings.append("未找到 JSON 对象或数组")
            return ParseResult(translations: [:], warnings: warnings, missingIDs: expectedIDs)
        }

        // 3) 解析（先严格，失败则尝试修复）
        var obj: Any?
        if let data = jsonText.data(using: .utf8) {
            obj = try? JSONSerialization.jsonObject(with: data)
        }
        if obj == nil, let fixed = repairJSON(jsonText),
           let data = fixed.data(using: .utf8) {
            obj = try? JSONSerialization.jsonObject(with: data)
            if obj != nil { warnings.append("JSON 格式有误，已自动修复") }
        }
        guard let obj else {
            warnings.append("JSON 解析失败")
            return ParseResult(translations: [:], warnings: warnings, missingIDs: expectedIDs)
        }

        // 4) 提取带编号的译文条目，允许数组中夹杂无效条目。
        let (items, usesInputFormat) = translationItems(in: obj)
        guard !items.isEmpty else {
            warnings.append("未找到 translations 数组")
            return ParseResult(translations: [:], warnings: warnings, missingIDs: expectedIDs)
        }

        // 5) 逐条校验 ID 与译文
        let expected = Set(expectedIDs)
        var seen = Set<Int>()
        for (index, item) in items.enumerated() {
            guard let validID = translationID(item["id"]) else {
                warnings.append("第 \(index + 1) 条缺少有效 ID，已丢弃")
                continue
            }
            guard expected.contains(validID) else {
                warnings.append("ID \(validID) 不在原始 OCR 范围内，已丢弃")
                continue
            }
            guard !seen.contains(validID) else {
                warnings.append("ID \(validID) 重复，保留第一次出现的结果")
                continue
            }

            // 多模态识图模式下，若模型明确指出该框并非文字（如图标/噪点），跳过而不视为缺失
            if (item["empty"] as? Bool) == true || (item["skip"] as? Bool) == true {
                skippedIDs.insert(validID)
                seen.insert(validID)
                continue
            }

            for sourceKey in ["source", "original"] {
                if let s = item[sourceKey] as? String {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        sources[validID] = trimmed
                        break
                    }
                }
            }

            // 译文字段兼容多种命名
            var translation: String?
            for key in ["translation", "text", "translated", "result", "value", "content"] {
                if let v = item[key] as? String, !v.isEmpty {
                    translation = v
                    break
                }
            }
            guard let t = translation?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
                warnings.append("ID \(validID) 缺少译文内容")
                continue
            }
            // 译文不应包含原样的 ID 标记或多余引号
            let cleaned = cleanTranslation(t)
            guard !cleaned.isEmpty else {
                warnings.append("ID \(validID) 译文为空")
                continue
            }
            // 部分模型沿用输入的 ocr_context.blocks 结构。仅接收确实改写了原文的条目。
            if usesInputFormat {
                guard let source = sourceTexts[validID],
                      source.filter({ !$0.isWhitespace }) != cleaned.filter({ !$0.isWhitespace }) else {
                    warnings.append("ID \(validID) 无法确认已翻译，已丢弃")
                    continue
                }
            }
            result[validID] = cleaned
            seen.insert(validID)
        }

        let missing = expectedIDs.filter { result[$0] == nil && !skippedIDs.contains($0) }.sorted()
        if !missing.isEmpty {
            warnings.append("缺少 \(missing.count) 条译文（ID: \(missing.prefix(8).map(String.init).joined(separator: ","))\(missing.count > 8 ? "…" : "")）")
        }
        return ParseResult(translations: result, sources: sources, skippedIDs: skippedIDs,
                           warnings: warnings, missingIDs: missing)
    }

    private static func translationItems(in json: Any) -> (items: [[String: Any]], usesInputFormat: Bool) {
        if let array = json as? [Any] {
            return (array.compactMap { $0 as? [String: Any] }, false)
        }
        guard let object = json as? [String: Any] else { return ([], false) }
        for key in ["translations", "translation", "items", "results", "data"] {
            guard let array = object[key] as? [Any] else { continue }
            let items = array.compactMap { $0 as? [String: Any] }
            if !items.isEmpty { return (items, false) }
        }
        if let context = object["ocr_context"] as? [String: Any],
           let blocks = context["blocks"] as? [Any] {
            return (blocks.compactMap { $0 as? [String: Any] }, true)
        }
        return (object["id"] == nil ? [] : [object], false)
    }

    private static func translationID(_ value: Any?) -> Int? {
        if let text = value as? String {
            return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // JSONSerialization 将布尔值也桥接为 NSNumber，不能把 true 当成第 1 行。
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: number)
    }

    // MARK: - 文本清理

    /// 剥离 reasoning 模型的思考过程
    static func stripThinking(_ s: String) -> String {
        var text = s
        // 移除 <think>...</think>
        while let start = text.range(of: "<think>") {
            if let end = text.range(of: "</think>", range: start.upperBound..<text.endIndex) {
                text.removeSubrange(start.lowerBound..<end.upperBound)
            } else {
                // 未闭合的思考块：截断到末尾
                text = String(text[..<start.lowerBound])
                break
            }
        }
        return text
    }

    /// 剥离 Markdown 代码块标记
    static func stripCodeFence(_ s: String) -> String {
        var text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            if let fence = text.range(of: "```", options: .backwards) {
                text = String(text[..<fence.lowerBound])
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 提取最外层对象或数组，忽略正文前的 [说明] 和字符串中的括号。
    static func extractJSONObject(_ s: String) -> String? {
        var depth = 0
        var start: String.Index?
        var containsObject = false
        var inString = false
        var escaped = false
        for i in s.indices {
            let c = s[i]
            if inString {
                if escaped { escaped = false; continue }
                if c == "\\" { escaped = true; continue }
                if c == "\"" { inString = false }
                continue
            }
            if c == "\"" && depth > 0 { inString = true; continue }
            if c == "{" || c == "[" {
                if depth == 0 { start = i }
                if c == "{" { containsObject = true }
                depth += 1
            } else if depth > 0 && (c == "}" || c == "]") {
                depth -= 1
                if depth == 0, containsObject, let st = start {
                    return String(s[st...i])
                }
            }
        }
        // 未闭合：返回从起始到末尾（可能截断）
        if let st = start, depth > 0 {
            return String(s[st...])
        }
        return nil
    }

    /// 修复常见 JSON 语法错误
    static func repairJSON(_ s: String) -> String? {
        var text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // 补齐未闭合的括号
        var depthBrace = 0, depthBracket = 0
        var inString = false, escaped = false
        for c in text {
            if inString {
                if escaped { escaped = false; continue }
                if c == "\\" { escaped = true; continue }
                if c == "\"" { inString = false }
                continue
            }
            if c == "\"" { inString = true }
            else if c == "{" { depthBrace += 1 }
            else if c == "}" { depthBrace -= 1 }
            else if c == "[" { depthBracket += 1 }
            else if c == "]" { depthBracket -= 1 }
        }
        if inString { text += "\"" }
        // 移除尾部逗号
        while let r = text.range(of: ",", options: .backwards) {
            let after = text[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if after.isEmpty || after.hasPrefix("]") || after.hasPrefix("}") {
                text.remove(at: r.lowerBound)
            } else { break }
        }
        for _ in 0..<max(0, depthBracket) { text += "]" }
        for _ in 0..<max(0, depthBrace) { text += "}" }
        return text
    }

    /// 清理译文中的多余标记
    static func cleanTranslation(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // 去掉成对的首尾引号（模型有时多包一层）
        if t.count >= 2, t.hasPrefix("\""), t.hasSuffix("\"") {
            let inner = String(t.dropFirst().dropLast())
            if !inner.contains("\"") { t = inner }
        }
        // 去掉残留的 "id:" 前缀
        if let r = t.range(of: #"^\s*"?id"?\s*:\s*\d+\s*[,，]\s*"#, options: .regularExpression) {
            t.removeSubrange(r)
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 补救

    /// 对缺失的条目用原文兜底（保证译文不会错位：缺失处显示原文）
    static func fillMissing(_ result: [Int: String], lines: [OCRLine]) -> [Int: String] {
        var filled = result
        for line in lines where filled[line.id] == nil {
            filled[line.id] = line.text
        }
        return filled
    }
}
