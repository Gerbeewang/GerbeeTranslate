import AppKit
import SwiftUI
import Combine

/// 翻译流程控制器：统一调度两种模式。
///
/// 模式 A（文本）：获取选中文字 → 直接翻译，**不调用 OCR**
/// 模式 B（截图）：框选 → OCR → 翻译 → 原文位置覆盖
@MainActor
final class TranslationFlowController: ObservableObject {
    static let shared = TranslationFlowController()

    @Published private(set) var isBusy = false
    @Published private(set) var statusText = ""
    /// 最近一次任务的结果摘要（供菜单栏显示）
    @Published private(set) var lastSummary = ""

    private var currentTask: Task<Void, Never>?

    private init() {}

    func cancelCurrent() {
        guard currentTask != nil else { return }
        cancelWork()
        SelectionOverlayController.shared.cancel()
        OverlayWindowController.shared.close()
        TextTranslationWindowController.shared.close()
    }

    private func cancelWork() {
        currentTask?.cancel()
        currentTask = nil
        isBusy = false
        statusText = ""
    }

    private func run(_ operation: @escaping @MainActor (Int) async -> Void) async {
        LiveTranslationController.shared.stop()
        cancelCurrent()
        let sequence = TranslationDispatcher.shared.nextSequence()
        isBusy = true
        let task = Task {
            guard !Task.isCancelled else { return }
            await operation(sequence)
        }
        currentTask = task
        await task.value
        guard currentTask == task else { return }
        currentTask = nil
        isBusy = false
        statusText = ""
    }

    // MARK: - 模式 A：选中文字直接翻译

    /// 翻译当前选中文字（不调用 OCR）
    func translateSelectedText() async {
        await run(performTextTranslation)
    }

    private func performTextTranslation(sequence: Int) async {
        TextTranslationWindowController.shared.close()

        // 1) 先记录前台应用（必须在自己的窗口出现之前）
        let frontmost = AppContextDetector.shared.captureFrontmostApp()

        // 2) 检查权限
        TextSelectionInput.shared.refreshPermission()
        if !TextSelectionInput.shared.hasAccessibilityPermission {
            TextTranslationWindowController.shared.showError(
                "未获得辅助功能权限",
                near: nil,
                hint: "请在「系统设置 → 隐私与安全性 → 辅助功能」中启用 GerbeeTranslate，然后重试。"
            )
            TextSelectionInput.shared.requestPermission()
            return
        }

        statusText = "正在获取选中文字…"

        // 3) 获取选中文字
        let selection: SelectedTextResult
        do {
            selection = try await TextSelectionInput.shared.fetchSelection(frontmost: frontmost)
            guard !Task.isCancelled else { return }
        } catch {
            guard !Task.isCancelled else { return }
            TextTranslationWindowController.shared.showError(
                error.localizedDescription,
                near: nil,
                hint: TextSelectionInput.shared.showFallbackHint
                    ? "如果要翻译图片或视频中的文字，请使用「截图区域翻译」。" : nil
            )
            lastSummary = "文本模式失败：\(error.localizedDescription)"
            return
        }

        // 4) 解析上下文
        let context = resolveContext(frontmost: frontmost, selectionRect: selection.selectionRect)

        statusText = "正在翻译…"
        let window = TextTranslationWindowController.shared
        await window.translate(selection, context: context, model: .current(), sequence: sequence)
        guard !Task.isCancelled, window.isVisible else { return }
        switch window.state {
        case .result(let result, _, _):
            lastSummary = "文本翻译完成（\(result.original.count) 字）"
        case .error(let message, _):
            lastSummary = "文本翻译失败：\(message)"
        case .loading:
            break
        }
    }

    // MARK: - 模式 B：截图 OCR 翻译

    /// 截图框选并 OCR 翻译
    func translateScreenshot() async {
        await run(performScreenshotTranslation)
    }

