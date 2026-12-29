import AppKit
import CoreGraphics
import Foundation

/// 为多模态 API 生成 Set-of-Mark（编号标框）参考图与编码数据。
///
/// 策略：
/// 1. 在截图外围增加留白边框，让贴边文字块的编号徽章也能放在框外，避免遮挡文字。
/// 2. 依次尝试框外 6 个方位放置徽章；若所有编号均未遮挡任何文字框，仅发送 1 张标注图（省 token、低延迟）。
/// 3. 若版面极密集导致某个徽章不得不压到文字区域，则自动附带「干净原图 + 编号标注图」两张图，确保零遮挡识字。
enum VisionSetOfMark {

    struct EncodedPayload {
        /// OpenAI 兼容的 data URL 列表（1 张标注图，或 [原图, 标注图]）
        let imageDataURLs: [String]
        /// 渲染后的标注图（供诊断保存）
        let annotatedImage: CGImage
        /// 是否因版面密集而附带了干净原图
        let includesOriginalImage: Bool
        /// 总编码字节数（用于日志）
        let encodedBytes: Int
    }

    private static let maxLongestSide: CGFloat = 2048

    /// 高对比度、易区分的 6 色循环调色板
    private static let palette: [NSColor] = [
        NSColor(srgbRed: 0.90, green: 0.22, blue: 0.21, alpha: 1), // 红
        NSColor(srgbRed: 0.12, green: 0.47, blue: 0.92, alpha: 1), // 蓝
        NSColor(srgbRed: 0.09, green: 0.62, blue: 0.34, alpha: 1), // 绿
        NSColor(srgbRed: 0.61, green: 0.20, blue: 0.84, alpha: 1), // 紫
        NSColor(srgbRed: 0.86, green: 0.48, blue: 0.05, alpha: 1), // 橙
        NSColor(srgbRed: 0.85, green: 0.15, blue: 0.56, alpha: 1), // 玫红
    ]

    /// 生成多区域 Set-of-Mark 图片载荷
    static func makePayload(image: CGImage, lines: [OCRLine]) throws -> EncodedPayload {
        let (workingImage, scale) = downscaleIfNeeded(image, maxSide: maxLongestSide)
        let w = CGFloat(workingImage.width)
        let h = CGFloat(workingImage.height)

        // 外围留白：保证贴边文字块也能把编号徽章放到框外，且不压住原字
        let margin: CGFloat = 34
        let canvasW = Int(ceil(w + margin * 2))
        let canvasH = Int(ceil(h + margin * 2))

        let scaledBoxes: [(id: Int, rect: CGRect, color: NSColor)] = lines.enumerated().map { idx, line in
            let r = CGRect(
                x: line.boundingBox.minX * scale + margin,
                y: line.boundingBox.minY * scale + margin,
                width: max(2, line.boundingBox.width * scale),
                height: max(2, line.boundingBox.height * scale)
            )
            return (line.id, r, palette[idx % palette.count])
        }

        let (annotated, hasOverlap) = try renderAnnotated(
            base: workingImage,
            canvasWidth: canvasW,
            canvasHeight: canvasH,
            margin: margin,
            boxes: scaledBoxes
        )

        var urls: [String] = []
        var totalBytes = 0
        if hasOverlap {
            let orig = try encodeDataURL(workingImage)
            urls.append(orig.url)
            totalBytes += orig.bytes
        }
        let marked = try encodeDataURL(annotated)
        urls.append(marked.url)
        totalBytes += marked.bytes

        return EncodedPayload(
            imageDataURLs: urls,
            annotatedImage: annotated,
            includesOriginalImage: hasOverlap,
            encodedBytes: totalBytes
        )
    }

