import AppKit
import SwiftUI

/// Keeps the fixed canvas separate from interactive controls. The canvas never receives mouse events.
@MainActor
final class LiveTranslationOverlay {
    private var canvas: NSPanel?
    private weak var canvasView: LiveCanvasView?
    private var controls: LivePanel?
    private var results: LivePanel?
    private var anchor = CGRect.zero
    private var visibleFrame = CGRect.zero

    func show(selection: SelectionResult, controller: LiveTranslationController) {
        close()
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? selection.screen.frame.maxY
        anchor = CGRect(x: selection.rect.minX, y: primaryTop - selection.rect.maxY,
                        width: selection.rect.width, height: selection.rect.height)
        visibleFrame = selection.screen.visibleFrame
        let layer = makePanel(frame: anchor, acceptsInput: false)
        let view = LiveCanvasView(frame: CGRect(origin: .zero, size: anchor.size))
        layer.contentView = view
        layer.orderFrontRegardless()
        canvas = layer
        canvasView = view

        let size = CGSize(width: min(580, visibleFrame.width - 12), height: 67)
        let panel = makePanel(frame: utilityFrame(size: size), acceptsInput: true)
        panel.contentView = NSHostingView(rootView: LiveControls(controller: controller))
        panel.orderFrontRegardless()
        controls = panel
        AppPaths.log("live canvas created frame=\(anchor) mousePassThrough=\(layer.ignoresMouseEvents) isOnActiveSpace=\(layer.isOnActiveSpace)")
    }

    func draw(_ image: CGImage, originalSize: CGSize) {
        canvasView?.image = image
        canvasView?.sourceSize = originalSize
        canvasView?.needsDisplay = true
    }

    func clearCanvas() {
        guard canvasView?.image != nil else { return }
        canvasView?.image = nil
        canvasView?.needsDisplay = true
    }

    func showResults(_ session: TranslationFollowUpSession) {
        if let results { results.makeKeyAndOrderFront(nil); return }
        let size = CGSize(width: min(520, visibleFrame.width - 12), height: min(410, visibleFrame.height - 12))
        let panel = makePanel(frame: utilityFrame(size: size), acceptsInput: true)
        panel.contentView = NSHostingView(rootView: LiveResults(session: session, onClose: { [weak self] in
            self?.dismissResults()
        }))
        panel.makeKeyAndOrderFront(nil)
        results = panel
    }

    func dismissResults() {
        results?.orderOut(nil)
        results?.close()
        results = nil
    }

    func isControlWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window === controls
    }

    var containsMouseLocation: Bool { anchor.contains(NSEvent.mouseLocation) }

    func close() {
        dismissResults()
        controls?.orderOut(nil)
        controls?.close()
        controls = nil
        canvas?.orderOut(nil)
        canvas?.close()
        canvas = nil
        canvasView = nil
    }

    private func utilityFrame(size: CGSize) -> CGRect {
        let above = anchor.maxY + 7
        let below = anchor.minY - size.height - 7
        let x = min(max(anchor.minX, visibleFrame.minX + 6), visibleFrame.maxX - size.width - 6)
        // Keeping controls outside the region preserves normal scrolling. If the
        // region fills the screen, the small controls sit against its upper edge.
        let y = above + size.height <= visibleFrame.maxY ? above :
            (below >= visibleFrame.minY ? below : visibleFrame.maxY - size.height - 7)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private func makePanel(frame: CGRect, acceptsInput: Bool) -> LivePanel {
        let panel = LivePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        panel.allowsInput = acceptsInput
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = acceptsInput
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = !acceptsInput
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllApplications, .fullScreenAuxiliary, .transient]
        return panel
    }
}

private final class LivePanel: NSPanel {
    var allowsInput = false
    override var canBecomeKey: Bool { allowsInput }
    override var canBecomeMain: Bool { false }
}

private final class LiveCanvasView: NSView {
    var image: CGImage?
    var sourceSize = CGSize.zero
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(dirtyRect)
        guard let image, sourceSize.width > 0, sourceSize.height > 0 else { return }
        let width = CGFloat(image.width) * bounds.width / sourceSize.width
        let height = CGFloat(image.height) * bounds.height / sourceSize.height
        context.saveGState()
        context.clip(to: bounds)
        // Anchor the source's top edge even if composite added canvas below it.
        context.draw(image, in: CGRect(x: 0, y: bounds.height - height, width: width, height: height))
        context.restoreGState()
    }
}

private struct LiveControls: View {
    @ObservedObject var controller: LiveTranslationController

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("实时翻译")
                    .font(.subheadline.weight(.semibold))
                Text(controller.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(controller.status)
                    .accessibilityIdentifier("live-status")
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button(controller.isPaused ? "继续" : "暂停") {
                    if controller.isPaused { controller.resume() } else { controller.pause() }
                }
                Button("停止", role: .destructive) { controller.stop() }
                Picker("目标语言", selection: $controller.target) {
                    Text("自动识别").tag(nil as Language?)
                    ForEach(Language.allCases) { language in
                        Text(language.displayName).tag(Optional(language))
                    }
                }
                .labelsHidden()
                .accessibilityLabel("目标语言")
                ModelSelectionPicker(selection: $controller.model)
                Button("清空缓存") { controller.clearCache() }
                Button("选择译文") { controller.showResults() }
                    .disabled(controller.followUp == nil)
                    .help("暂停监测，选择、复制或追问译文")
                Spacer(minLength: 0)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct LiveResults: View {
    @ObservedObject var session: TranslationFollowUpSession
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("实时译文").font(.headline)
                Spacer()
                Button("关闭", action: onClose).keyboardShortcut(.cancelAction)
            }
            if session.translations.isEmpty {
                ContentUnavailableView("当前区域没有译文", systemImage: "text.bubble")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(session.lines.filter { session.translations[$0.id] != nil }) { line in
                            TranslationResultBlockView(session: session, blockID: line.id)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}
