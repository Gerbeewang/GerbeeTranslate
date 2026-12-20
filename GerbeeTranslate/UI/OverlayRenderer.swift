import AppKit
import CoreGraphics
import Vision
import Accelerate

/// 背景修补与译文排版。
/// 目标：让译文「长在」原文位置上——先用原文区域附近的背景色抹掉原文字，再按原位置绘制译文。
enum OverlayRenderer {

    // MARK: - 背景修补

    // Requires `import Accelerate` in OverlayRenderer.swift.
    // Pixels use explicit sRGB RGBA8; OCR rectangles and memory rows are top-down.
    // Sample only the immutable source, never the progressively repaired output.
    static func inpaint(image: CGImage, regions: [CGRect]) -> CGImage? {
        let started = ContinuousClock.now
        let w = image.width, h = image.height
        guard w > 0, h > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                        CGImageAlphaInfo.premultipliedLast.rawValue),
              let memory = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let rowBytes = context.bytesPerRow
        let output = memory.assumingMemoryBound(to: UInt8.self)
        let source = Data(bytes: output, count: rowBytes * h)
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let boxes = regions.compactMap { rect -> CGRect? in
            guard rect.minX.isFinite, rect.minY.isFinite,
                  rect.width.isFinite, rect.height.isFinite,
                  rect.width > 0, rect.height > 0 else { return nil }
            let clipped = rect.insetBy(dx: -2, dy: -2).integral.intersection(bounds)
            return clipped.isNull || clipped.isEmpty ? nil : clipped
        }
        // One byte per image pixel makes exclusion independent of the number of OCR lines.
        var excluded = [UInt8](repeating: 0, count: w * h)
        for box in boxes {
            let x0 = Int(box.minX), x1 = Int(box.maxX)
            for y in Int(box.minY)..<Int(box.maxY) {
                for x in x0..<x1 { excluded[y * w + x] = 1 }
            }
        }
        var flatCount = 0, gradientCount = 0, complexCount = 0, filledPixels = 0
        let succeeded = source.withUnsafeBytes { bytes -> Bool in
            let original = bytes.bindMemory(to: UInt8.self)
            for box in boxes {
                let x0 = Int(box.minX), y0 = Int(box.minY)
                let rw = Int(box.width), rh = Int(box.height)
                let x1 = x0 + rw, y1 = y0 + rh
                let invalid = InpaintColor(repeating: -1)
                var top = [InpaintColor](repeating: invalid, count: rw)
                var bottom = top
                var left = [InpaintColor](repeating: invalid, count: rh)
                var right = left
                var sum = InpaintColor.zero
                var squareSum = InpaintColor.zero
                var sampleCount = 0
                // Bounded outward search cannot accidentally clamp onto text at image edges.
                // Edge profiles are O(perimeter); no sampling occurs in the area pixel loop.
                for x in 0..<rw {
                    top[x] = inpaintEdgeSample(original, excluded, w, h, rowBytes,
                                               x0 + x, y0 - 1, 0, -1)
                    bottom[x] = inpaintEdgeSample(original, excluded, w, h, rowBytes,
                                                  x0 + x, y1, 0, 1)
                    if top[x].w >= 0 {
                        sum += top[x]; squareSum += top[x] * top[x]; sampleCount += 1
                    }
                    if bottom[x].w >= 0 {
                        sum += bottom[x]; squareSum += bottom[x] * bottom[x]; sampleCount += 1
                    }
                }
                for y in 0..<rh {
                    left[y] = inpaintEdgeSample(original, excluded, w, h, rowBytes,
                                                x0 - 1, y0 + y, -1, 0)
                    right[y] = inpaintEdgeSample(original, excluded, w, h, rowBytes,
                                                 x1, y0 + y, 1, 0)
                    if left[y].w >= 0 {
                        sum += left[y]; squareSum += left[y] * left[y]; sampleCount += 1
                    }
                    if right[y].w >= 0 {
                        sum += right[y]; squareSum += right[y] * right[y]; sampleCount += 1
                    }
                }
                guard sampleCount > 0 else {
                    AppPaths.log("inpaint failed: no unmasked edge samples rect=\(box)")
                    return false
                }
                let mean = sum / Float(sampleCount)
                let variance = squareSum / Float(sampleCount) - mean * mean
                let rgbVariance = max(0, (variance.x + variance.y + variance.z) / 3)
                filledPixels += rw * rh
                if rgbVariance < 36 {
                    flatCount += 1
                    let color = inpaintPacked(mean)
                    for y in y0..<y1 {
                        let row = y * rowBytes
                        for x in x0..<x1 { inpaintStore(output, row + x * 4, color) }
                    }
                    continue
                }

                // Missing edge samples are interpolated, not replaced by text or black pixels.
                // Completely unavailable edges (e.g. top edge of the screenshot) use the mean.
                inpaintCompleteEdge(&top, fallback: mean)
                inpaintCompleteEdge(&bottom, fallback: mean)
                inpaintCompleteEdge(&left, fallback: mean)
                inpaintCompleteEdge(&right, fallback: mean)
                let tl = (inpaintEdgeEnd(top, first: true) + inpaintEdgeEnd(left, first: true)) * 0.5
                let tr = (inpaintEdgeEnd(top, first: false) + inpaintEdgeEnd(right, first: true)) * 0.5
                let bl = (inpaintEdgeEnd(bottom, first: true) + inpaintEdgeEnd(left, first: false)) * 0.5
                let br = (inpaintEdgeEnd(bottom, first: false) + inpaintEdgeEnd(right, first: false)) * 0.5
                var residual: Float = 0
                for x in 0..<rw {
                    let u = Float(x) / Float(max(1, rw - 1))
                    residual += inpaintRGBError(top[x], tl + (tr - tl) * u)
                    residual += inpaintRGBError(bottom[x], bl + (br - bl) * u)
                }
                for y in 0..<rh {
                    let v = Float(y) / Float(max(1, rh - 1))
                    residual += inpaintRGBError(left[y], tl + (bl - tl) * v)
                    residual += inpaintRGBError(right[y], tr + (br - tr) * v)
                }
                residual /= Float(2 * (rw + rh) * 3)
                if residual < 64 {
                    gradientCount += 1
                    for y in 0..<rh {
                        let v = Float(y) / Float(max(1, rh - 1))
                        let a = tl + (bl - tl) * v
                        let b = tr + (br - tr) * v
                        let step = (b - a) / Float(max(1, rw - 1))
                        let row = (y0 + y) * rowBytes + x0 * 4
                        var color = a
                        for x in 0..<rw {
                            inpaintStore(output, row + x * 4, inpaintPacked(color))
                            color += step
                        }
                    }
                } else {
                    complexCount += 1
                    top = inpaintSmoothEdge(top)
                    bottom = inpaintSmoothEdge(bottom)
                    left = inpaintSmoothEdge(left)
                    right = inpaintSmoothEdge(right)
                    // Restrict Accelerate scratch buffers and convolution to this rectangle.
                    let patchRowBytes = rw * 4
                    var patch = [UInt8](repeating: 0, count: patchRowBytes * rh)
                    var blurred = patch
                    for y in 0..<rh {
                        let v = Float(y + 1) / Float(rh + 1)
                        let distanceY = Float(min(y + 1, rh - y))
                        let row = y * patchRowBytes
                        for x in 0..<rw {
                            let u = Float(x + 1) / Float(rw + 1)
                            let horizontal = left[y] + (right[y] - left[y]) * u
                            let vertical = top[x] + (bottom[x] - top[x]) * v
                            let distanceX = Float(min(x + 1, rw - x))
                            let color = (horizontal * distanceY + vertical * distanceX) /
                                (distanceX + distanceY)
                            let packed = inpaintPacked(color)
                            let offset = row + x * 4
                            patch[offset] = packed.x; patch[offset + 1] = packed.y
                            patch[offset + 2] = packed.z; patch[offset + 3] = packed.w
                        }
                    }
                    // A channel-wise box filter applies identically to RGBA and ARGB layouts.
                    let kernel = UInt32(min(7, max(1, (min(rw, rh) / 4) | 1)))
                    let error = patch.withUnsafeMutableBytes { sourceBytes in
                        blurred.withUnsafeMutableBytes { destinationBytes in
                            var sourceBuffer = vImage_Buffer(data: sourceBytes.baseAddress!,
                                height: vImagePixelCount(rh), width: vImagePixelCount(rw), rowBytes: patchRowBytes)
                            var destinationBuffer = vImage_Buffer(data: destinationBytes.baseAddress!,
                                height: vImagePixelCount(rh), width: vImagePixelCount(rw), rowBytes: patchRowBytes)
                            return vImageBoxConvolve_ARGB8888(&sourceBuffer, &destinationBuffer, nil,
                                0, 0, kernel, kernel, nil, vImage_Flags(kvImageEdgeExtend))
                        }
                    }
                    guard error == kvImageNoError else {
                        AppPaths.log("inpaint failed: vImageBoxConvolve error=\(error)")
                        return false
                    }
                    blurred.withUnsafeBytes { blurredBytes in
                        for y in 0..<rh {
                            memcpy(output + (y0 + y) * rowBytes + x0 * 4,
                                   blurredBytes.baseAddress! + y * patchRowBytes, patchRowBytes)
                        }
                    }
                }
            }
            return true
        }
        guard succeeded else { return nil }
        let image = context.makeImage()
        AppPaths.log("inpaint size=\(w)x\(h) regions=\(boxes.count) pixels=\(filledPixels) flat=\(flatCount) gradient=\(gradientCount) complex=\(complexCount) elapsed=\(started.duration(to: .now))")
        return image
    }

    private typealias InpaintColor = SIMD4<Float>

    private static func inpaintEdgeSample(_ source: UnsafeBufferPointer<UInt8>, _ excluded: [UInt8],
                                          _ w: Int, _ h: Int, _ rowBytes: Int,
                                          _ x: Int, _ y: Int, _ dx: Int, _ dy: Int) -> InpaintColor {
        for distance in 0..<24 {
            let sx = x + dx * distance, sy = y + dy * distance
            guard sx >= 0, sx < w, sy >= 0, sy < h else { break }
            if excluded[sy * w + sx] == 0 {
                let offset = sy * rowBytes + sx * 4
                return InpaintColor(Float(source[offset]), Float(source[offset + 1]),
                                    Float(source[offset + 2]), Float(source[offset + 3]))
            }
        }
        return InpaintColor(repeating: -1)
    }

    private static func inpaintCompleteEdge(_ edge: inout [InpaintColor], fallback: InpaintColor) {
        guard let first = edge.firstIndex(where: { $0.w >= 0 }) else {
            for index in edge.indices { edge[index] = fallback }
            return
        }
        for index in 0..<first { edge[index] = edge[first] }
        var last = first
        for index in (first + 1)..<edge.count where edge[index].w >= 0 {
            let delta = (edge[index] - edge[last]) / Float(index - last)
            if index - last > 1 {
                for gap in (last + 1)..<index { edge[gap] = edge[last] + delta * Float(gap - last) }
            }
            last = index
        }
        if last + 1 < edge.count {
            for index in (last + 1)..<edge.count { edge[index] = edge[last] }
        }
    }

    private static func inpaintEdgeEnd(_ edge: [InpaintColor], first: Bool) -> InpaintColor {
        let count = min(5, edge.count)
        let start = first ? 0 : edge.count - count
        var sum = InpaintColor.zero
        for index in start..<(start + count) { sum += edge[index] }
        return sum / Float(count)
    }

    private static func inpaintSmoothEdge(_ edge: [InpaintColor]) -> [InpaintColor] {
        let radius = 3
        var result = [InpaintColor](repeating: .zero, count: edge.count)
        var sum = InpaintColor.zero
        var lo = 0, hi = 0
        for index in edge.indices {
            let upper = min(edge.count, index + radius + 1)
            while hi < upper { sum += edge[hi]; hi += 1 }
            let lower = max(0, index - radius)
            while lo < lower { sum -= edge[lo]; lo += 1 }
            result[index] = sum / Float(hi - lo)
        }
        return result
    }

    private static func inpaintRGBError(_ a: InpaintColor, _ b: InpaintColor) -> Float {
        let d = a - b
        return d.x * d.x + d.y * d.y + d.z * d.z
    }

    private static func inpaintPacked(_ color: InpaintColor) -> SIMD4<UInt8> {
        SIMD4(UInt8(clamping: Int(color.x.rounded())), UInt8(clamping: Int(color.y.rounded())),
              UInt8(clamping: Int(color.z.rounded())), UInt8(clamping: Int(color.w.rounded())))
    }

    private static func inpaintStore(_ ptr: UnsafeMutablePointer<UInt8>, _ offset: Int, _ color: SIMD4<UInt8>) {
        ptr[offset] = color.x; ptr[offset + 1] = color.y
        ptr[offset + 2] = color.z; ptr[offset + 3] = color.w
    }


    /// 采样某个区域附近的背景色（用于决定译文文字颜色）
    private static func backgroundColor(of image: CGImage, pixels: CFData?, around rect: CGRect) -> (r: CGFloat, g: CGFloat, b: CGFloat, luminance: CGFloat) {
        let w = image.width, h = image.height
        guard let data = pixels,
              let ptr = CFDataGetBytePtr(data) else {
            return (1, 1, 1, 1)
        }
        let bpr = image.bytesPerRow
        let x0 = max(0, Int(rect.minX)), y0 = max(0, Int(rect.minY))
        let x1 = min(w, Int(rect.maxX)), y1 = min(h, Int(rect.maxY))
        guard x1 > x0, y1 > y0 else { return (1, 1, 1, 1) }
        // 取区域内出现频率最高的颜色（众数），最能代表背景
        var counts: [Int: Int] = [:]
        let stepX = max(1, (x1 - x0) / 20), stepY = max(1, (y1 - y0) / 20)
        for y in stride(from: y0, to: y1, by: stepY) {
            for x in stride(from: x0, to: x1, by: stepX) {
                let o = y * bpr + x * 4
                let key = (Int(ptr[o]) << 16) | (Int(ptr[o + 1]) << 8) | Int(ptr[o + 2])
                counts[key, default: 0] += 1
            }
        }
        guard let best = counts.max(by: { $0.value < $1.value })?.key else { return (1, 1, 1, 1) }
        let r = CGFloat((best >> 16) & 0xFF) / 255
        let g = CGFloat((best >> 8) & 0xFF) / 255
        let b = CGFloat(best & 0xFF) / 255
        let lum = 0.299 * r + 0.587 * g + 0.114 * b
        return (r, g, b, lum)
    }

    // MARK: - TextKit layout, in capture pixels with a top-left origin

    /// Keep the same glyph metrics for the bitmap, the selectable overlay and its hit boxes.
    struct TextLayout {
        let id: Int
        let storage: NSTextStorage
        let container: NSTextContainer
        let frame: CGRect
        var angle: CGFloat
    }

    struct Composite {
        let background: CGImage
        let blocks: [TextLayout]
        let image: CGImage
        var hitRegions: [Int: CGRect] {
            Dictionary(uniqueKeysWithValues: blocks.map { ($0.id, $0.frame) })
        }
    }

    @MainActor
    private static func layout(_ text: String, line: OCRLine, slot: CGRect,
                               color: NSColor, style: OverlayStyle) -> TextLayout {
        let paragraph = OCRLineGrouper.isParagraph(line)
        // The height of an entire paragraph is not a font size. Use a typical printed row.
        let heights = (line.sourceRegions ?? [line.boundingBox]).map(\.height).sorted()
        let rowHeight = heights.isEmpty ? line.lineHeight : heights[heights.count / 2]
        let minimum = max(7, style.minFontSize * style.fontScale)
        let preferred = max(minimum, min(style.maxFontSize, rowHeight * 0.82) * style.fontScale)
        let container = NSTextContainer(size: CGSize(width: slot.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        let manager = NSLayoutManager()
        manager.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(manager)
        let format = NSMutableParagraphStyle()
        format.alignment = style.isRTL ? .right : .natural
        format.lineBreakMode = .byWordWrapping

        func measure(_ size: CGFloat) -> CGSize {
            let font = NSFont(name: style.fontName, size: size) ?? NSFont.systemFont(ofSize: size)
            format.lineSpacing = paragraph ? max(1, size * 0.16) : 0
            storage.setAttributedString(NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: format.copy()
            ]))
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            return CGSize(width: ceil(used.width), height: ceil(used.maxY))
        }
        func fits(_ size: CGSize) -> Bool {
            size.width <= slot.width && size.height <= slot.height
        }
        var measured = measure(preferred)
        if !fits(measured) {
            var low = minimum, high = preferred
            while high - low > 0.25 {
                let mid = (low + high) / 2
                if fits(measure(mid)) { low = mid } else { high = mid }
            }
            measured = measure(low)
        }
        let frame = CGRect(origin: slot.origin, size: CGSize(width: slot.width, height: max(1, measured.height)))
        return TextLayout(id: line.id, storage: storage, container: container, frame: frame,
                          angle: abs(line.angle) > 0.02 ? line.angle : 0)
    }

    @MainActor
    static func composite(base: CGImage, lines: [OCRLine], translations: [Int: String],
                          style: OverlayStyle) -> Composite? {
        let bounds = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let rows = lines.filter {
            translations[$0.id]?.isEmpty == false && !$0.boundingBox.intersection(bounds).isEmpty
        }.sorted { $0.boundingBox.minY < $1.boundingBox.minY }
        let pixels = base.dataProvider?.data
        var blocks: [TextLayout] = []
        var backdrops: [(CGRect, NSColor)] = []
        var bottom = bounds.maxY
        for line in rows {
            guard let text = translations[line.id] else { continue }
            let region = line.boundingBox.intersection(bounds)
            let paragraph = OCRLineGrouper.isParagraph(line)
            let gap: CGFloat = paragraph ? 5 : 1
            var left = floor(region.minX), right = ceil(region.maxX)
            // Detector padding can cross a neighbour's box. Split it at their common edge.
            for other in rows where other.id != line.id {
                let b = other.boundingBox
                let overlap = min(region.maxY, b.maxY) - max(region.minY, b.minY)
                guard overlap > min(region.height, b.height) * 0.55 else { continue }
                if b.midX > region.midX && b.minX < right {
                    right = min(right, floor((region.maxX + b.minX) / 2))
                } else if b.midX < region.midX && b.maxX > left {
                    left = max(left, ceil((region.minX + b.maxX) / 2))
                }
            }
            let minimumWidth = min(bounds.width, max(12, ceil(style.minFontSize * style.fontScale * 2)))
            left = min(left, bounds.maxX - minimumWidth)
            right = min(bounds.maxX, max(left + minimumWidth, right))
            // Never paint over the next paragraph or into a different column. At the
            // minimum size, move only subsequent intersecting blocks, preserving all text.
            var top = floor(region.minY)
            for item in blocks where item.frame.minX < right && item.frame.maxX > left {
                top = max(top, item.frame.maxY + gap)
            }
            var limit = min(bounds.maxY, ceil(region.maxY + (paragraph ? min(10, region.height * 0.15) : region.height * 0.35)))
            for next in rows where next.boundingBox.minY > region.midY {
                let b = next.boundingBox
                if b.minX < right && b.maxX > left { limit = min(limit, floor(b.minY) - gap) }
            }
            let slot = CGRect(x: left, y: top, width: right - left, height: max(1, limit - top))
            let bg = backgroundColor(of: base, pixels: pixels, around: region)
            let color = style.customTextColor ?? (bg.luminance > 0.55
                ? NSColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1)
                : NSColor(red: 0.97, green: 0.97, blue: 0.98, alpha: 1))
            var item = layout(text, line: line, slot: slot, color: color, style: style)
            if item.angle != 0 {
                let rotated = CGRect(origin: .zero, size: item.frame.size)
                    .applying(CGAffineTransform(rotationAngle: item.angle))
                    .offsetBy(dx: left, dy: top)
                if !bounds.contains(rotated) || rows.contains(where: {
                    $0.id != line.id && $0.boundingBox.intersects(rotated)
                }) {
                    item.angle = 0
                }
            }
            blocks.append(item)
            bottom = max(bottom, item.frame.maxY)
            if paragraph || item.frame.maxY > region.maxY + 2 {
                let fill = NSColor(red: bg.r, green: bg.g, blue: bg.b, alpha: style.backdropOpacity)
                backdrops.append((paragraph ? region.union(item.frame) : item.frame, fill))
            }
        }

        let w = base.width, h = Int(ceil(bottom))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        for line in rows {
            for source in line.sourceRegions ?? [line.boundingBox] {
                let rect = source.insetBy(dx: -2, dy: -2).integral.intersection(bounds)
                guard !rect.isEmpty, let patch = base.cropping(to: rect) else { continue }
                ctx.draw(patch, in: CGRect(x: rect.minX, y: CGFloat(h) - rect.maxY,
                                          width: rect.width, height: rect.height))
            }
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        // Paint all backgrounds first. A later paragraph must never erase an earlier glyph.
        for (rect, color) in backdrops {
            ctx.setFillColor(color.cgColor)
            ctx.fill(rect)
        }
        guard let background = ctx.makeImage() else { return nil }
        for block in blocks {
            guard let manager = block.container.layoutManager else { continue }
            ctx.saveGState()
            ctx.translateBy(x: block.frame.minX, y: block.frame.minY)
            ctx.rotate(by: block.angle)
            manager.drawGlyphs(forGlyphRange: manager.glyphRange(for: block.container), at: .zero)
            ctx.restoreGState()
        }
        guard let image = ctx.makeImage() else { return nil }
        AppPaths.log("overlay layout source=\(base.width)x\(base.height) output=\(w)x\(h) regions=\(blocks.count)")
        return Composite(background: background, blocks: blocks, image: image)
    }
}