    private func performScreenshotTranslation(sequence: Int) async {
        let trace = String(UUID().uuidString.prefix(8))
        let started = ContinuousClock.now
        var stage = "开始截图"
        func logStage(_ message: String) {
            AppPaths.log("[截图 \(trace)] \(message) elapsed=\(started.duration(to: .now))")
        }
        logStage("开始截图")
        defer { logStage("任务退出 lastStage=\(stage)") }

        // 1) 先记录前台应用（必须在自己的截图界面出现之前）
        let frontmost = AppContextDetector.shared.captureFrontmostApp()

        // 2) 检查屏幕录制权限
        let permission = ScreenCapture.hasPermission()
        logStage("屏幕录制权限=\(permission) bundle=\(Bundle.main.bundleURL.path)")
        if !permission {
            stage = "屏幕录制权限不足"
            logStage(stage)
            ScreenCapture.requestPermission()
            presentPermissionAlert()
            return
        }

        // 新截图前移除旧译文，避免把自己的覆盖层再次识别。
        OverlayWindowController.shared.close()
        TextTranslationWindowController.shared.close()

        // 3) 框选
        stage = "等待框选确认"
        logStage(stage)
        let selection = await withCheckedContinuation { (continuation: CheckedContinuation<SelectionResult?, Never>) in
            SelectionOverlayController.shared.begin(frontmost: frontmost) { result in
                continuation.resume(returning: result)
            }
        }
        guard !Task.isCancelled else { return }
        guard let sel = selection else {
            stage = "框选取消"
            logStage(stage)
            return
        }

        // 4) 截图
        stage = "捕获选区"
        logStage("捕获选区 rect=\(sel.rect) scale=\(sel.scale)")
        statusText = "正在截图…"
        let image: CGImage
        do {
            image = try await ScreenCapture.capture(rect: sel.rect)
            guard !Task.isCancelled else { return }
            if UserDefaults.standard.bool(forKey: "diagnostics.captureImages"),
               let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                let url = AppPaths.logs.appendingPathComponent("capture-\(trace).png")
                do { try png.write(to: url); logStage("OCR 输入图片：\(url.path)") }
                catch { logStage("保存诊断截图失败：\(error)") }
            }
            stage = "截图完成"
            logStage("截图完成 pixels=\(image.width)x\(image.height)")
        } catch {
            guard !Task.isCancelled else { return }
            logStage("截图失败：\(error)")
            presentError(error.localizedDescription)
            return
        }

        let selectionModel = ModelSelection.current()
        let visionConfig = TranslationCoordinator.shared.visionAPIConfig(for: selectionModel)
        let useVisionAPI = visionConfig != nil

        // 5) 区域定位 / OCR
        stage = useVisionAPI ? "区域定位开始" : "OCR 开始"
        logStage("\(stage) useVisionAPI=\(useVisionAPI)")
        statusText = useVisionAPI ? "正在定位文字区域…" : "正在识别文字…"
        OverlayWindowController.shared.showLoading(image: image, screenRect: sel.rect,
                                                   scale: sel.scale,
                                                   message: useVisionAPI ? "正在定位文字区域…" : "正在识别文字…",
                                                   ownerPID: frontmost.pid,
                                                   onDismiss: cancelWork)
        var presentationGeneration = OverlayWindowController.shared.presentationGeneration
        let lines: [OCRLine]
        do {
            let r = useVisionAPI
                ? try await OCRService.shared.detectRegionsForVision(image)
                : try await OCRService.shared.recognize(image)
            guard !Task.isCancelled else { return }
            let limit = ToolbarPreferences.shared.engine == .api
                ? min(900, TranslationCoordinator.shared.maxContextChars) : 900
            lines = OCRLineGrouper.paragraphs(r.lines, characterLimit: limit, geometryOnly: useVisionAPI)
            logStage("排版 rows=\(r.lines.count) blocks=\(lines.count)")
            stage = useVisionAPI ? "区域定位完成" : "OCR 完成"
            logStage("\(stage)：\(lines.count) lines, backend=\(r.backend), det=\(r.detMs)ms rec=\(r.recMs)ms")
        } catch {
            guard !Task.isCancelled else { return }
            logStage("失败 stage=\(stage) error=\(error)")
            guard OverlayWindowController.shared.isVisible,
                  OverlayWindowController.shared.presentationGeneration == presentationGeneration else {
                logStage("源界面已变化，忽略过期任务错误")
                return
            }
            OverlayWindowController.shared.close()
            presentError(error.localizedDescription)
            lastSummary = "\(useVisionAPI ? "区域定位" : "OCR")失败：\(error.localizedDescription)"
            return
        }

