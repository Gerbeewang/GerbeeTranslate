import AppKit

/// The window is measured in points. Its flipped document view uses the capture's
/// pixels so the bitmap, line breaks, selection and pointer share a coordinate space.
@MainActor
final class OverlayTextCanvas: NSView {
    private let background: CGImage
    private let blocks: [OverlayRenderer.TextLayout]
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    init(composite: OverlayRenderer.Composite, scale: CGFloat,
         onInteraction: @escaping () -> Void, copyAll: @escaping () -> Void,
         showDetails: @escaping () -> Void, dismiss: @escaping () -> Void) {
        background = composite.background
        blocks = composite.blocks
        let pixels = CGSize(width: background.width, height: background.height)
        super.init(frame: CGRect(x: 0, y: 0, width: pixels.width / scale, height: pixels.height / scale))
        bounds = CGRect(origin: .zero, size: pixels)
        for block in blocks {
            let view = OverlayParagraphView(frame: block.frame, textContainer: block.container)
            view.drawsBackground = false
            view.isEditable = false
            view.isSelectable = true
            view.isRichText = true
            view.isVerticallyResizable = false
            view.isHorizontallyResizable = false
            view.textContainerInset = .zero
            block.container.widthTracksTextView = false
            block.container.heightTracksTextView = false
            block.container.containerSize = CGSize(width: block.frame.width, height: .greatestFiniteMagnitude)
            if block.angle != 0 { view.frameRotation = block.angle * 180 / .pi }
            view.setAccessibilityLabel("截图译文第\(block.id)段")
            view.toolTip = "单击选中本段，拖动选字，按 ⌘C 复制。右键查看更多操作。"
            view.onInteraction = onInteraction
            view.copyAll = copyAll
            view.showDetails = showDetails
            view.dismiss = dismiss
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(dirtyRect)
        context.saveGState()
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(background, in: bounds)
        context.restoreGState()
    }
}

private final class OverlayParagraphView: NSTextView {
    var onInteraction: (() -> Void)?
    var copyAll: (() -> Void)?
    var showDetails: (() -> Void)?
    var dismiss: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onInteraction?()
        window?.makeKey()
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
        if event.clickCount == 1 && selectedRange().length == 0 { selectAll(nil) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.control, .command, .shift, .option])
        if window?.firstResponder === self && flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": copy(nil); return true
            case "a": selectAll(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func copy(_ sender: Any?) {
        let selection = selectedRange()
        guard selection.length > 0 else { return }
        copyText((string as NSString).substring(with: selection))
    }

    private func copyText(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onInteraction?()
        window?.makeKey()
        window?.makeFirstResponder(self)
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, _ key: String = "") {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
        }
        if selectedRange().length > 0 { item("复制所选文字", #selector(copy(_:)), "c") }
        item("复制本段", #selector(copyParagraph))
        item("复制全部译文", #selector(copyDocument))
        menu.addItem(.separator())
        item("查看译文与追问…", #selector(openDetails))
        item("清除截图译文", #selector(closeOverlay))
        return menu
    }

    @objc private func copyParagraph() { copyText(string) }
    @objc private func copyDocument() { copyAll?() }
    @objc private func openDetails() { showDetails?() }
    @objc private func closeOverlay() { dismiss?() }
}
