import AppKit
import SwiftUI

/// 译文可直接选择。保留透明区域和按 Option 显示的临时操作面板。
@MainActor
final class OverlayWindowController: NSObject {
    static let shared = OverlayWindowController()

    private var panel: OverlayPanel?
    private var actionsPanel: OverlayPanel?
    private var detailsPanel: OverlayPanel?
    private var autoCloseTimer: Timer?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var menuObservers: [NSObjectProtocol] = []
    private var menuTracking = false
    private var optionTask: Task<Void, Never>?
    private var generation = 0
    private var onDismissLoading: (() -> Void)?
    private var lines: [OCRLine] = []
    private var translations: [Int: String] = [:]
    private var warnings: [String] = []
    private var sourcePID: pid_t = 0
    private var anchor = CGRect.zero
    private var followUpSession: TranslationFollowUpSession?

    func show(composite: OverlayRenderer.Composite, lines: [OCRLine], translations: [Int: String],
              screenRect: CGRect, scale: CGFloat,
              style: OverlayStyle, warnings: [String], ownerPID: pid_t,
              followUpSession: TranslationFollowUpSession? = nil) {
        onDismissLoading = nil
        close(reason: "replace-with-result")
        self.lines = lines
        self.translations = translations
        self.warnings = warnings
        let session = followUpSession ?? TranslationFollowUpSession(
            lines: lines, translations: translations, target: ToolbarPreferences.shared.targetLanguage,
            context: nil, selection: .current())
        self.followUpSession = session
        let onChanged = session.onTranslationChanged
        session.onTranslationChanged = { [weak self] id, text in
            self?.translations[id] = text
            onChanged?(id, text)
        }
        let onInteraction = session.onInteraction
        session.onInteraction = { [weak self] in
            self?.autoCloseTimer?.invalidate()
            self?.autoCloseTimer = nil
            onInteraction?()
        }
        sourcePID = ownerPID
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        anchor = CGRect(x: screenRect.minX, y: primaryTop - screenRect.maxY,
                        width: screenRect.width, height: screenRect.height)
        let p = makePanel(frame: anchor, acceptsInput: true)
        p.allowsKey = true
        panel = p
        replaceImage(composite, scale: scale)
        p.orderFrontRegardless()
        installMonitors()
        AppPaths.log("overlay shown immersive=true selectable=true frame=\(p.frame) regions=\(composite.blocks.count) isOnActiveSpace=\(p.isOnActiveSpace) generation=\(generation)")
        if style.autoCloseSeconds > 0 {
            let currentGeneration = generation
            autoCloseTimer = Timer.scheduledTimer(withTimeInterval: style.autoCloseSeconds, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard self?.generation == currentGeneration, self?.autoCloseTimer != nil else { return }
                    self?.close()
                }
            }
        }
    }

    /// Recompose from the task's original capture without ending its follow-up conversation.
    func replaceImage(_ composite: OverlayRenderer.Composite, scale: CGFloat) {
        guard let panel else { return }
        let canvas = OverlayTextCanvas(composite: composite, scale: scale,
            onInteraction: { [weak self] in self?.followUpSession?.onInteraction?() },
            copyAll: { [weak self] in self?.copyAll() },
            showDetails: { [weak self] in self?.showDetails() },
            dismiss: { [weak self] in self?.close() })
        let screen = NSScreen.screens.max {
            $0.frame.intersection(anchor).area < $1.frame.intersection(anchor).area
        }
        let height = min(canvas.frame.height, max(anchor.height, anchor.maxY - (screen?.frame.minY ?? anchor.minY)))
        let frame = CGRect(x: anchor.minX, y: anchor.maxY - height, width: canvas.frame.width, height: height)
        let offset = (panel.contentView as? NSScrollView)?.contentView.bounds.minY ?? 0
        panel.setFrame(frame, display: false)
        if canvas.frame.height > height {
            // A long minimum-size translation at the bottom edge remains fully accessible.
            let scroll = NSScrollView(frame: CGRect(origin: .zero, size: frame.size))
            scroll.drawsBackground = false
            scroll.scrollerStyle = .overlay
            scroll.hasVerticalScroller = true
            scroll.documentView = canvas
            panel.contentView = scroll
            canvas.scroll(CGPoint(x: 0, y: min(max(0, offset), canvas.frame.height - height)))
        } else {
            panel.contentView = canvas
        }
    }

    /// 加载时只显示短暂状态，不用截图冻结原软件的整个选区。
    func showLoading(image: CGImage, screenRect: CGRect, scale: CGFloat, message: String, ownerPID: pid_t,
                     onDismiss: @escaping () -> Void) {
        onDismissLoading = nil
        close(reason: "replace-loading-stage")
        onDismissLoading = onDismiss
        sourcePID = ownerPID
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        anchor = CGRect(x: screenRect.minX, y: primaryTop - screenRect.maxY,
                        width: screenRect.width, height: screenRect.height)
        let frame = utilityFrame(size: CGSize(width: 180, height: 32))
        let p = makePanel(frame: frame, acceptsInput: false)
        p.contentView = OverlayHostingView(rootView:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(message).font(.system(size: 11))
            }
            .padding(.horizontal, 10)
            .frame(width: 180, height: 32)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7)))
        p.orderFrontRegardless()
        panel = p
        installMonitors()
        AppPaths.log("overlay loading generation=\(generation) ownerPID=\(sourcePID) frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0) isOnActiveSpace=\(p.isOnActiveSpace) window=\(p.windowNumber)")
    }

    /// 只在用户主动要求时出现完整译文面板；长内容可以滚动，不依赖原截图高度。
    func showDetails() {
        guard !translations.isEmpty, let session = followUpSession else { return }
        session.onInteraction?()
        optionTask?.cancel()
        actionsPanel?.orderOut(nil)
        if let existing = detailsPanel { existing.makeKeyAndOrderFront(nil); return }
        let frame = utilityFrame(size: CGSize(width: 420, height: 320))
        let p = makePanel(frame: frame, acceptsInput: true)
        p.allowsKey = true
        p.contentView = OverlayHostingView(rootView: OverlayDetailsView(
            session: session, warnings: warnings,
            onClose: { [weak self] in self?.closeDetails() }))
        p.onClose = { [weak self] in self?.closeDetails() }
        detailsPanel = p
        p.makeKeyAndOrderFront(nil)
        AppPaths.log("overlay details shown translations=\(translations.count)")
    }

    private func closeDetails() {
        detailsPanel?.orderOut(nil)
        detailsPanel?.close()
        detailsPanel = nil
    }

    private func makePanel(frame: CGRect, acceptsInput: Bool) -> OverlayPanel {
        let p = OverlayPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless],
                             backing: .buffered, defer: false)
        p.level = AppearanceStore.shared.alwaysOnTop ? .floating : .normal
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isMovable = false
        p.isMovableByWindowBackground = false
        p.ignoresMouseEvents = !acceptsInput
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllApplications, .fullScreenAuxiliary, .transient]
        p.onClose = { [weak self] in self?.close() }
        return p
    }

    private func utilityFrame(size: CGSize) -> CGRect {
        let screen = NSScreen.screens.max { a, b in
            a.frame.intersection(anchor).area < b.frame.intersection(anchor).area
        } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(origin: .zero, size: size)
        var origin = CGPoint(x: anchor.maxX - size.width, y: anchor.maxY + 6)
        if origin.y + size.height > visible.maxY { origin.y = anchor.minY - size.height - 6 }
        origin.x = max(visible.minX + 4, min(origin.x, visible.maxX - size.width - 4))
        origin.y = max(visible.minY + 4, min(origin.y, visible.maxY - size.height - 4))
        return CGRect(origin: origin, size: size)
    }

    private func showActions() {
        guard panel != nil, !translations.isEmpty, detailsPanel == nil else { return }
        if let p = actionsPanel { p.orderFrontRegardless(); return }
        let frame = utilityFrame(size: CGSize(width: 222, height: 34))
        let p = makePanel(frame: frame, acceptsInput: true)
        p.contentView = OverlayHostingView(rootView: OverlayActionsView(
            onDetails: { [weak self] in self?.showDetails() },
            onCopy: { [weak self] in self?.copyAll() },
            onClose: { [weak self] in self?.close() }))
        actionsPanel = p
        p.orderFrontRegardless()
        AppPaths.log("overlay temporary actions shown")
    }

    private func copyAll() {
        let text = lines.sorted { $0.id < $1.id }.compactMap { translations[$0.id] }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        AppPaths.log("overlay copied translations=\(translations.count)")
    }

    private func installMonitors() {
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .scrollWheel, .leftMouseDown, .rightMouseDown, .leftMouseDragged]
        let currentGeneration = generation
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                guard self?.generation == currentGeneration else { return }
                self?.observe(event, local: false)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                guard self?.generation == currentGeneration else { return }
                self?.observe(event, local: true)
            }
            return event
        }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                       object: nil, queue: .main) { [weak self] notification in
            let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, self.generation == currentGeneration, let activatedPID,
                      activatedPID != self.sourcePID,
                      activatedPID != ProcessInfo.processInfo.processIdentifier else { return }
                self.close(reason: "source-app-changed")
            }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                       object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard self?.generation == currentGeneration else { return }
                self?.close(reason: "space-changed")
            }
        })
        for (name, tracking) in [(NSMenu.didBeginTrackingNotification, true), (NSMenu.didEndTrackingNotification, false)] {
            menuObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard self?.generation == currentGeneration else { return }
                    self?.menuTracking = tracking
                }
            })
        }
    }

    private func observe(_ event: NSEvent, local: Bool) {
        guard panel != nil else { return }
        // The task owns its chat panel too. Typing/Esc there must not invalidate the source task.
        if local && TranslationFollowUpWindowController.shared.owns(window: event.window) { return }
        if event.type == .flagsChanged {
            optionTask?.cancel()
            let flags = event.modifierFlags.intersection([.option, .command, .control, .shift])
            if flags == .option {
                let currentGeneration = generation
                optionTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(180))
                    guard !Task.isCancelled, self?.generation == currentGeneration else { return }
                    self?.showActions()
                }
            } else if detailsPanel == nil { actionsPanel?.orderOut(nil) }
            return
        }
        if event.type == .keyDown && event.keyCode == 53 {
            AppPaths.log("overlay dismissed reason=escape generation=\(generation)")
            close()
            return
        }
        if local && event.window === panel && !translations.isEmpty {
            if panel?.contentView is NSScrollView && event.type != .keyDown {
                // This includes drags on the scroller itself and in the text view.
                followUpSession?.onInteraction?()
                return
            }
            if event.type == .keyDown, panel?.firstResponder is NSTextView { return }
            if event.type == .leftMouseDragged { return }
            if event.type == .leftMouseDown || event.type == .rightMouseDown,
               let root = panel?.contentView, root.hitTest(event.locationInWindow) is NSTextView { return }
        }
        // 菜单鼠标入口需要保留结果；不能因鼠标停在顶部而忽略键盘/滚轮事件。
        let point = NSEvent.mouseLocation
        let mouseDown = event.type == .leftMouseDown || event.type == .rightMouseDown
        let inMenuBar = NSScreen.screens.contains {
            let height = max(NSStatusBar.system.thickness, $0.frame.maxY - $0.visibleFrame.maxY)
            return $0.frame.contains(point) && point.y >= $0.frame.maxY - height
        }
        if menuTracking || (mouseDown && inMenuBar) { return }
        let inUtility: Bool
        if local {
            inUtility = event.window === actionsPanel || event.window === detailsPanel
                || TranslationFollowUpWindowController.shared.owns(window: event.window)
        } else if event.type == .keyDown {
            inUtility = false
        } else {
            let point = NSEvent.mouseLocation
            inUtility = [actionsPanel, detailsPanel].contains { $0?.isVisible == true && $0!.frame.contains(point) }
                || TranslationFollowUpWindowController.shared.contains(point: point)
        }
        if event.type == .keyDown {
            optionTask?.cancel()
            if inUtility { return }
            // 输入或快捷键会改变源界面；不阻止原事件，只清除旧文字补丁。
            AppPaths.log("overlay dismissed reason=source-key generation=\(generation)")
            close()
        } else if !inUtility {
            if event.type == .scrollWheel || event.type == .leftMouseDragged {
                AppPaths.log("overlay dismissed reason=source-scroll-or-drag generation=\(generation)")
                close()
            } else if event.type == .leftMouseDown || event.type == .rightMouseDown {
                // 点击仍送达原软件；其内容可能随之变化，及时清除旧补丁。
                AppPaths.log("overlay dismissed reason=source-click generation=\(generation)")
                close()
            }
        }
    }

    func close(reason: String = "requested") {
        if panel != nil {
            AppPaths.log("overlay closed reason=\(reason) generation=\(generation) ownerPID=\(sourcePID) frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)")
        }
        generation += 1
        optionTask?.cancel(); optionTask = nil
        autoCloseTimer?.invalidate(); autoCloseTimer = nil
        if let token = globalMonitor { NSEvent.removeMonitor(token); globalMonitor = nil }
        if let token = localMonitor { NSEvent.removeMonitor(token); localMonitor = nil }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        for observer in menuObservers { NotificationCenter.default.removeObserver(observer) }
        menuObservers.removeAll()
        menuTracking = false
        for window in [detailsPanel, actionsPanel, panel] { window?.orderOut(nil); window?.close() }
        detailsPanel = nil; actionsPanel = nil; panel = nil
        followUpSession?.end()
        followUpSession = nil
        lines = []; translations = [:]; warnings = []
        let dismiss = onDismissLoading
        onDismissLoading = nil
        dismiss?()
    }

    var isVisible: Bool { panel?.isVisible ?? false }
    var presentationGeneration: Int { generation }
}

