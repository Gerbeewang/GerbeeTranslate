import Foundation
import CoreGraphics

/// Only joins close, nearly horizontal fragments with matching baselines and text heights.
/// It does not join wrapped lines, rotated text, or fragments across a repeated column gutter.
enum OCRLineGrouper {
    static func mergeAdjacentFragments(_ input: [OCRLine]) -> [OCRLine] {
        var consumed = Set<Int>()
        var groups: [(firstIndex: Int, line: OCRLine)] = []
        // Geometry decides adjacency; the earliest input index preserves the engine's reading order.
        for index in input.indices.sorted(by: { input[$0].boundingBox.minX < input[$1].boundingBox.minX }) {
            guard !consumed.contains(index) else { continue }
            var members = [index]
            var last = index
            consumed.insert(index)
            while let next = input.indices.filter({ candidate in
                !consumed.contains(candidate) &&
                    canJoin(input[last], input[candidate], all: input)
            }).min(by: { input[$0].boundingBox.minX < input[$1].boundingBox.minX }) {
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

    private static func canJoin(_ left: OCRLine, _ right: OCRLine, all: [OCRLine]) -> Bool {
        guard left.appGroup == right.appGroup, aligned(left, right),
              !containsRTL(left.text), !containsRTL(right.text) else { return false }
        let a = left.boundingBox, b = right.boundingBox
        let height = min(a.height, b.height)
        guard b.minX > a.minX, b.maxX > a.maxX else { return false }
        let gap = b.minX - a.maxX
        // Expanded detector boxes may slightly overlap. Large overlaps indicate duplicate detections.
        guard gap >= -0.25 * height else { return false }
        let continuation = beginsWithOpeningBracket(right.text) || hasUnclosedBracket(left.text)
        guard gap <= height * (continuation ? 0.7 : 0.35) else { return false }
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
