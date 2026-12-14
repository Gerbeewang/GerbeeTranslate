import AppKit
import NaturalLanguage
import SwiftUI

/// A standalone editor. The source app is captured before this panel takes focus.
@MainActor
final class ManualTranslationWindowController: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = ManualTranslationWindowController()

    struct Entry: Codable, Identifiable {
        let id: UUID
        let createdAt: Date
        let original: String
        let translation: String
        let target: Language
    }

    @Published var source = "" {
        didSet { if source != oldValue { resetResult() } }
    }
    @Published var targetOverride: Language? {
        didSet { if targetOverride != oldValue { resetResult() } }
    }
    @Published var model: ModelSelection {
        didSet { if model != oldValue { resetResult() } }
    }
    @Published private(set) var context: AppContext?
    @Published private(set) var history: [Entry]
    @Published private(set) var result: Entry?
    @Published private(set) var followUp: TranslationFollowUpSession?
    @Published private(set) var sourceLanguage: Language?
    @Published private(set) var isTranslating = false
    @Published private(set) var feedback: String?
    @Published private(set) var error: String?

    private var panel: NSPanel?
    private weak var editor: NSTextView?
    private var request: Task<Void, Never>?
    private var requestID: UUID?
    private static let historyURL = AppPaths.config.appendingPathComponent("manual_translation_history.json")
    private static let historyLimit = 30
    private static let historyByteLimit = 512 * 1024

    private override init() {
        let preferences = ToolbarPreferences.shared
        targetOverride = preferences.userPickedLanguage ? preferences.targetLanguage : nil
        model = .current()
        if let data = try? Data(contentsOf: Self.historyURL), data.count <= Self.historyByteLimit,
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            history = Array(saved.prefix(Self.historyLimit))
        } else {
            history = []
        }
        super.init()
    }

    var hasSource: Bool { !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func show() {
        let detector = AppContextDetector.shared
        let frontmost = detector.captureFrontmostApp()
        if !detector.detectApp {
            context = nil
        } else if !frontmost.isSelf {
            context = detector.context(for: frontmost)
        } else if let context, context.pid > 0,
                  NSRunningApplication(processIdentifier: context.pid)?.isTerminated != false {
            self.context = nil
        }

        if panel == nil {
            let size = NSSize(width: 610, height: 480)
            let window = ManualTranslationPanel(contentRect: NSRect(origin: .zero, size: size),
                                 styleMask: [.titled, .closable, .resizable],
                                 backing: .buffered, defer: false)
            window.title = "文本翻译"
            window.contentMinSize = NSSize(width: 470, height: 380)
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllApplications, .fullScreenAuxiliary, .transient]
            window.level = .floating
            window.delegate = self
            panel = window
            window.contentView = NSHostingView(rootView: ManualTranslationView(controller: self))
        }

        guard let panel else { return }
        if !panel.isVisible || !panel.isOnActiveSpace {
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            if let visible = screen?.visibleFrame {
                let size = panel.frame.size
                panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2))
            } else {
                panel.center()
            }
        }
        // This is an editor. Becoming active is required for native paste, IME and keyboard focus.
        // Capture the source application above, before activating this window.
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        if let editor { panel.makeFirstResponder(editor) }
        AppPaths.log("manual translation window opened sourceApp=\(context?.appName ?? "generic") domain=\(context?.domain ?? "generic")")
    }

    func registerEditor(_ editor: NSTextView) {
        self.editor = editor
        panel?.initialFirstResponder = editor
        // SwiftUI can create the editor after the panel has already become key.
        DispatchQueue.main.async { [weak self, weak editor] in
            guard let panel = self?.panel, panel.isKeyWindow, let editor,
                  editor.window === panel, self?.editor === editor else { return }
            panel.makeFirstResponder(editor)
        }
    }

    func windowWillClose(_ notification: Notification) {
        resetResult()
    }

    func clear() {
        if source.isEmpty { resetResult() } else { source = "" }
        if let editor { panel?.makeFirstResponder(editor) }
    }

    func cancel() {
        request?.cancel()
        request = nil
        requestID = nil
        isTranslating = false
    }

    private func resetResult() {
        cancel()
        followUp?.end()
        followUp = nil
        result = nil
        sourceLanguage = nil
        feedback = nil
        error = nil
    }

    func translate() {
        guard !isTranslating else { return }
        let original = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { return }
        resetResult()
        let recognized = Self.detectLanguage(original)
        sourceLanguage = recognized
        let target = targetOverride ?? recognized.map { $0.isChinese ? .english : .simplifiedChinese }
            ?? Language.defaultTarget(forSourceText: original)
        let selection = model
        let context = context
        let input = SelectedTextResult(text: original, contextText: nil, controlName: nil,
                                       windowTitle: context?.windowTitle, method: .manual, selectionRect: nil)
        let id = UUID()
        requestID = id
        isTranslating = true
        AppPaths.log("manual translation start engine=\(selection.engine.rawValue) target=\(target.rawValue) characters=\(original.count)")
        request = Task { [weak self] in
            guard let self else { return }
            defer {
                if requestID == id {
                    requestID = nil
                    request = nil
                    isTranslating = false
                }
            }
            do {
                let output = try await TranslationDispatcher.shared.translateText(
                    input, target: target, engine: selection.engine, apiConfigID: selection.apiConfigID,
                    context: context, sequence: 0, localModelID: selection.localModelID
                )
                guard requestID == id, !Task.isCancelled else { return }
                let entry = Entry(id: UUID(), createdAt: .now, original: output.original,
                                  translation: output.translation, target: target)
                present(entry, context: output.context, selection: selection)
                feedback = output.warnings.first
                remember(entry)
                AppPaths.log("manual translation complete engine=\(selection.engine.rawValue) target=\(target.rawValue)")
            } catch {
                guard requestID == id, !Task.isCancelled else { return }
                self.error = error.localizedDescription
                AppPaths.log("manual translation failed engine=\(selection.engine.rawValue)")
            }
        }
    }

    private static func detectLanguage(_ text: String) -> Language? {
        guard let code = NLLanguageRecognizer.dominantLanguage(for: String(text.prefix(2_000)))?.rawValue else {
            return nil
        }
        switch code {
        case "zh-Hans", "zh": return .simplifiedChinese
        case "zh-Hant": return .traditionalChinese
        default: return Language(rawValue: code)
        }
    }

    private func present(_ entry: Entry, context: AppContext?, selection: ModelSelection) {
        followUp?.end()
        let session = TranslationFollowUpSession(original: entry.original, translation: entry.translation,
                                                 target: entry.target, context: context, selection: selection)
        session.onTranslationChanged = { [weak self, weak session] _, text in
            guard let self, let session, followUp === session, let result else { return }
            let updated = Entry(id: result.id, createdAt: .now, original: result.original,
                                translation: text, target: result.target)
            self.result = updated
            remember(updated)
        }
        followUp = session
        result = entry
    }

    func restore(_ entry: Entry) {
        resetResult()
        source = entry.original
        targetOverride = entry.target
        sourceLanguage = Self.detectLanguage(entry.original)
        present(entry, context: nil, selection: model)
    }

    private func remember(_ entry: Entry) {
        history.removeAll { $0.original == entry.original && $0.target == entry.target }
        history.insert(entry, at: 0)
        history = Array(history.prefix(Self.historyLimit))
        saveHistory()
    }

    func clearHistory() {
        history = []
        saveHistory()
    }

    private func saveHistory() {
        do {
            let encoder = JSONEncoder()
            // Avoid evicting small entries when a single unusually large result will not fit.
            history = try history.filter { try encoder.encode($0).count < Self.historyByteLimit / 2 }
            var data = try encoder.encode(history)
            while data.count > Self.historyByteLimit {
                history.removeLast()
                data = try encoder.encode(history)
            }
            AppPaths.ensureDirectories()
            try data.write(to: Self.historyURL, options: .atomic)
        } catch {
            feedback = "无法保存最近翻译记录。"
            AppPaths.log("manual translation history could not be saved")
        }
    }

    func copy(_ text: String, feedback: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(text, forType: .string) {
            self.feedback = feedback
        }
    }
}

