import Foundation
import Combine

/// Independent conversation using only the messages typed into this window.
@MainActor
final class ChatSession: ObservableObject {
    struct Turn: Identifiable {
        let id: UUID
        let question: String
        let answer: String
    }

    struct Pending: Identifiable {
        enum Status {
            case answering
            case cancelled
            case failed(String)
        }

        let id: UUID
        let question: String
        var status: Status
    }

    @Published var selection = ModelSelection.current()
    @Published var draft = "" {
        didSet { if draft != oldValue { inputError = nil } }
    }
    @Published private(set) var turns: [Turn] = []
    @Published private(set) var pending: Pending?
    @Published private(set) var inputError: String?

    private var operation: Task<Void, Never>?
    private static let displayedTurnLimit = 30
    private static let contextTurnLimit = 8

    var isBusy: Bool {
        if case .answering? = pending?.status { return true }
        return false
    }

    var canSend: Bool { !isBusy && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func submit() {
        guard canSend else { return }
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if begin(question) { draft = "" }
    }

    func retry() {
        guard !isBusy, let question = pending?.question else { return }
        _ = begin(question)
    }

    func cancel() {
        guard isBusy else { return }
        operation?.cancel()
        operation = nil
        pending?.status = .cancelled
    }

    func clear() {
        cancel()
        pending = nil
        turns = []
        draft = ""
        inputError = nil
        AppPaths.log("chat cleared")
    }

    private func begin(_ question: String) -> Bool {
        let model = selection
        guard let request = makePrompt(question, selection: model) else {
            inputError = "这条消息超过当前模型的输入长度，请缩短后再发。"
            return false
        }
        let id = UUID()
        pending = Pending(id: id, question: question, status: .answering)
        inputError = nil

        let system = """
        You are the user's general-purpose AI assistant. Answer the latest user message directly, in the language they use or request.
        The JSON messages are in chronological order. User and assistant roles identify the conversation history. Continue the conversation naturally using relevant history, which may be shortened.
        Respond with useful, accurate text. Use plain text or Markdown when helpful. Do not wrap your answer in JSON. If you are unsure, say so.
        """
        let start = ContinuousClock.now
        AppPaths.log("chat start id=\(id) engine=\(model.engine.rawValue) history=\(request.historyCount)")
        operation = Task { [weak self] in
            do {
                let answer = try await TranslationCoordinator.shared.answer(system: system, user: request.text,
                                                                             selection: model)
                guard let self, self.pending?.id == id, self.isBusy, !Task.isCancelled else { return }
                self.turns.append(Turn(id: id, question: question, answer: answer))
                if self.turns.count > Self.displayedTurnLimit {
                    self.turns.removeFirst(self.turns.count - Self.displayedTurnLimit)
                }
                self.pending = nil
                self.operation = nil
                AppPaths.log("chat complete id=\(id) elapsed=\(start.duration(to: .now))")
            } catch {
                guard let self, self.pending?.id == id, self.isBusy, !Task.isCancelled else { return }
                self.pending?.status = .failed(error.localizedDescription)
                self.operation = nil
                AppPaths.log("chat failed id=\(id) engine=\(model.engine.rawValue)")
            }
        }
        return true
    }

    private struct Message: Encodable {
        enum Role: String, Encodable { case user, assistant }
        let role: Role
        let content: String
    }

    private struct Prompt: Encodable {
        let messages: [Message]
    }

    private func makePrompt(_ question: String, selection: ModelSelection) -> (text: String, historyCount: Int)? {
        let limit: Int
        switch selection {
        case .local:
            let llm = LocalLLMService.shared
            let reserved = min(llm.maxTokens, llm.contextLength / 3)
            // Treat the UTF-8 byte count as a conservative input budget for local tokenizers.
            limit = max(256, min(12_000, llm.contextLength - reserved - 320))
        case .api:
            limit = 20_000
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var messages = [Message(role: .user, content: question)]
        // Check before encoding so an unusually large paste never creates another large allocation.
        guard question.utf8.count <= limit, let initial = try? encoder.encode(Prompt(messages: messages)),
              initial.count <= limit else { return nil }
        var encoded = initial
        var historyCount = 0
        for turn in turns.suffix(Self.contextTurnLimit).reversed() {
            let pair = [Message(role: .user, content: Self.prefix(turn.question, utf8Limit: 600)),
                        Message(role: .assistant, content: Self.prefix(turn.answer, utf8Limit: 1_000))]
            let candidate = pair + messages
            guard let data = try? encoder.encode(Prompt(messages: candidate)), data.count <= limit else { break }
            messages = candidate
            encoded = data
            historyCount += 1
        }
        return (String(decoding: encoded, as: UTF8.self), historyCount)
    }

    private static func prefix(_ text: String, utf8Limit: Int) -> String {
        guard text.utf8.count > utf8Limit else { return text }
        var remaining = utf8Limit - "…".utf8.count
        let prefix = text.prefix { character in
            remaining -= String(character).utf8.count
            return remaining >= 0
        }
        return String(prefix) + "…"
    }
}