        guard OverlayWindowController.shared.isVisible,
              OverlayWindowController.shared.presentationGeneration == presentationGeneration else {
            logStage("源界面已变化，丢弃过期检测结果")
            return
        }
        guard !lines.isEmpty else {
            logStage("未检测到文字区域")
            OverlayWindowController.shared.close()
            presentError("未识别到文字。请尝试框选包含清晰文字的区域。")
            lastSummary = "未识别到文字"
            return
        }

        // 6) 上下文
        let context = resolveContext(frontmost: frontmost, selectionRect: sel.rect, lines: lines)

        // 7) 目标语言与引擎
        let prefs = ToolbarPreferences.shared
        let visionTarget: Language? = prefs.userPickedLanguage ? prefs.targetLanguage : nil
        let target = TranslationDispatcher.resolveTarget(
            userPicked: prefs.userPickedLanguage, current: prefs.targetLanguage,
            sourceText: lines.map(\.text).joined(separator: " ")
        )

        stage = useVisionAPI ? "视觉识图翻译开始" : "翻译开始"
        logStage("\(stage) lines=\(lines.count) target=\(useVisionAPI ? (visionTarget?.rawValue ?? "auto") : target.rawValue) engine=\(selectionModel.engine) vision=\(useVisionAPI)")
        statusText = useVisionAPI ? "正在识图并翻译…" : "正在翻译…"
        OverlayWindowController.shared.showLoading(image: image, screenRect: sel.rect,
                                                   scale: sel.scale,
                                                   message: useVisionAPI
                                                       ? "正在识图翻译 \(lines.count) 处…"
                                                       : "正在翻译 \(lines.count) 段文字…",
                                                   ownerPID: frontmost.pid,
                                                   onDismiss: cancelWork)
        presentationGeneration = OverlayWindowController.shared.presentationGeneration

