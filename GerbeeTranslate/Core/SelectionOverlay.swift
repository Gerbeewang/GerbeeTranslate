import AppKit
import SwiftUI

/// 框选结果
struct SelectionResult: @unchecked Sendable {
    /// 全局屏幕坐标（左上原点）
    var rect: CGRect
    var screen: NSScreen
    var scale: CGFloat
}

/// 截图框选窗口控制器。
/// 覆盖所有屏幕，鼠标拖拽框选区域；框选完成后在选区旁边显示语言与引擎工具栏。
@MainActor
final class SelectionOverlayController: NSObject {
    static let shared = SelectionOverlayController()

    private var windows: [SelectionWindow] = []
    private var completion: ((SelectionResult?) -> Void)?
    private var frontmostSnapshot: AppContextDetector.Snapshot?
    private var isActive = false

    /// 开始框选。`frontmost` 必须在显示本界面之前采集。
    func begin(frontmost: AppContextDetector.Snapshot,
               completion: @escaping (SelectionResult?) -> Void) {
        guard !isActive else { completion(nil); return }
        isActive = true
        self.frontmostSnapshot = frontmost
        self.completion = completion

        let pointer = NSEvent.mouseLocation
        AppPaths.log("selection begin sourcePID=\(frontmost.pid) frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0) activationPolicy=\(NSApp.activationPolicy().rawValue) pointer=\(pointer)")
        for screen in NSScreen.screens {
            let w = SelectionWindow(screen: screen)
            w.onComplete = { [weak self] result in
                self?.finish(result)
            }
            w.orderFrontRegardless()
            AppPaths.log("selection window screen=\(screen.frame) window=\(w.frame) view=\(String(describing: w.contentView?.frame)) bounds=\(String(describing: w.contentView?.bounds)) isOnActiveSpace=\(w.isOnActiveSpace) level=\(w.level.rawValue) collectionBehavior=\(w.collectionBehavior.rawValue) frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)")
            windows.append(w)
        }
        // 非激活面板只接管框选所需的键盘输入，不激活本应用或切回设置窗口所在 Space。
        // 多屏时只让鼠标所在屏幕成为 key，避免后创建的副屏抢走 Esc / 工具栏输入。
        guard let activeWindow = windows.first(where: { $0.frame.contains(pointer) }) ?? windows.first else {
            cancel()
            return
        }
        activeWindow.makeKeyAndOrderFront(nil)
        activeWindow.makeFirstResponder(activeWindow.contentView)
        AppPaths.log("selection ready sourcePID=\(frontmost.pid) frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0) keyWindow=\(activeWindow.windowNumber) isOnActiveSpace=\(activeWindow.isOnActiveSpace) level=\(activeWindow.level.rawValue) collectionBehavior=\(activeWindow.collectionBehavior.rawValue)")
    }

    private func finish(_ result: SelectionResult?) {
        guard isActive else { return }
        isActive = false
        for window in windows {
            window.onComplete = nil
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        frontmostSnapshot = nil
        let cb = completion
        completion = nil
        cb?(result)
    }

    func cancel() { finish(nil) }

    var currentFrontmost: AppContextDetector.Snapshot? { frontmostSnapshot }
}

/// 单个屏幕的框选窗口
final class SelectionWindow: NSPanel {
    var onComplete: ((SelectionResult?) -> Void)?
    /// 所属屏幕（NSWindow 已有 screen 属性，这里改名避免冲突）
    private let targetScreen: NSScreen
    private var overlayView: SelectionOverlayView?

    init(screen: NSScreen) {
        self.targetScreen = screen
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary]
        hidesOnDeactivate = false
        hasShadow = false
        isReleasedWhenClosed = false

        let view = SelectionOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.targetScreen = screen
        view.onComplete = { [weak self] rect in
            guard let self else { return }
            if let rect {
                // 视图坐标（左下原点）→ 全局坐标（左上原点）
                let global = Self.toGlobalTopLeft(rect, screen: self.targetScreen)
                AppPaths.log("selection confirmed local=\(rect) screen=\(self.targetScreen.frame) global=\(global) sourcePID=\(SelectionOverlayController.shared.currentFrontmost?.pid ?? 0) frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0) isOnActiveSpace=\(self.isOnActiveSpace) level=\(self.level.rawValue) collectionBehavior=\(self.collectionBehavior.rawValue)")
                self.onComplete?(SelectionResult(rect: global, screen: self.targetScreen,
                                                 scale: self.targetScreen.backingScaleFactor))
            } else {
                self.onComplete?(nil)
            }
        }
        contentView = view
        overlayView = view
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .leftMouseUp {
            let hit = contentView?.hitTest(event.locationInWindow)
            AppPaths.log("selection event=\(event.type.rawValue) location=\(event.locationInWindow) frame=\(frame) hit=\(String(describing: hit))")
        }
        super.sendEvent(event)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            onComplete?(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    /// AppKit 坐标（左下原点）→ 全局坐标（左上原点）
    static func toGlobalTopLeft(_ rect: CGRect, screen: NSScreen) -> CGRect {
        let global = rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        return CGRect(x: global.minX, y: primaryTop - global.maxY,
                      width: global.width, height: global.height)
    }
}

/// 框选绘制视图
final class SelectionOverlayView: NSView {
    var targetScreen: NSScreen?
    var onComplete: ((CGRect?) -> Void)?

