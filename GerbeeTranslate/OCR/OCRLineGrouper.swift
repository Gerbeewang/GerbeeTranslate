import Foundation
import CoreGraphics

/// Merge fragments on a baseline for both OCR modes. Only still screenshots combine printed rows.
enum OCRLineGrouper {
    /// Screenshot OCR reports printed rows. Translate wrapped prose together so that the
    /// model can finish a sentence and the overlay can wrap it to the target language.
    static func paragraphs(_ lines: [OCRLine], characterLimit: Int = 900, geometryOnly: Bool = false) -> [OCRLine] {
        guard lines.count > 1 else { return lines }
        let rows = mergeAdjacentFragments(lines, prose: true, characterLimit: characterLimit, geometryOnly: geometryOnly)
        var used = Set<Int>()
        var result: [OCRLine] = []
        let order = rows.indices.sorted { rows[$0].boundingBox.minY < rows[$1].boundingBox.minY }
        for i in order where !used.contains(i) {
            used.insert(i)
            var block = rows[i], last = block
            var count = 1
            while isHorizontal(last), !containsRTL(last.text) {
                let a = last.boundingBox
                // Short controls, headings and individual table cells stay independent.
                guard a.width >= a.height * 8,
                      (geometryOnly || last.text.count >= 12),
                      a.width >= block.boundingBox.width * 0.57 else { break }
                if geometryOnly {
                    // 纯几何模式下无标点信息：明显短于段落宽度的行通常是段尾，同时限制单段最大行数防止整页合并
                    if count >= 12 || a.width < block.boundingBox.width * 0.80 { break }
                } else if a.width < block.boundingBox.width * 0.83,
                          let end = last.text.last, ".!?。！？".contains(end) { break }
                guard let j = order.first(where: { j in
                    if used.contains(j) { return false }
                    let b = rows[j].boundingBox
                    return b.midY > a.midY + a.height * 0.60 && b.midY < a.midY + a.height * 1.85 &&
                        b.maxX > a.minX && b.minX < a.maxX
                }) else { break }
                let next = rows[j], b = next.boundingBox
                let h = (a.height + b.height) * 0.5
                let indent = a.minX - b.minX
                guard next.appGroup == last.appGroup, isHorizontal(next), !containsRTL(next.text),
                      h > 0, abs(a.height - b.height) <= h * 0.31,
                      b.midY - a.midY <= h * 1.64,
                      abs(indent) <= h * 0.70 || (count == 1 && indent > 0 && indent <= h * 2),
                      b.width <= block.boundingBox.width * 1.28,
                      geometryOnly || (
                        !next.text.hasPrefix("•") && !next.text.hasPrefix("●") &&
                        !next.text.hasPrefix("- ") && !next.text.hasPrefix("– ") &&
                        next.text.range(of: #"^(?:\d+[.)、]|\[\d+\])\s"#, options: .regularExpression) == nil
                      ) else { break }
                let bounds = block.boundingBox.union(b)
                // Do not absorb an adjacent column or span over a separate label.
                guard !rows.indices.contains(where: { k in
                    k != j && !used.contains(k) && bounds.contains(CGPoint(x: rows[k].boundingBox.midX,
                                                                            y: rows[k].boundingBox.midY))
                }) else { break }
                let text = block.text.hasSuffix("-") || block.text.hasSuffix("‑")
                    ? block.text + next.text : joinText(block.text, next.text)
                guard text.count <= characterLimit else { break }
                block = OCRLine(id: block.id, text: text,
                                confidence: min(block.confidence, next.confidence),
                                quad: [CGPoint(x: bounds.minX, y: bounds.minY),
                                       CGPoint(x: bounds.maxX, y: bounds.minY),
                                       CGPoint(x: bounds.maxX, y: bounds.maxY),
                                       CGPoint(x: bounds.minX, y: bounds.maxY)],
                                appGroup: block.appGroup,
                                sourceRegions: (block.sourceRegions ?? [block.boundingBox]) +
                                    (next.sourceRegions ?? [b]))
                last = next
                count += 1
                used.insert(j)
            }
            result.append(block)
        }
        // Column order only for prose with a continuous vertical gutter. Ordinary UI
        // rows keep the recognizer's order, including minor baseline differences.
        result.sort { $0.id < $1.id }
        let ordered = result.sorted { $0.boundingBox.minX < $1.boundingBox.minX }
        var edge = ordered[0].boundingBox.maxX
        for i in ordered.indices.dropFirst() {
            let rect = ordered[i].boundingBox
            if rect.minX > edge,
               ordered[..<i].contains(where: isParagraph),
               ordered[i...].contains(where: isParagraph) {
                result = ordered[..<i].sorted { $0.id < $1.id } + ordered[i...].sorted { $0.id < $1.id }
                break
            }
            edge = max(edge, rect.maxX)
        }
        return result.enumerated().map { index, value in
            var line = value
            line.id = index + 1
            return line
        }
    }

    static func isParagraph(_ line: OCRLine) -> Bool {
        guard let parts = line.sourceRegions, let first = parts.first else { return false }
        return parts.contains { $0.midY - first.midY > 0.55 * first.height }
    }

    static func mergeAdjacentFragments(_ input: [OCRLine], prose: Bool = false,
                                       characterLimit: Int = .max,
                                       geometryOnly: Bool = false) -> [OCRLine] {
        var consumed = Set<Int>()
        var groups: [(firstIndex: Int, line: OCRLine)] = []
        // Geometry decides adjacency; the earliest input index preserves the engine's reading order.
        for index in input.indices.sorted(by: { input[$0].boundingBox.minX < input[$1].boundingBox.minX }) {
            guard !consumed.contains(index) else { continue }
            var members = [index]
            var length = input[index].text.count
            var last = index
            consumed.insert(index)
            while let next = input.indices.filter({ candidate in
                !consumed.contains(candidate) &&
                    canJoin(input[last], input[candidate], all: input, prose: prose, geometryOnly: geometryOnly)
            }).min(by: { input[$0].boundingBox.minX < input[$1].boundingBox.minX }) {
                length += 1 + input[next].text.count
                guard length <= characterLimit else { break }
                members.append(next)
                consumed.insert(next)
                last = next
            }
            var line = input[index]
            if members.count > 1 {
                let fragments = members.map { input[$0] }
                let bounds = fragments.dropFirst().reduce(line.boundingBox) { $0.union($1.boundingBox) }
                line = OCRLine(id: line.id,
                    text: fragments.dropFirst().reduce(line.text) { joinText($0, $1.text) },
                    confidence: fragments.map(\.confidence).min() ?? line.confidence,
                    quad: [CGPoint(x: bounds.minX, y: bounds.minY),
                           CGPoint(x: bounds.maxX, y: bounds.minY),
                           CGPoint(x: bounds.maxX, y: bounds.maxY),
                           CGPoint(x: bounds.minX, y: bounds.maxY)],
                    appGroup: line.appGroup,
                    sourceRegions: fragments.flatMap { $0.sourceRegions ?? [$0.boundingBox] })
            }
            groups.append((members.min()!, line))
        }
        return groups.sorted { $0.firstIndex < $1.firstIndex }.enumerated().map { offset, group in
            var line = group.line
            line.id = offset + 1
            return line
        }
    }

    private static func canJoin(_ left: OCRLine, _ right: OCRLine, all: [OCRLine], prose: Bool,
                                geometryOnly: Bool = false) -> Bool {
        guard left.appGroup == right.appGroup, aligned(left, right),
              !containsRTL(left.text), !containsRTL(right.text) else { return false }
        let a = left.boundingBox, b = right.boundingBox
        let height = min(a.height, b.height)
        guard b.minX > a.minX, b.maxX > a.maxX else { return false }
        let gap = b.minX - a.maxX
        // Expanded detector boxes may slightly overlap. Large overlaps indicate duplicate detections.
        guard gap >= -0.25 * height else { return false }
        let continuation = beginsWithOpeningBracket(right.text) || hasUnclosedBracket(left.text)
        let longFragments = prose && min(a.width, b.width) > height * 6
        // 纯几何检测（VNDetectTextRectanglesRequest）容易在全角标点（如“：”“—”）或宽空格处断框，适当放宽水平合并阈值
        let maxGapRatio: CGFloat = geometryOnly ? 1.9 : (continuation || longFragments ? 0.7 : 0.35)
        guard gap <= height * maxGapRatio else { return false }
        if (longFragments || geometryOnly), gap > 0, all.contains(where: { row in
            let box = row.boundingBox
            return abs(box.minX - b.minX) < height * 0.4 && abs(box.midY - b.midY) > height * 0.7 &&
                abs(box.midY - b.midY) < height * 5
        }) { return false }
        return !crossesRepeatedGutter(left, right, all: all)
    }

    private static func aligned(_ a: OCRLine, _ b: OCRLine) -> Bool {
        let x = a.boundingBox, y = b.boundingBox
        guard x.width > 0, x.height > 0, y.width > 0, y.height > 0,
              isHorizontal(a), isHorizontal(b) else { return false }
        let height = min(x.height, y.height)
        guard max(x.height, y.height) <= height * 1.25,
              abs(x.midY - y.midY) <= height * 0.18,
              min(x.maxY, y.maxY) - max(x.minY, y.minY) >= height * 0.8 else { return false }
        return true
    }

    private static func isHorizontal(_ line: OCRLine) -> Bool {
        guard line.quad.count == 4 else { return false }
        // Allow detector rounding noise, but leave genuinely rotated text in its original quad.
        let limit = CGFloat.pi / 90
        let bottom = atan2(line.quad[2].y - line.quad[3].y,
                           line.quad[2].x - line.quad[3].x)
        return abs(line.angle) <= limit && abs(bottom) <= limit
    }

    private static func crossesRepeatedGutter(_ left: OCRLine, _ right: OCRLine,
                                              all: [OCRLine]) -> Bool {
        let a = left.boundingBox, b = right.boundingBox
        guard b.minX > a.maxX else { return false }
        let height = min(a.height, b.height)
        // Two nearby rows sharing this boundary are more likely table columns than split text.
        for otherLeft in all {
            let c = otherLeft.boundingBox
            let rowDistance = abs(c.midY - a.midY)
            guard rowDistance >= height, rowDistance <= height * 6,
                  abs(c.maxX - a.maxX) <= height * 0.4 else { continue }
            if all.contains(where: { otherRight in
                let d = otherRight.boundingBox
                return d.minX > c.maxX && abs(d.minX - b.minX) <= height * 0.4 &&
                    aligned(otherLeft, otherRight)
            }) { return true }
        }
        return false
    }

    private static let opening = "([（【「『"
    private static let closing = ")]）】」』"

    private static func beginsWithOpeningBracket(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).first.map { opening.contains($0) } ?? false
    }

    private static func hasUnclosedBracket(_ text: String) -> Bool {
        var depth = 0
        for character in text {
            if opening.contains(character) { depth += 1 }
            if closing.contains(character) { depth = max(0, depth - 1) }
        }
        return depth > 0
    }

    private static func joinText(_ left: String, _ right: String) -> String {
        let a = left.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = right.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = a.last, let first = b.first else { return a + b }
        let noSpace = opening.contains(last) || (closing + ",.;:!?，。；：！？、").contains(first) ||
            isCJK(last) || isCJK(first)
        return a + (noSpace ? "" : " ") + b
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            (0x2E80...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) ||
                (0x20000...0x3134F).contains($0.value)
        }
    }

    private static func containsRTL(_ text: String) -> Bool {
        // Preserve the engine's logical order; a geometric left-to-right join cannot infer bidi order.
        text.unicodeScalars.contains {
            (0x0590...0x08FF).contains($0.value) || (0xFB1D...0xFDFF).contains($0.value) ||
                (0xFE70...0xFEFF).contains($0.value)
        }
    }
}
