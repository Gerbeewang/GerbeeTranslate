import AppKit
import SwiftUI

/// 选中文字模式的轻量翻译浮窗。
/// 不使用截图画布；显示原文、译文、复制按钮；可拖动、可关闭、可自动关闭。
@MainActor
final class TextTranslationWindowController: NSObject, ObservableObject {
    static let shared = TextTranslationWindowController()

    private var panel: NSPanel?
    private var autoCloseTimer: Timer?
    private var followUpSession: TranslationFollowUpSession?
    private var generation = 0
    private var request: Task<Void, Never>?
    private var input: (selection: SelectedTextResult, context: AppContext?, model: ModelSelection)?
    @Published private(set) var state: TextTranslationView.State = .loading
    @Published private(set) var targetOverride = UserDefaults.standard.string(forKey: "text.targetLanguage")
        .flatMap(Language.init(rawValue:))

    var canChooseTarget: Bool { input != nil }

    func showError(_ message: String, near rect: CGRect?, hint: String? = nil) {
        close()
        state = .error(message, hint)
        present(near: rect)
        scheduleClose(after: 12)
    }

    func translate(_ selection: SelectedTextResult, context: AppContext?, model: ModelSelection,
                   sequence: Int) async {
        close()
        input = (selection, context, model)
        startTranslation(sequence: sequence)
        present(near: selection.selectionRect)
        await request?.value
    }

    func chooseTarget(_ language: Language?) {
        guard input != nil, targetOverride != language else { return }
        targetOverride = language
        UserDefaults.standard.set(language?.rawValue, forKey: "text.targetLanguage")
        startTranslation(sequence: 0)
    }

    private func startTranslation(sequence: Int) {
        guard let input else { return }
        generation += 1
        request?.cancel()
        autoCloseTimer?.invalidate()
        followUpSession?.end()
        followUpSession = nil
        state = .loading
        let target = targetOverride ?? Language.defaultTarget(forSourceText: input.selection.text)
        let model = input.model
        AppPaths.log("text translation start engine=\(model.engine.rawValue) target=\(target.rawValue)")
        request = Task { [weak self] in
            do {
                let result = try await TranslationDispatcher.shared.translateText(
                    input.selection, target: target, engine: model.engine, apiConfigID: model.apiConfigID,
                    context: input.context, sequence: sequence, localModelID: model.localModelID
                )
                guard let self, !Task.isCancelled else { return }
                let session = TranslationFollowUpSession(original: result.original, translation: result.translation,
                                                        target: target, context: result.context, selection: model)
                session.onInteraction = { [weak self] in self?.autoCloseTimer?.invalidate() }
                followUpSession = session
                state = .result(result, target, session)
                scheduleClose(after: AppearanceStore.shared.style.autoCloseSeconds)
                AppPaths.log("text translation complete target=\(target.rawValue)")
            } catch {
                guard let self, !Task.isCancelled else { return }
                state = .error(error.localizedDescription, nil)
                AppPaths.log("text translation failed target=\(target.rawValue)")
            }
        }
    }

    private func present(near rect: CGRect?) {
        let view = TextTranslationView(controller: self)
        let size = CGSize(width: 440, height: 310)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)

        let p = TextResultPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.nonactivatingPanel, .borderless, .resizable],
                        backing: .buffered, defer: false)
        p.contentMinSize = NSSize(width: 365, height: 160)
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
        if var r = rect, let primary = NSScreen.screens.first {
            // AX reports global top-left coordinates relative to the primary display.
            r.origin.y = primary.frame.maxY - r.maxY
            let screen = NSScreen.screens.first { $0.frame.intersects(r) } ?? NSScreen.main ?? primary
            origin = CGPoint(x: r.minX, y: r.minY - size.height - 10)
            let visible = screen.visibleFrame
            if origin.y < visible.minY {
                // 下方空间不足 → 放到选区上方
                origin.y = r.maxY + 10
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
    }

    private func scheduleClose(after autoClose: Double) {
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
        request?.cancel()
        request = nil
        input = nil
        autoCloseTimer?.invalidate()
        autoCloseTimer = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        followUpSession?.end()
        followUpSession = nil
        state = .loading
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
        case loading
        case error(String, String?)
        case result(TranslationDispatcher.TextResult, Language, TranslationFollowUpSession)
    }

    @ObservedObject var controller: TextTranslationWindowController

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
                if controller.canChooseTarget {
                    Picker("目标语言", selection: Binding(
                        get: { controller.targetOverride }, set: controller.chooseTarget
                    )) {
                        Text("自动").tag(nil as Language?)
                        ForEach(Language.allCases) { language in
                            Text(language.displayName).tag(Optional(language))
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
                Button { controller.close() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch controller.state {
                    case .loading:
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在翻译…").font(.system(size: 12)).foregroundStyle(.secondary)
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
