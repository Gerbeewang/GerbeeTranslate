import AppKit
import SwiftUI

@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {
    static let shared = ChatWindowController()

    private let session = ChatSession()
    private var panel: NSPanel?
    private weak var editor: NSTextView?

    func show() {
        if panel == nil {
            let window = ChatPanel(contentRect: NSRect(x: 0, y: 0, width: 650, height: 590),
                                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "AI 对话"
            window.contentMinSize = NSSize(width: 440, height: 370)
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllApplications, .fullScreenAuxiliary, .transient]
            window.delegate = self
            panel = window
            window.contentView = NSHostingView(rootView: ChatView(session: session, onCreateEditor: registerEditor))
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

        // The menu-bar accessory must activate for native text editing and IME input.
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        if let editor { panel.makeFirstResponder(editor) }
        AppPaths.log("chat window opened")
    }

    func windowWillClose(_ notification: Notification) {
        session.cancel()
    }

    private func registerEditor(_ editor: NSTextView) {
        self.editor = editor
        panel?.initialFirstResponder = editor
        // SwiftUI can create the editor after the panel has already become key.
        DispatchQueue.main.async { [weak self, weak editor] in
            guard let panel = self?.panel, panel.isKeyWindow, let editor,
                  editor.window === panel, self?.editor === editor else { return }
            panel.makeFirstResponder(editor)
        }
    }
}

private final class ChatPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct ChatView: View {
    @ObservedObject var session: ChatSession
    let onCreateEditor: (NSTextView) -> Void

    private let transcriptEnd = "chat-transcript-end"

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ModelSelectionPicker(selection: $session.selection, accessibilityTitle: "对话模型")
                    .help("选择 AI 对话使用的本地模型或 API")
                Spacer()
                Button(action: session.clear) {
                    Label("清空对话", systemImage: "trash")
                }
                .disabled(session.turns.isEmpty && session.pending == nil && session.draft.isEmpty)
            }
            .controlSize(.small)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()
            transcript
            Divider()
            composer
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if session.turns.isEmpty && session.pending == nil {
                        Label("开始新对话", systemImage: "bubble.left.and.bubble.right")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 46)
                    }
                    ForEach(session.turns) { turn in
                        message(turn.question, isUser: true)
                        message(turn.answer, isUser: false)
                    }
                    if let pending = session.pending {
                        message(pending.question, isUser: true)
                        pendingStatus(pending.status)
                    }
                    Color.clear.frame(height: 1).id(transcriptEnd)
                }
                .padding(16)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .onAppear { proxy.scrollTo(transcriptEnd, anchor: .bottom) }
            .onChange(of: session.turns.last?.id) { _, _ in proxy.scrollTo(transcriptEnd, anchor: .bottom) }
            .onChange(of: session.pending?.id) { _, _ in proxy.scrollTo(transcriptEnd, anchor: .bottom) }
            .onChange(of: session.isBusy) { _, _ in proxy.scrollTo(transcriptEnd, anchor: .bottom) }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                NativeMultilineEditor(text: $session.draft, accessibilityLabel: "输入消息",
                                      onSubmit: session.submit, onCreate: onCreateEditor)
                if session.draft.isEmpty {
                    Text("输入消息")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 84)
            .background(.quaternary.opacity(0.38), in: RoundedRectangle(cornerRadius: 8))

            if let error = session.inputError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack(spacing: 10) {
                Text("Return 发送 · Shift+Return 换行")
                Spacer()
                if session.selection.engine == .api {
                    Text("API 会收到本对话的近期消息")
                }
                if session.isBusy {
                    Button("停止生成", action: session.cancel)
                } else {
                    Button("发送", action: session.submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(!session.canSend)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
    }

    private func message(_ text: String, isUser: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(isUser ? "你" : "助手")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(verbatim: text)
                .font(.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .contextMenu {
                    Button("复制消息") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(isUser ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }

    @ViewBuilder private func pendingStatus(_ status: ChatSession.Pending.Status) -> some View {
        switch status {
        case .answering:
            ProgressView("正在生成回复…")
                .controlSize(.small)
        case .cancelled, .failed:
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                switch status {
                case .failed(let error):
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                default:
                    Text("已停止生成").foregroundStyle(.secondary)
                }
                Button("重试", action: session.retry)
                    .controlSize(.small)
                    .fixedSize()
            }
            .font(.callout)
        }
    }
}