    private var startPoint: CGPoint?
    private var currentPoint: CGPoint?
    private var isDragging = false
    /// 工具栏作为本视图的子视图（不再用独立 NSPanel），
    /// 避免跨窗口事件路由导致控件无法响应点击。
    private var toolbarView: NSHostingView<LanguageToolbarView>?
    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds,
                               options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        trackingArea = t
    }

    override func draw(_ dirtyRect: NSRect) {
        // 半透明遮罩
        NSColor.black.withAlphaComponent(0.32).setFill()
        bounds.fill()

        guard let s = startPoint, let c = currentPoint else {
            drawHint()
            return
        }
        let rect = selectionRect(from: s, to: c)
        // 挖出选区
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: rect).addClip()
        NSColor.clear.setFill()
        // 用混合模式清除遮罩
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.setBlendMode(.clear)
        ctx.fill(rect)
        NSGraphicsContext.restoreGraphicsState()

        // 选区边框
        NSColor.white.setStroke()
        let path = NSBezierPath(rect: rect)
        path.lineWidth = 1.5
        path.stroke()
        NSColor.systemBlue.setStroke()
        let path2 = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
        path2.lineWidth = 1
        path2.stroke()

        // 尺寸标注
        let label = "\(Int(rect.width)) × \(Int(rect.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
            .backgroundColor: NSColor.black.withAlphaComponent(0.6),
        ]
        let size = label.size(withAttributes: attrs)
        var labelRect = CGRect(x: rect.minX, y: rect.minY - size.height - 6,
                               width: size.width + 10, height: size.height + 4)
        if labelRect.minY < bounds.minY { labelRect.origin.y = rect.maxY + 6 }
        label.draw(in: labelRect.insetBy(dx: 5, dy: 2), withAttributes: attrs)
    }

    private func drawHint() {
        let hint = "拖动鼠标框选要翻译的区域 · Esc 取消"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = hint.size(withAttributes: attrs)
        let bg = NSBezierPath(roundedRect: CGRect(x: bounds.midX - size.width / 2 - 16,
                                                  y: bounds.midY - size.height / 2 - 10,
                                                  width: size.width + 32, height: size.height + 20),
                              xRadius: 10, yRadius: 10)
        NSColor.black.withAlphaComponent(0.55).setFill()
        bg.fill()
        hint.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
                  withAttributes: attrs)
    }

    private func selectionRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    // MARK: - 鼠标事件

    override func mouseDown(with event: NSEvent) {
        // 工具栏区域内的点击交给工具栏自身处理
        if let tb = toolbarView, tb.frame.contains(convert(event.locationInWindow, from: nil)) {
            return
        }
        let p = convert(event.locationInWindow, from: nil)
        startPoint = p
        currentPoint = p
        isDragging = true
        removeToolbar()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        currentPoint = boundedPoint(for: event)
        needsDisplay = true
    }

    private func boundedPoint(for event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: min(max(p.x, bounds.minX), bounds.maxX),
                       y: min(max(p.y, bounds.minY), bounds.maxY))
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging, let s = startPoint else { return }
        isDragging = false
        let c = boundedPoint(for: event)
        currentPoint = c
        needsDisplay = true
        let rect = selectionRect(from: s, to: c)
        guard rect.width >= 8, rect.height >= 8 else {
            // 选区太小：重新开始
            startPoint = nil
            currentPoint = nil
            needsDisplay = true
            return
        }
        // 显示语言工具栏，等待用户确认
        showToolbar(for: rect)
    }

    static func toolbarFrame(for rect: CGRect, in bounds: CGRect) -> CGRect {
        let size = NSSize(width: min(440, bounds.width - 16), height: 100)
        var origin = CGPoint(x: rect.midX - size.width / 2,
                             y: rect.minY - size.height - 12)
        // 空间不足则放到选区上方
        if origin.y < bounds.minY + 8 {
            origin.y = rect.maxY + 12
        }
        origin.x = max(bounds.minX + 8, min(origin.x, bounds.maxX - size.width - 8))
        // 近全屏框选时上下都放不下，工具栏放在屏内，确认后再移除并截图。
        origin.y = max(bounds.minY + 8, min(origin.y, bounds.maxY - size.height - 8))
        return CGRect(origin: origin, size: size)
    }

    private func showToolbar(for rect: CGRect) {
        removeToolbar()
        let hosting = ToolbarHostingView(rootView: LanguageToolbarView(
            onConfirm: { [weak self] in
                guard let self else { return }
                self.removeToolbar()
                self.onComplete?(rect)
            },
            onCancel: { [weak self] in
                self?.onComplete?(nil)
            }
        ))
        let visible = targetScreen.map {
            $0.visibleFrame.offsetBy(dx: -$0.frame.minX, dy: -$0.frame.minY)
        } ?? bounds
        hosting.frame = Self.toolbarFrame(for: rect, in: visible)
        addSubview(hosting)
        toolbarView = hosting
        window?.makeFirstResponder(hosting)
    }

    private func removeToolbar() {
        toolbarView?.removeFromSuperview()
        toolbarView = nil
    }

    override func rightMouseDown(with event: NSEvent) {
        onComplete?(nil)
    }
}