private extension CGRect {
    var area: CGFloat { isNull || isEmpty ? 0 : width * height }
}

final class OverlayPanel: NSPanel {
    var onClose: (() -> Void)?
    var allowsKey = false
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onClose?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onClose?() } else { super.keyDown(with: event) }
    }
}

private final class OverlayHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct OverlayActionsView: View {
    var onDetails: () -> Void
    var onCopy: () -> Void
    var onClose: () -> Void
    @State private var copied = false
    var body: some View {
        HStack(spacing: 12) {
            Button("查看译文", action: onDetails)
            Button(copied ? "已复制" : "复制全部") { onCopy(); copied = true }
            Button(action: onClose) { Image(systemName: "xmark") }.help("清除译文")
        }
        .buttonStyle(.plain)
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .frame(width: 222, height: 34)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct OverlayDetailsView: View {
    @ObservedObject var session: TranslationFollowUpSession
    let warnings: [String]
    let onClose: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("译文").font(.headline)
                Spacer()
                Button(action: onClose) { Image(systemName: "xmark") }.buttonStyle(.plain).help("关闭译文详情")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(session.lines.sorted { $0.id < $1.id }) { line in
                        TranslationResultBlockView(session: session, blockID: line.id)
                    }
                    ForEach(warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .frame(width: 420, height: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}