        do {
            let result: TranslationDispatcher.ScreenshotResult
            if useVisionAPI {
                result = try await TranslationDispatcher.shared.translateScreenshotWithVision(
                    image: image, lines: lines, target: visionTarget,
                    apiConfigID: selectionModel.apiConfigID,
                    context: context, sequence: sequence, trace: trace
                )
            } else {
                result = try await TranslationDispatcher.shared.translateScreenshot(
                    lines: lines, target: target, engine: selectionModel.engine,
                    apiConfigID: selectionModel.apiConfigID,
                    context: context, sequence: sequence, localModelID: selectionModel.localModelID
                )
            }
            let effectiveTarget: Language
            if useVisionAPI, visionTarget == nil {
                let recognizedSource = result.lines.map(\.text).joined(separator: " ")
                effectiveTarget = recognizedSource.isEmpty
                    ? .simplifiedChinese
                    : Language.defaultTarget(forSourceText: recognizedSource)
            } else {
                effectiveTarget = target
            }
            stage = "翻译完成"
            logStage("翻译完成 translations=\(result.translations.count) ids=\(result.translations.keys.sorted()) warnings=\(result.warnings)")
            guard !Task.isCancelled, TranslationDispatcher.shared.isCurrent(sequence) else {
                AppPaths.log("screenshot result discarded (stale sequence \(sequence))")
                return
            }

            guard OverlayWindowController.shared.isVisible,
                  OverlayWindowController.shared.presentationGeneration == presentationGeneration else {
                logStage("源界面已变化，丢弃过期译文")
                return
            }
            guard !result.lines.isEmpty, !result.translations.isEmpty else {
                logStage("视觉模型判定选区内无有效文字")
                OverlayWindowController.shared.close()
                presentError("未在框选区域中识别到可翻译文字。")
                lastSummary = "未识别到文字"
                return
            }
            // 8) 原文位置覆盖译文
            stage = "渲染开始"
            logStage(stage)
            statusText = "正在渲染译文…"
            try renderOverlay(image: image, lines: result.lines, translations: result.translations,
                          screenRect: sel.rect, scale: sel.scale, target: effectiveTarget,
                          warnings: result.warnings, trace: trace, ownerPID: frontmost.pid,
                          context: context, selection: selectionModel)
            stage = "渲染调用返回"
            logStage(stage)
            lastSummary = useVisionAPI
                ? "视觉识图翻译完成（\(result.lines.count) 处）"
                : "截图翻译完成（\(result.lines.count) 段）"
        } catch {
            guard !Task.isCancelled else { return }
            logStage("失败 stage=\(stage) error=\(error)")
            guard OverlayWindowController.shared.isVisible,
                  OverlayWindowController.shared.presentationGeneration == presentationGeneration else {
                logStage("源界面已变化，忽略过期任务错误")
                return
            }
            OverlayWindowController.shared.close()
            presentError(error.localizedDescription)
            lastSummary = "翻译失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 渲染

    private func renderOverlay(image: CGImage, lines: [OCRLine], translations: [Int: String],
                              screenRect: CGRect, scale: CGFloat, target: Language,
                              warnings: [String], trace: String, ownerPID: pid_t,
                              context: AppContext?, selection: ModelSelection) throws {
        let renderStarted = ContinuousClock.now
        var style = AppearanceStore.shared.style
        style.isRTL = target.isRTL

        // 1) 修补背景（抹掉原文字）
        let regions = lines.flatMap { $0.sourceRegions ?? [$0.boundingBox] }
        guard let base = OverlayRenderer.inpaint(image: image, regions: regions) else {
            throw NSError(domain: "OverlayRenderer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "原文背景修补失败，请重新框选并留出少量背景边缘。"])
        }
        AppPaths.log("[截图 \(trace)] 背景修补返回 elapsed=\(renderStarted.duration(to: .now))")

        // 2) 绘制译文
        guard let comp = OverlayRenderer.composite(base: base, lines: lines,
                                                   translations: translations, style: style) else {
            throw NSError(domain: "OverlayRenderer", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "译文渲染失败"])

        }

        if UserDefaults.standard.bool(forKey: "diagnostics.captureImages"),
           let png = NSBitmapImageRep(cgImage: comp.image).representation(using: .png, properties: [:]) {
            do { try png.write(to: AppPaths.logs.appendingPathComponent("overlay-\(trace).png")) }
            catch { AppPaths.log("保存译文诊断图失败：\(error)") }
        }
        let followUpSession = TranslationFollowUpSession(lines: lines, translations: translations,
                                                           target: target, context: context, selection: selection)
        followUpSession.onTranslationChanged = { [weak followUpSession] _, _ in
            guard let session = followUpSession,
                  let revised = OverlayRenderer.composite(base: base, lines: lines,
                                                        translations: session.translations, style: style) else { return }
            OverlayWindowController.shared.replaceImage(revised, scale: scale)
        }
        OverlayWindowController.shared.show(
            composite: comp, lines: lines, translations: translations,
            screenRect: screenRect, scale: scale,
            style: style, warnings: warnings, ownerPID: ownerPID,
            followUpSession: followUpSession
        )
        AppPaths.log("[截图 \(trace)] 渲染完成 windowRect=\(screenRect) elapsed=\(renderStarted.duration(to: .now))")
    }

    // MARK: - 上下文解析

    private func resolveContext(frontmost: AppContextDetector.Snapshot,
                                selectionRect: CGRect?,
                                lines: [OCRLine] = []) -> AppContext? {
        let detector = AppContextDetector.shared
        guard detector.detectApp else { return nil }

        let override = ToolbarPreferences.shared.resolvedOverride()
        switch override.mode {
        case .generic:
            return detector.manualContext(profileID: nil)
        case .manual:
            return detector.manualContext(profileID: override.profileID)
        case .auto:
            if let rect = selectionRect, rect.width > 1, rect.height > 1 {
                return detector.resolveContext(selection: rect, frontmost: frontmost)
            }
            return detector.context(for: frontmost)
        }
    }

    // MARK: - 提示

    private func presentError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "翻译失败"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func presentPermissionAlert() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "需要屏幕录制权限"
        alert.informativeText = "GerbeeTranslate 需要屏幕录制权限来截取你框选的区域。\n\n请在「系统设置 → 隐私与安全性 → 屏幕录制」中启用 GerbeeTranslate，然后重新启动应用。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            ScreenCapture.openPermissionSettings()
        }
    }
}