/// 承载工具栏的 hosting view：首次点击即生效（面板刚出现时无需先点一下激活）
final class ToolbarHostingView: NSHostingView<LanguageToolbarView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 工具栏 SwiftUI 内容
struct LanguageToolbarView: View {
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @StateObject private var prefs = ToolbarPreferences.shared

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                // 目标语言
                Menu {
                    Button { prefs.userPickedLanguage = false } label: {
                        Text("自动选择")
                        if !prefs.userPickedLanguage { Image(systemName: "checkmark") }
                    }
                    Divider()
                    ForEach(Language.allCases) { lang in
                        Button {
                            prefs.setTarget(lang, byUser: true)
                        } label: {
                            HStack {
                                Text(lang.displayName)
                                if prefs.userPickedLanguage && prefs.targetLanguage == lang {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "character.bubble")
                        Text(prefs.userPickedLanguage ? prefs.targetLanguage.displayName : "自动选择")
                            .fontWeight(.medium)
                    }
                    .font(.system(size: 13))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.08))
                    .cornerRadius(7)
                }
                .menuStyle(.borderlessButton)
                .accessibilityLabel("目标语言")
                .fixedSize()

                // 翻译引擎
                Picker("", selection: $prefs.engine) {
                    ForEach(TranslationTask.EngineChoice.allCases, id: \.self) { e in
                        Text(e.displayName).tag(e)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer(minLength: 4)

                // 上下文模式
                Menu {
                    Button("自动识别") { prefs.contextOverride = "" }
                    Divider()
                    Button("通用翻译") { prefs.contextOverride = "__generic__" }
                    Divider()
                    ForEach(AppProfileStore.shared.profiles.filter(\.enabled)) { p in
                        Button(p.appName) { prefs.contextOverride = p.id }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "app.badge")
                        Text(prefs.contextOverrideLabel)
                            .lineLimit(1)
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.08))
                    .cornerRadius(7)
                }
                .menuStyle(.borderlessButton)
                .frame(maxWidth: 130)
                .help(prefs.contextOverrideLabel)
            }

            HStack(spacing: 10) {
                Text("源语言：自动识别")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("翻译") { onConfirm() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }
}

/// 工具栏选项（记住上次选择）
@MainActor
final class ToolbarPreferences: ObservableObject {
    static let shared = ToolbarPreferences()

    @Published var targetLanguage: Language {
        didSet { UserDefaults.standard.set(targetLanguage.rawValue, forKey: "toolbar.targetLanguage") }
    }
    @Published var engine: TranslationTask.EngineChoice {
        didSet { UserDefaults.standard.set(engine.rawValue, forKey: "toolbar.engine") }
    }
    /// "" = 自动识别；"__generic__" = 通用翻译；否则为 profile id
    @Published var contextOverride: String {
        didSet { UserDefaults.standard.set(contextOverride, forKey: "toolbar.contextOverride") }
    }
    /// 用户是否手动指定过目标语言（未指定时按规则自动决定）
    @Published var userPickedLanguage: Bool {
        didSet { UserDefaults.standard.set(userPickedLanguage, forKey: "toolbar.userPickedLanguage") }
    }

    private init() {
        let d = UserDefaults.standard
        targetLanguage = Language(rawValue: d.string(forKey: "toolbar.targetLanguage") ?? "") ?? .simplifiedChinese
        engine = TranslationTask.EngineChoice(rawValue: d.string(forKey: "toolbar.engine") ?? "") ?? .local
        contextOverride = d.string(forKey: "toolbar.contextOverride") ?? ""
        userPickedLanguage = d.object(forKey: "toolbar.userPickedLanguage") as? Bool ?? false
    }

    var contextOverrideLabel: String {
        if contextOverride.isEmpty { return "自动识别" }
        if contextOverride == "__generic__" { return "通用翻译" }
        return AppProfileStore.shared.profiles.first { $0.id == contextOverride }?.appName ?? "自动识别"
    }

    /// 解析上下文覆盖为 profile id（nil = 自动识别，"" = 通用）
    func resolvedOverride() -> (mode: Mode, profileID: String?) {
        if contextOverride.isEmpty { return (.auto, nil) }
        if contextOverride == "__generic__" { return (.generic, nil) }
        return (.manual, contextOverride)
    }

    enum Mode { case auto, generic, manual }

    func setTarget(_ lang: Language, byUser: Bool) {
        targetLanguage = lang
        if byUser { userPickedLanguage = true }
    }
}