    /// 单个缺失区域的局部裁剪图（用于单条重试，体积极小且上下文清晰）
    static func makeSingleCropPayload(image: CGImage, line: OCRLine) throws -> EncodedPayload {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let padX = max(48, line.boundingBox.width * 0.25, line.boundingBox.height * 1.5)
        let padY = max(48, line.boundingBox.height * 1.8)
        let cropRect = line.boundingBox.insetBy(dx: -padX, dy: -padY).integral.intersection(bounds)
        guard !cropRect.isEmpty, let cropped = image.cropping(to: cropRect) else {
            return try makePayload(image: image, lines: [line])
        }

        let shiftedQuad = line.quad.map { CGPoint(x: $0.x - cropRect.minX, y: $0.y - cropRect.minY) }
        let shiftedRegions = line.sourceRegions?.map { $0.offsetBy(dx: -cropRect.minX, dy: -cropRect.minY) }
        let shifted = OCRLine(
            id: line.id,
            text: line.text,
            confidence: line.confidence,
            quad: shiftedQuad,
            appGroup: line.appGroup,
            sourceRegions: shiftedRegions
        )
        return try makePayload(image: cropped, lines: [shifted])
    }

    // MARK: - 渲染标注图

    private static func renderAnnotated(
        base: CGImage,
        canvasWidth: Int,
        canvasHeight: Int,
        margin: CGFloat,
        boxes: [(id: Int, rect: CGRect, color: NSColor)]
    ) throws -> (image: CGImage, hasTextOverlap: Bool) {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: canvasWidth,
                height: canvasHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw NSError(domain: "VisionSetOfMark", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "无法创建 Set-of-Mark 画布"
              ])
        }

        // 1) 中性灰底（仅露在四周留白区）
        ctx.setFillColor(CGColor(srgbRed: 0.14, green: 0.15, blue: 0.17, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))

        // 2) 绘制原图（CGContext 默认左下原点，翻转后按左上原点绘制更直观）
        let w = CGFloat(base.width)
        let h = CGFloat(base.height)
        ctx.draw(base, in: CGRect(x: margin, y: CGFloat(canvasHeight) - margin - h, width: w, height: h))

        // 切换到左上角原点坐标系，与 OCRLine.boundingBox 对齐
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        ctx.translateBy(x: 0, y: CGFloat(canvasHeight))
        ctx.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)

        // 原图边界细线，方便区分留白与内容
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
        ctx.setLineWidth(1)
        ctx.stroke(CGRect(x: margin - 0.5, y: margin - 0.5, width: w + 1, height: h + 1))

        let canvasBounds = CGRect(x: 2, y: 2, width: CGFloat(canvasWidth) - 4, height: CGFloat(canvasHeight) - 4)
        let allTextRects = boxes.map { $0.rect.insetBy(dx: -1, dy: -1) }
        let strokeWidth: CGFloat = max(1.5, min(2.5, max(w, h) / 700))
        let fontSize: CGFloat = max(11, min(15, round(max(w, h) / 95)))
        let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)

        // 3) 先画所有外扩边框（外扩 2px，不压住字形笔画）
        for item in boxes {
            let outline = item.rect.insetBy(dx: -2, dy: -2)
            let path = CGPath(roundedRect: outline, cornerWidth: 3, cornerHeight: 3, transform: nil)
            // 极淡底色外发光 + 清晰实线边框
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.65))
            ctx.setLineWidth(strokeWidth + 1.5)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.setStrokeColor(item.color.cgColor)
            ctx.setLineWidth(strokeWidth)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // 4) 放置编号徽章，优先选零遮挡位置
        var placedBadges: [CGRect] = []
        var hasTextOverlap = false

        for item in boxes {
            let label = "\(item.id)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: badgeFont,
                .foregroundColor: NSColor.white,
            ]
            let textSize = label.size(withAttributes: attrs)
            let badgeW = max(ceil(textSize.width) + 10, ceil(textSize.height) + 4)
            let badgeH = ceil(textSize.height) + 4
            let gap: CGFloat = 4
            let box = item.rect

            // 6 个框外候选方位 + 1 个框内兜底方位
            let candidates: [(rect: CGRect, inside: Bool)] = [
                (CGRect(x: box.minX - badgeW - gap, y: box.minY, width: badgeW, height: badgeH), false),
                (CGRect(x: box.minX, y: box.minY - badgeH - gap, width: badgeW, height: badgeH), false),
                (CGRect(x: box.maxX + gap, y: box.minY, width: badgeW, height: badgeH), false),
                (CGRect(x: box.maxX - badgeW, y: box.minY - badgeH - gap, width: badgeW, height: badgeH), false),
                (CGRect(x: box.minX, y: box.maxY + gap, width: badgeW, height: badgeH), false),
                (CGRect(x: box.maxX - badgeW, y: box.maxY + gap, width: badgeW, height: badgeH), false),
                (CGRect(x: box.minX + 1, y: box.minY + 1, width: badgeW, height: badgeH), true),
            ]

            var chosenRect = candidates.last!.rect
            var chosenOverlap: CGFloat = .greatestFiniteMagnitude

            for candidate in candidates {
                guard canvasBounds.contains(candidate.rect) else { continue }
                let textHitArea = allTextRects.reduce(CGFloat(0)) { acc, r in
                    let inter = r.intersection(candidate.rect)
                    return acc + (inter.isNull ? 0 : inter.width * inter.height)
                }
                let badgeHitArea = placedBadges.reduce(CGFloat(0)) { acc, r in
                    let inter = r.intersection(candidate.rect)
                    return acc + (inter.isNull ? 0 : inter.width * inter.height)
                }
                if textHitArea == 0 && badgeHitArea == 0 {
                    chosenRect = candidate.rect
                    chosenOverlap = 0
                    break
                }
                // 优先避免遮挡文字，其次避免徽章互压
                let score = textHitArea * 10 + badgeHitArea
                if score < chosenOverlap {
                    chosenOverlap = score
                    chosenRect = candidate.rect
                }
            }

            let actualTextHit = allTextRects.contains { !$0.intersection(chosenRect).isNull && !$0.intersection(chosenRect).isEmpty }
            if actualTextHit {
                hasTextOverlap = true
            }
            placedBadges.append(chosenRect)

            // 绘制圆角胶囊徽章（高对比度白描边 + 彩色填充 + 白色粗体数字）
            let pill = CGPath(roundedRect: chosenRect, cornerWidth: badgeH * 0.35, cornerHeight: badgeH * 0.35, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(item.color.withAlphaComponent(actualTextHit ? 0.88 : 0.96).cgColor)
            ctx.addPath(pill)
            ctx.fillPath()
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
            ctx.setLineWidth(1.2)
            ctx.addPath(pill)
            ctx.strokePath()
            let textOrigin = CGPoint(
                x: chosenRect.minX + (chosenRect.width - textSize.width) / 2,
                y: chosenRect.minY + (chosenRect.height - textSize.height) / 2
            )
            label.draw(at: textOrigin, withAttributes: attrs)
            ctx.restoreGState()
        }

        guard let output = ctx.makeImage() else {
            throw NSError(domain: "VisionSetOfMark", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Set-of-Mark 图像合成失败"
            ])
        }
        return (output, hasTextOverlap)
    }

    // MARK: - 缩放与编码

    private static func downscaleIfNeeded(_ image: CGImage, maxSide: CGFloat) -> (CGImage, CGFloat) {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let longest = max(w, h)
        guard longest > maxSide, longest > 0 else { return (image, 1.0) }
        let scale = maxSide / longest
        let newW = max(1, Int(round(w * scale)))
        let newH = max(1, Int(round(h * scale)))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: newW,
                height: newH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return (image, 1.0)
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        guard let resized = ctx.makeImage() else { return (image, 1.0) }
        return (resized, CGFloat(newW) / w)
    }

    /// 编码为 OpenAI Vision data URL（小图无损 PNG，大图高质量 JPEG 兼顾文字清晰度与上传速度）
    static func encodeDataURL(_ image: CGImage) throws -> (url: String, bytes: Int) {
        let rep = NSBitmapImageRep(cgImage: image)
        let pixels = image.width * image.height
        let data: Data?
        let mime: String
        if pixels <= 360_000 {
            data = rep.representation(using: .png, properties: [:])
            mime = "image/png"
        } else {
            data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.90])
            mime = "image/jpeg"
        }
        guard let data, !data.isEmpty else {
            throw NSError(domain: "VisionSetOfMark", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "截图编码失败"
            ])
        }
        return ("data:\(mime);base64,\(data.base64EncodedString())", data.count)
    }

    /// 生成极小的 16x16 PNG data URL，用于验证 API 模型是否支持视觉输入
    static func tinyProbeImageDataURL() -> String? {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        guard let img = ctx.makeImage() else { return nil }
        return try? encodeDataURL(img).url
    }
}
