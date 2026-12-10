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

    private init() {}

    // MARK: - 模式 A：选中文字直接翻译

    /// 翻译当前选中文字（不调用 OCR）
    func translateSelectedText() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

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
        TextTranslationWindowController.shared.showLoading(near: nil, message: "正在获取选中文字…")

        // 3) 获取选中文字
        let selection: SelectedTextResult
        do {
            selection = try await TextSelectionInput.shared.fetchSelection(frontmost: frontmost)
        } catch {
            TextTranslationWindowController.shared.showError(
                error.localizedDescription,
                near: nil,
                hint: "如果要翻译图片或视频中的文字，请使用截图 OCR 模式（Option + A）。"
            )
            lastSummary = "文本模式失败：\(error.localizedDescription)"
            return
        }

        // 4) 解析上下文
        let context = resolveContext(frontmost: frontmost, selectionRect: selection.selectionRect)

        // 5) 目标语言与引擎
        let prefs = ToolbarPreferences.shared
        let target = TranslationDispatcher.resolveTarget(
            userPicked: prefs.userPickedLanguage, current: prefs.targetLanguage,
            sourceText: selection.text
        )
        let sequence = TranslationDispatcher.shared.nextSequence()
        let selectionModel = ModelSelection.current()

        statusText = "正在翻译…"
        TextTranslationWindowController.shared.showLoading(near: selection.selectionRect, message: "正在翻译…")

        do {
            let result = try await TranslationDispatcher.shared.translateText(
                selection, target: target, engine: selectionModel.engine,
                apiConfigID: selectionModel.apiConfigID,
                context: context, sequence: sequence, localModelID: selectionModel.localModelID
            )
            // 丢弃过期结果，防止任务错位
            guard TranslationDispatcher.shared.isCurrent(sequence) else {
                AppPaths.log("text result discarded (stale sequence \(sequence))")
                return
            }
            let autoClose = AppearanceStore.shared.style.autoCloseSeconds
            TextTranslationWindowController.shared.show(
                result: result, near: selection.selectionRect,
                target: target, autoCloseSeconds: autoClose, context: context, selection: selectionModel
            )
            lastSummary = "文本翻译完成（\(result.original.count) 字）"
        } catch {
            TextTranslationWindowController.shared.showError(
                error.localizedDescription, near: selection.selectionRect
            )
            lastSummary = "文本翻译失败：\(error.localizedDescription)"
        }
        statusText = ""
    }

    // MARK: - 模式 B：截图 OCR 翻译

    /// 截图框选并 OCR 翻译
    func translateScreenshot() async {
        let trace = String(UUID().uuidString.prefix(8))
        let started = ContinuousClock.now
        var stage = "开始截图"
        func logStage(_ message: String) {
            AppPaths.log("[截图 \(trace)] \(message) elapsed=\(started.duration(to: .now))")
        }
        logStage("开始截图 isBusy=\(isBusy)")
        guard !isBusy else {
            logStage("拒绝新任务：已有任务进行中 status=\(statusText)")
            return
        }
        isBusy = true
        defer {
            isBusy = false
            logStage("任务退出 lastStage=\(stage)")
        }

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

        // 3) 框选
        stage = "等待框选确认"
        logStage(stage)
        let selection = await withCheckedContinuation { (continuation: CheckedContinuation<SelectionResult?, Never>) in
            SelectionOverlayController.shared.begin(frontmost: frontmost) { result in
                continuation.resume(returning: result)
            }
        }
        guard let sel = selection else {
            stage = "框选取消"
            logStage(stage)
            statusText = ""
            return
        }

        // 4) 截图
        stage = "捕获选区"
        logStage("捕获选区 rect=\(sel.rect) scale=\(sel.scale)")
        statusText = "正在截图…"
        let image: CGImage
        do {
            image = try await ScreenCapture.capture(rect: sel.rect)
            if UserDefaults.standard.bool(forKey: "diagnostics.captureImages"),
               let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                let url = AppPaths.logs.appendingPathComponent("capture-\(trace).png")
                do { try png.write(to: url); logStage("OCR 输入图片：\(url.path)") }
                catch { logStage("保存诊断截图失败：\(error)") }
            }
            stage = "截图完成"
            logStage("截图完成 pixels=\(image.width)x\(image.height)")
        } catch {
            logStage("截图失败：\(error)")
            presentError(error.localizedDescription)
            return
        }

        // 5) OCR
        stage = "OCR 开始"
        logStage(stage)
        statusText = "正在识别文字…"
        OverlayWindowController.shared.showLoading(image: image, screenRect: sel.rect,
                                                   scale: sel.scale, message: "正在识别文字…", ownerPID: frontmost.pid)
        var presentationGeneration = OverlayWindowController.shared.presentationGeneration
        let lines: [OCRLine]
        do {
            let r = try await OCRService.shared.recognize(image)
            lines = r.lines
            stage = "OCR 完成"
            logStage("OCR 完成：\(lines.count) lines, backend=\(r.backend), det=\(r.detMs)ms rec=\(r.recMs)ms")
        } catch {
            logStage("失败 stage=\(stage) error=\(error)")
            guard OverlayWindowController.shared.isVisible,
                  OverlayWindowController.shared.presentationGeneration == presentationGeneration else {
                logStage("源界面已变化，忽略过期任务错误")
                statusText = ""
                return
            }
            OverlayWindowController.shared.close()
            presentError(error.localizedDescription)
            lastSummary = "OCR 失败：\(error.localizedDescription)"
            return
        }

        guard OverlayWindowController.shared.isVisible,
              OverlayWindowController.shared.presentationGeneration == presentationGeneration else {
            logStage("源界面已变化，丢弃过期 OCR 结果")
            statusText = ""
            return
        }
        guard !lines.isEmpty else {
            logStage("OCR 结果为空")
            OverlayWindowController.shared.close()
            presentError("未识别到文字。请尝试框选包含清晰文字的区域。")
            lastSummary = "未识别到文字"
            return
        }

        // 6) 上下文
        let context = resolveContext(frontmost: frontmost, selectionRect: sel.rect, lines: lines)

        // 7) 目标语言与引擎
        let prefs = ToolbarPreferences.shared
        let allText = lines.map(\.text).joined(separator: " ")
        let target = TranslationDispatcher.resolveTarget(
            userPicked: prefs.userPickedLanguage, current: prefs.targetLanguage,
            sourceText: allText
        )
        let sequence = TranslationDispatcher.shared.nextSequence()
        let selectionModel = ModelSelection.current()

        stage = "翻译开始"
        logStage("翻译开始 lines=\(lines.count) target=\(target) engine=\(selectionModel.engine)")
        statusText = "正在翻译…"
        OverlayWindowController.shared.showLoading(image: image, screenRect: sel.rect,
                                                   scale: sel.scale, message: "正在翻译 \(lines.count) 段文字…", ownerPID: frontmost.pid)
        presentationGeneration = OverlayWindowController.shared.presentationGeneration

        do {
            let result = try await TranslationDispatcher.shared.translateScreenshot(
                lines: lines, target: target, engine: selectionModel.engine,
                apiConfigID: selectionModel.apiConfigID,
                context: context, sequence: sequence, localModelID: selectionModel.localModelID
            )
            stage = "翻译完成"
            logStage("翻译完成 translations=\(result.translations.count) ids=\(result.translations.keys.sorted()) warnings=\(result.warnings)")
            guard TranslationDispatcher.shared.isCurrent(sequence) else {
                AppPaths.log("screenshot result discarded (stale sequence \(sequence))")
                return
            }

            guard OverlayWindowController.shared.isVisible,
                  OverlayWindowController.shared.presentationGeneration == presentationGeneration else {
                logStage("源界面已变化，丢弃过期译文")
                statusText = ""
                return
            }
            // 8) 原文位置覆盖译文
            stage = "渲染开始"
            logStage(stage)
            statusText = "正在渲染译文…"
            try renderOverlay(image: image, lines: result.lines, translations: result.translations,
                          screenRect: sel.rect, scale: sel.scale, target: target,
                          warnings: result.warnings, trace: trace, ownerPID: frontmost.pid,
                          context: context, selection: selectionModel)
            stage = "渲染调用返回"
            logStage(stage)
            lastSummary = "截图翻译完成（\(lines.count) 段）"
        } catch {
            logStage("失败 stage=\(stage) error=\(error)")
            guard OverlayWindowController.shared.isVisible,
                  OverlayWindowController.shared.presentationGeneration == presentationGeneration else {
                logStage("源界面已变化，忽略过期任务错误")
                statusText = ""
                return
            }
            OverlayWindowController.shared.close()
            presentError(error.localizedDescription)
            lastSummary = "翻译失败：\(error.localizedDescription)"
        }
        statusText = ""
    }

    // MARK: - 智能模式

    /// 智能模式：优先尝试选中文字，失败则进入截图框选
    func smartTranslate() async {
        guard !isBusy else { return }
        let frontmost = AppContextDetector.shared.captureFrontmostApp()
        TextSelectionInput.shared.refreshPermission()

        if TextSelectionInput.shared.hasAccessibilityPermission {
            // 先探测是否有选中文字（不显示任何窗口）
            if let sel = try? await TextSelectionInput.shared.fetchSelection(frontmost: frontmost),
               !sel.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                AppPaths.log("smart mode: text found → text mode")
                await translateSelectedText()
                return
            }
        }
        AppPaths.log("smart mode: no selectable text → screenshot mode")
        await translateScreenshot()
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
            OverlayWindowController.shared.replaceImage(revised.image, scale: scale)
        }
        OverlayWindowController.shared.show(
            image: comp.image, lines: lines, translations: translations,
            hitRegions: comp.hitRegions, screenRect: screenRect, scale: scale,
            style: style, statusText: nil, warnings: warnings, ownerPID: ownerPID,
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
