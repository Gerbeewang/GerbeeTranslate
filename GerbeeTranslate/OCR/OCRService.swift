import Foundation
import CoreGraphics
import Vision

/// OCR 服务：封装 ONNX Runtime Helper 与 Apple Vision 两条引擎路径。
@MainActor
final class OCRService: ObservableObject {
    static let shared = OCRService()

    enum Engine: String, Codable, CaseIterable {
        case onnx = "onnx"
        case vision = "vision"

        var displayName: String {
            switch self {
            case .onnx: return "ONNX Runtime（PP-OCRv6）"
            case .vision: return "Apple Vision（系统内置）"
            }
        }
    }

    @Published var engine: Engine {
        didSet { UserDefaults.standard.set(engine.rawValue, forKey: "ocr.engine") }
    }
    /// 实际使用的推理后端（由 Helper 报告，如 det=CoreMLExecutionProvider）
    @Published private(set) var backendDescription: String = ""
    @Published private(set) var isReady = false

    let helper: HelperProcess

    private init() {
        engine = Engine(rawValue: UserDefaults.standard.string(forKey: "ocr.engine") ?? "onnx") ?? .onnx
        let timeout = max(10, UserDefaults.standard.double(forKey: "idle.timeout").nonZero ?? 60)
        helper = HelperProcess(kind: .ocr, idleTimeout: timeout)
        helper.onStateChange = { [weak self] state in
            Task { @MainActor in
                self?.isReady = (state == .ready || state == .busy)
                if case .stopped = state { self?.backendDescription = "" }
            }
        }
    }

    // MARK: - 识别

    struct Result {
        var lines: [OCRLine]
        var detMs: Int
        var recMs: Int
        var backend: String
    }

    /// 识别图像中的文字。失败时若引擎为 ONNX，自动回退到 Apple Vision。
    func recognize(_ image: CGImage) async throws -> Result {
        switch engine {
        case .onnx:
            do {
                let r = try await recognizeWithONNX(image)
                backendDescription = r.backend
                return r
            } catch {
                AppPaths.log("ONNX OCR failed (\(error)), falling back to Apple Vision")
                let r = try await recognizeWithVision(image)
                backendDescription = "Apple Vision（ONNX 失败后回退）"
                return r
            }
        case .vision:
            let r = try await recognizeWithVision(image)
            backendDescription = "Apple Vision"
            return r
        }
    }

    // MARK: - ONNX Runtime Helper