/// 译文外观样式
struct OverlayStyle: Codable, Equatable {
    var fontName: String = "PingFang SC"
    var fontScale: CGFloat = 1.0
    var maxFontSize: CGFloat = 34
    var minFontSize: CGFloat = 9
    /// 译文溢出原文区域时的背景衬底不透明度
    var backdropOpacity: CGFloat = 0.82
    /// 自定义文字颜色（nil = 自动根据背景明暗决定）
    var customTextColor: NSColor?
    /// 是否自动关闭悬浮窗口（秒，0 = 不自动关闭）
    var autoCloseSeconds: Double = 0
    var isRTL: Bool = false

    enum CodingKeys: String, CodingKey {
        case fontName, fontScale, maxFontSize, minFontSize, backdropOpacity, autoCloseSeconds, isRTL, colorComponents
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fontName = try c.decodeIfPresent(String.self, forKey: .fontName) ?? "PingFang SC"
        fontScale = try c.decodeIfPresent(CGFloat.self, forKey: .fontScale) ?? 1.0
        maxFontSize = try c.decodeIfPresent(CGFloat.self, forKey: .maxFontSize) ?? 34
        minFontSize = try c.decodeIfPresent(CGFloat.self, forKey: .minFontSize) ?? 9
        backdropOpacity = try c.decodeIfPresent(CGFloat.self, forKey: .backdropOpacity) ?? 0.82
        autoCloseSeconds = try c.decodeIfPresent(Double.self, forKey: .autoCloseSeconds) ?? 0
        isRTL = try c.decodeIfPresent(Bool.self, forKey: .isRTL) ?? false
        if let comps = try c.decodeIfPresent([CGFloat].self, forKey: .colorComponents), comps.count == 4 {
            customTextColor = NSColor(srgbRed: comps[0], green: comps[1], blue: comps[2], alpha: comps[3])
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(fontName, forKey: .fontName)
        try c.encode(fontScale, forKey: .fontScale)
        try c.encode(maxFontSize, forKey: .maxFontSize)
        try c.encode(minFontSize, forKey: .minFontSize)
        try c.encode(backdropOpacity, forKey: .backdropOpacity)
        try c.encode(autoCloseSeconds, forKey: .autoCloseSeconds)
        try c.encode(isRTL, forKey: .isRTL)
        if let col = customTextColor?.usingColorSpace(.sRGB) {
            try c.encode([col.redComponent, col.greenComponent, col.blueComponent, col.alphaComponent],
                         forKey: .colorComponents)
        }
    }
}

/// 外观设置存储
@MainActor
final class AppearanceStore: ObservableObject {
    static let shared = AppearanceStore()

    @Published var style: OverlayStyle {
        didSet { save() }
    }
    /// 悬浮窗口行为：置顶 / 普通
    @Published var alwaysOnTop: Bool {
        didSet { UserDefaults.standard.set(alwaysOnTop, forKey: "ui.alwaysOnTop") }
    }

    private init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "ui.style"),
           let decoded = try? JSONDecoder().decode(OverlayStyle.self, from: data) {
            style = decoded
        } else {
            style = OverlayStyle()
        }
        alwaysOnTop = d.object(forKey: "ui.alwaysOnTop") as? Bool ?? true
    }

    private func save() {
        if let data = try? JSONEncoder().encode(style) {
            UserDefaults.standard.set(data, forKey: "ui.style")
        }
    }

    /// 可用字体列表
    static var availableFonts: [String] {
        let preferred = ["PingFang SC", "Hiragino Sans GB", "STHeiti", "Songti SC", "Kaiti SC",
                         "SF Pro", "Helvetica Neue", "Arial", "Menlo"]
        let installed = Set(NSFontManager.shared.availableFontFamilies)
        return preferred.filter { installed.contains($0) }
    }
}
