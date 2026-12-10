import AppKit
import SwiftUI

/// 选中文字模式的轻量翻译浮窗。
/// 不使用截图画布；显示原文、译文、复制按钮；可拖动、可关闭、可自动关闭。
@MainActor
final class TextTranslationWindowController: NSObject {
    static let shared = TextTranslationWindowController()

    private var panel: NSPanel?
    private var autoCloseTimer: Timer?
    private var followUpSession: TranslationFollowUpSession?
    private var generation = 0

    /// 显示加载状态
    func showLoading(near rect: CGRect?, message: String) {
        present(view: TextTranslationView(state: .loading(message), onClose: { [weak self] in self?.close() }),
                near: rect, autoClose: 0)
    }

    /// 显示错误
    func showError(_ message: String, near rect: CGRect?, hint: String? = nil) {
        present(view: TextTranslationView(state: .error(message, hint), onClose: { [weak self] in self?.close() }),
                near: rect, autoClose: 12)
    }

    /// 显示翻译结果
    func show(result: TranslationDispatcher.TextResult, near rect: CGRect?,
              target: Language, autoCloseSeconds: Double,
              context: AppContext? = nil, selection: ModelSelection? = nil) {
        let session = TranslationFollowUpSession(original: result.original, translation: result.translation,
            target: target, context: context ?? result.context, selection: selection ?? .current())
        session.onInteraction = { [weak self] in
            self?.autoCloseTimer?.invalidate()
            self?.autoCloseTimer = nil
        }
        present(view: TextTranslationView(
            state: .result(result, target, session),
            onClose: { [weak self] in self?.close() }
        ), near: rect, autoClose: autoCloseSeconds)
        followUpSession = session
    }

    private func present(view: TextTranslationView, near rect: CGRect?, autoClose: Double) {
        close()
        let size = CGSize(width: 440, height: 310)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)

        let p = TextResultPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.nonactivatingPanel, .borderless, .resizable],
                        backing: .buffered, defer: false)
        p.level = AppearanceStore.shared.alwaysOnTop ? .floating : .normal
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovable = true
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.onClose = { [weak self] in self?.close() }
        p.collectionBehavior = [.canJoinAllApplications, .fullScreenAuxiliary, .transient]
        p.contentView = hosting

        // 定位：靠近选中文字，不遮挡主要阅读区域（优先放在选区下方）
        var origin = CGPoint(x: 0, y: 0)
        if let r = rect, let screen = NSScreen.screens.first(where: { $0.frame.intersects(r) }) ?? NSScreen.main {
            let totalHeight = NSScreen.screens.map(\.frame.maxY).max() ?? screen.frame.maxY
            let appkitY = totalHeight - r.maxY
            origin = CGPoint(x: r.minX, y: appkitY - size.height - 10)
            let visible = screen.visibleFrame
            if origin.y < visible.minY {
                // 下方空间不足 → 放到选区上方
                origin.y = appkitY + r.height + 10
            }
            origin.x = max(visible.minX + 8, min(origin.x, visible.maxX - size.width - 8))
            origin.y = max(visible.minY + 8, min(origin.y, visible.maxY - size.height - 8))
        } else if let screen = NSScreen.main {
            let v = screen.visibleFrame
            origin = CGPoint(x: v.midX - size.width / 2, y: v.midY - size.height / 2)
        }
        p.setFrameOrigin(origin)
        p.makeKeyAndOrderFront(nil)
        panel = p

        if autoClose > 0 {
            let currentGeneration = generation
            autoCloseTimer = Timer.scheduledTimer(withTimeInterval: autoClose, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard self?.generation == currentGeneration else { return }
                    self?.close()
                }
            }
        }
    }

    func close() {
        generation += 1
        autoCloseTimer?.invalidate()
        autoCloseTimer = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        followUpSession?.end()
        followUpSession = nil
    }

    var isVisible: Bool { panel?.isVisible ?? false }
}

private final class TextResultPanel: NSPanel {
    var onClose: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onClose?() }
}

/// 文本翻译浮窗内容
struct TextTranslationView: View {
    enum State {
        case loading(String)
        case error(String, String?)
        case result(TranslationDispatcher.TextResult, Language, TranslationFollowUpSession)
    }

    let state: State
    let onClose: () -> Void

    @State private var showCopied = false
    @State private var copiedLabel = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 标题栏
            HStack(spacing: 6) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("文本翻译")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button { onClose() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch state {
                    case .loading(let msg):
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(msg).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 80)

                    case .error(let msg, let hint):
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text(msg).font(.system(size: 12))
                            }
                            if let hint {
                                Text(hint)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                    case .result(let r, let target, let session):
                        // 原文
                        VStack(alignment: .leading, spacing: 3) {
                            Text("原文")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(r.original)
                                .font(.system(size: 12))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        // 译文
                        VStack(alignment: .leading, spacing: 3) {
                            Text("译文 · \(target.displayName)")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                            TranslationResultBlockView(session: session, blockID: 0)
                        }
                        .padding(8)
                        .background(Color.accentColor.opacity(0.08))
                        .cornerRadius(6)

                        // 上下文信息
                        if let ctx = r.contextUsed {
                            HStack(spacing: 4) {
                                Image(systemName: "app.badge")
                                    .font(.system(size: 10))
                                Text(ctx)
                                    .font(.system(size: 10))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.secondary)
                        }

                        // 警告
                        if !r.warnings.isEmpty {
                            ForEach(r.warnings.prefix(2), id: \.self) { w in
                                Text("⚠️ \(w)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.orange)
                            }
                        }

                        Button("复制全部") {
                            session.onInteraction?()
                            copy("原文：\n\(r.original)\n\n译文：\n\(session.translations[0] ?? r.translation)", label: "已复制全部")
                        }.controlSize(.small)
                        if showCopied { Text(copiedLabel).font(.caption).foregroundStyle(.green) }
                    }
                }
                .padding(12)
            }
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }

    private func copy(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedLabel = label
        showCopied = true
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            showCopied = false
        }
    }
}