    private func recognizeWithONNX(_ image: CGImage) async throws -> Result {
        guard let model = OCRModelRegistry.shared.selectedModel else {
            throw NSError(domain: "OCRService", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "尚未安装可用的 OCR 模型。请在「设置 → OCR 模型管理」中下载或导入模型。"
            ])
        }
        // 扩展包需要搭配检测模型
        let detectorModel: InstalledOCRModel
        if model.kind == .recognizer {
            guard let det = OCRModelRegistry.shared.resolvedDetector(for: model) else {
                throw NSError(domain: "OCRService", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "识别扩展包「\(model.name)」需要一个检测模型。请先安装 PP-OCRv6 Medium 等完整模型。"
                ])
            }
            detectorModel = det
        } else {
            detectorModel = model
        }
        guard let detPath = detectorModel.detectorPath else {
            throw NSError(domain: "OCRService", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "检测模型文件缺失：\(detectorModel.name)"
            ])
        }

        // 1) 确保 Helper 运行并已加载模型
        let loadReq: [String: Any] = [
            "cmd": "load",
            "det": detPath,
            "rec": model.recognizerPath,
            "dict": model.dictionaryPath,
            "det_limit_side_len": model.detLimitSideLen,
            "det_limit_type": model.detLimitType,
            "rec_height": model.recHeight,
            "rec_max_width": model.recMaxWidth,
            "det_thresh": model.detThresh,
            "det_box_thresh": model.detBoxThresh,
            "det_unclip_ratio": model.detUnclipRatio,
            "rec_normalize": true,
            "use_coreml": true,
            "cache_dir": AppPaths.coreMLCache.path,
        ]
        let loadResp = try await helper.ensureRunning(loadRequest: loadReq)
        if let b = loadResp.backend, !b.isEmpty { backendDescription = b }

        // 2) 写出 RGBA 原始数据供 Helper 读取（避免 base64 开销）
        let (data, width, height, stride) = try rgbaData(from: image)
        let tempURL = AppPaths.ocrTemp.appendingPathComponent("\(UUID().uuidString).rgba")
        try data.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let resp = try await helper.request([
            "cmd": "recognize",
            "image": tempURL.path,
            "width": width,
            "height": height,
            "stride": stride,
        ], timeout: 120)

        var lines: [OCRLine] = []
        if let raw = resp["lines"] as? [[String: Any]] {
            for (idx, item) in raw.enumerated() {
                guard let text = item["text"] as? String, !text.isEmpty else { continue }
                let conf = item["conf"] as? Double ?? 0
                var quad: [CGPoint] = []
                if let q = item["quad"] as? [[Double]] {
                    quad = q.compactMap { $0.count >= 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
                }
                guard quad.count == 4 else { continue }
                let order = item["order"] as? Int ?? (idx + 1)
                lines.append(OCRLine(id: order, text: text, confidence: conf, quad: quad))
            }
        }
        lines.sort { $0.id < $1.id }
        lines = mergeAdjacentFragments(lines)

        return Result(lines: lines,
                     detMs: resp["det_ms"] as? Int ?? 0,
                     recMs: resp["rec_ms"] as? Int ?? 0,
                     backend: resp["backend"] as? String ?? backendDescription)
    }

    /// CGImage → RGBA 原始字节
    private func rgbaData(from image: CGImage) throws -> (Data, Int, Int, Int) {
        let width = image.width, height = image.height
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &buffer, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                  space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw NSError(domain: "OCRService", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "无法创建位图上下文"
            ])
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (Data(buffer), width, height, bytesPerRow)
    }

    // MARK: - Apple Vision

    private func recognizeWithVision(_ image: CGImage) async throws -> Result {
        let start = Date()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        // 不限制语言，让 Vision 自动检测
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR",
                                        "fr-FR", "de-DE", "es-ES", "it-IT", "pt-BR", "ru-RU"]
        try handler.perform([request])
        let observations = request.results ?? []

        var lines: [OCRLine] = []
        let w = CGFloat(image.width), h = CGFloat(image.height)
        for obs in observations {
            guard let candidate = obs.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // Vision 坐标：左下原点，归一化；转换为左上原点的像素坐标
            let bb = obs.boundingBox
            let x0 = bb.minX * w, y0 = (1 - bb.maxY) * h
            let x1 = bb.maxX * w, y1 = (1 - bb.minY) * h
            let quad = [CGPoint(x: x0, y: y0), CGPoint(x: x1, y: y0),
                        CGPoint(x: x1, y: y1), CGPoint(x: x0, y: y1)]
            lines.append(OCRLine(id: 0, text: text, confidence: Double(candidate.confidence), quad: quad))
        }
        // 阅读顺序：先按行再按列
        lines = sortReadingOrder(lines)
        lines = mergeAdjacentFragments(lines)
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        return Result(lines: lines, detMs: ms, recMs: 0, backend: "Apple Vision")
    }

    /// 阅读顺序排序：同一行的 y 中心接近时按 x 排序
    private func sortReadingOrder(_ lines: [OCRLine]) -> [OCRLine] {
        guard !lines.isEmpty else { return lines }
        let sorted = lines.sorted { $0.boundingBox.midY < $1.boundingBox.midY }
        var rows: [[OCRLine]] = []
        for line in sorted {
            var placed = false
            for i in rows.indices {
                let avgY = rows[i].map(\.boundingBox.midY).reduce(0, +) / CGFloat(rows[i].count)
                let avgH = rows[i].map(\.boundingBox.height).reduce(0, +) / CGFloat(rows[i].count)
                if abs(line.boundingBox.midY - avgY) < max(line.boundingBox.height, avgH) * 0.6 {
                    rows[i].append(line)
                    placed = true
                    break
                }
            }
            if !placed { rows.append([line]) }
        }
        var result: [OCRLine] = []
        for row in rows {
            result.append(contentsOf: row.sorted { $0.boundingBox.minX < $1.boundingBox.minX })
        }
        return result
    }

    // MARK: - 运行时控制

    /// 检测模型可能把同一行的括号说明拆成第二框；在翻译前形成一个完整单元。
    private func mergeAdjacentFragments(_ lines: [OCRLine]) -> [OCRLine] {
        let grouped = OCRLineGrouper.mergeAdjacentFragments(lines)
        if grouped.count < lines.count {
            AppPaths.log("OCR grouping: \(lines.count) fragments → \(grouped.count) lines; source regions preserved")
        }
        return grouped
    }

    /// 重启内部 OCR Runtime（切换模型后立即生效，无需退出应用）
    func restart() async {
        helper.terminate()
        isReady = false
        backendDescription = ""
    }

    /// 立即释放 OCR 进程内存
    func releaseMemory() {
        helper.terminate()
    }

    /// 预热：提前加载模型
    func warmUp() async {
        guard engine == .onnx, OCRModelRegistry.shared.selectedModel != nil else { return }
        _ = try? await recognizeWithONNX(blankImage())
    }

    private func blankImage() -> CGImage {
        let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        return ctx.makeImage()!
    }
}

private extension Double {
    var nonZero: Double? { self == 0 ? nil : self }
}