private final class ManualTranslationPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct ManualTranslationView: View {
    @ObservedObject var controller: ManualTranslationWindowController
    @State private var showHistory = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Picker("目标语言", selection: $controller.targetOverride) {
                    Text("自动").tag(nil as Language?)
                    ForEach(Language.allCases) { language in
                        Text(language.displayName).tag(Optional(language))
                    }
                }
                .fixedSize()
                ModelSelectionPicker(selection: $controller.model)
                Spacer(minLength: 4)
                Button { showHistory.toggle() } label: {
                    Label("最近记录", systemImage: "clock.arrow.circlepath")
                }
                .popover(isPresented: $showHistory, arrowEdge: .bottom) { historyView }
            }

            HStack {
                Text("原文").fontWeight(.medium)
                Text(controller.sourceLanguage?.displayName ?? "自动识别").foregroundStyle(.secondary)
                Spacer()
                Button("复制原文") { controller.copy(controller.source, feedback: "已复制原文") }
                    .disabled(!controller.hasSource)
                Button("清空") { controller.clear() }
                    .disabled(controller.source.isEmpty)
            }
            .controlSize(.small)

            ZStack(alignment: .topLeading) {
                NativeMultilineEditor(text: $controller.source, accessibilityLabel: "原文",
                                      onSubmit: controller.translate, onCreate: controller.registerEditor)
                if controller.source.isEmpty {
                    Text("输入或粘贴要翻译的文字")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 76, maxHeight: .infinity)
            .background(.quaternary.opacity(0.38), in: RoundedRectangle(cornerRadius: 8))

            HStack {
                Text("译文").fontWeight(.medium)
                if let output = controller.result {
                    Text(output.target.displayName).foregroundStyle(.secondary)
                }
                Spacer()
                if let text = controller.result?.translation {
                    Button("复制译文") { controller.copy(text, feedback: "已复制译文") }
                }
            }
            .controlSize(.small)

            ScrollView {
                if let task = controller.followUp {
                    TranslationResultBlockView(session: task, blockID: 0)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if controller.isTranslating {
                    ProgressView("正在翻译…").controlSize(.small)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let error = controller.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("译文会显示在这里")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(10)
            .frame(minHeight: 64, maxHeight: .infinity)
            .background(.quaternary.opacity(0.38), in: RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 8) {
                if let feedback = controller.feedback {
                    Text(feedback)
                } else if let context = controller.context, !context.appName.isEmpty {
                    Label([context.appName, context.domain].compactMap { $0 }.joined(separator: " · "),
                          systemImage: "app")
                } else {
                    Text("Return 翻译 · Shift+Return 换行")
                }
                Spacer()
                if controller.isTranslating {
                    Button("取消", action: controller.cancel)
                } else {
                    Button(controller.result == nil ? "翻译" : "重新翻译", action: controller.translate)
                        .buttonStyle(.borderedProminent)
                        .disabled(!controller.hasSource)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .padding(16)
    }

    private var historyView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近翻译").fontWeight(.medium)
                Spacer()
                Button("清空记录", action: controller.clearHistory)
                    .controlSize(.small)
                    .disabled(controller.history.isEmpty)
            }
            if controller.history.isEmpty {
                Text("还没有翻译记录").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(controller.history) { entry in
                            Button {
                                controller.restore(entry)
                                showHistory = false
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.original).lineLimit(1)
                                    Text(entry.translation).foregroundStyle(.secondary).lineLimit(2)
                                    Text(entry.createdAt, style: .relative)
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
        .padding(12)
        .frame(width: 320)
    }
}

/// Keep editing, paste, undo and input methods on AppKit's native text system.
struct NativeMultilineEditor: NSViewRepresentable {
    @Binding var text: String
    let accessibilityLabel: String
    var onSubmit: () -> Void
    var onCreate: (NSTextView) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        scroll.drawsBackground = false
        view.drawsBackground = false
        view.isRichText = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.allowsUndo = true
        view.font = NSFont.preferredFont(forTextStyle: .body)
        view.textContainerInset = NSSize(width: 7, height: 8)
        view.setAccessibilityLabel(accessibilityLabel)
        view.string = text
        view.delegate = context.coordinator
        onCreate(view)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView, view.string != text, !view.hasMarkedText() else { return }
        view.string = text
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativeMultilineEditor

        init(_ parent: NativeMultilineEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText() else { return false }
            let modifiers = NSApp.currentEvent?.modifierFlags ?? []
            if modifiers.contains(.shift) { return false }
            parent.onSubmit()
            return true
        }
    }
}
