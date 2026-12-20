import Foundation

/// 本地 LLM 服务：管理 llama.cpp Helper 进程与推理参数。
@MainActor
final class LocalLLMService: ObservableObject {
    static let shared = LocalLLMService()

    @Published private(set) var backendDescription: String = ""
    @Published private(set) var isReady = false
    @Published private(set) var lastPromptTokens = 0
    @Published private(set) var lastGenTokens = 0
    @Published private(set) var lastTTFTms = 0
    @Published private(set) var lastTotalMs = 0

    // 推理参数（持久化）
    @Published var contextLength: Int {
        didSet { UserDefaults.standard.set(contextLength, forKey: "llm.contextLength") }
    }
    @Published var temperature: Double {
        didSet { UserDefaults.standard.set(temperature, forKey: "llm.temperature") }
    }
    @Published var topP: Double {
        didSet { UserDefaults.standard.set(topP, forKey: "llm.topP") }
    }
    @Published var topK: Int {
        didSet { UserDefaults.standard.set(topK, forKey: "llm.topK") }
    }
    @Published var maxTokens: Int {
        didSet { UserDefaults.standard.set(maxTokens, forKey: "llm.maxTokens") }
    }
    @Published var gpuLayers: Int {
        didSet { UserDefaults.standard.set(gpuLayers, forKey: "llm.gpuLayers") }
    }
    /// 空闲多少秒后自动退出推理进程并释放内存
    @Published var idleTimeout: Double {
        didSet {
            UserDefaults.standard.set(idleTimeout, forKey: "idle.timeout")
            helper.setIdleTimeout(idleTimeout)
            OCRService.shared.helper.setIdleTimeout(idleTimeout)
        }
    }
    let helper: HelperProcess

    private init() {
        let d = UserDefaults.standard
        contextLength = d.object(forKey: "llm.contextLength") as? Int ?? 4096
        temperature = d.object(forKey: "llm.temperature") as? Double ?? 0.2
        topP = d.object(forKey: "llm.topP") as? Double ?? 0.9
        topK = d.object(forKey: "llm.topK") as? Int ?? 40
        maxTokens = d.object(forKey: "llm.maxTokens") as? Int ?? 2048
        gpuLayers = d.object(forKey: "llm.gpuLayers") as? Int ?? -1
        let timeout = d.object(forKey: "idle.timeout") as? Double ?? 60
        idleTimeout = timeout
        helper = HelperProcess(kind: .llm, idleTimeout: max(10, timeout))
        helper.onStateChange = { [weak self] state in
            Task { @MainActor in
                self?.isReady = (state == .ready || state == .busy)
                if case .stopped = state { self?.backendDescription = "" }
            }
        }
    }

    /// 生成文本
    func generate(system: String, user: String, modelID: String? = nil) async throws -> String {
        let registry = LLMModelRegistry.shared
        let selected = modelID.map { id in registry.models.first { $0.id == id && $0.exists } } ?? registry.selectedModel
        guard let model = selected else {
            throw NSError(domain: "LocalLLM", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "尚未选择本地模型。请在「设置 → 本地 LLM」中下载或导入 GGUF 模型。"
            ])
        }
        let loadRequest: [String: Any] = [
            "cmd": "load",
            "model": model.path,
            "n_ctx": contextLength,
            "n_gpu_layers": gpuLayers,
        ]

        let resp = try await helper.request([
            "cmd": "generate",
            "system": system,
            "user": user,
            "n_predict": maxTokens,
            "temperature": temperature,
            "top_p": topP,
            "top_k": topK,
            "disable_thinking": true,
        ], loading: loadRequest, timeout: 300)

        if let b = resp.backend, !b.isEmpty { backendDescription = b }
        lastPromptTokens = resp["prompt_tokens"] as? Int ?? 0
        lastGenTokens = resp["gen_tokens"] as? Int ?? 0
        lastTTFTms = resp["ttft_ms"] as? Int ?? 0
        lastTotalMs = resp["total_ms"] as? Int ?? 0
        return resp["text"] as? String ?? ""
    }

    /// 重启运行时（切换模型后生效）
    func restart() {
        helper.terminate()
        isReady = false
        backendDescription = ""
    }

    /// 立即释放内存
    func releaseMemory() {
        helper.terminate()
    }

    var stateDescription: String {
        switch helper.state {
        case .stopped: return "未运行（内存已释放）"
        case .launching: return "正在启动…"
        case .ready: return "就绪"
        case .busy: return "推理中…"
        case .failed(let m): return "失败：\(m)"
        }
    }
}

/// 翻译协调器：统一本地模型与 API 两条路径。
@MainActor
final class TranslationCoordinator: ObservableObject {
    static let shared = TranslationCoordinator()

    private let api = APITranslator()
    /// 自定义提示词（为空则使用默认）
    @Published var customSystemPrompt: String {
        didSet { UserDefaults.standard.set(customSystemPrompt, forKey: "translate.systemPrompt") }
    }
    /// 发送给模型的最大 OCR 字符数
    @Published var maxContextChars: Int {
        didSet { UserDefaults.standard.set(maxContextChars, forKey: "translate.maxChars") }
    }

    private init() {
        let d = UserDefaults.standard
        customSystemPrompt = d.string(forKey: "translate.systemPrompt") ?? ""
        maxContextChars = d.object(forKey: "translate.maxChars") as? Int ?? 6000
    }

    var systemPromptBase: String {
        let custom = customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? PromptBuilder.defaultSystemPrompt : custom
    }

    struct Output {
        var translations: [Int: String]
        var warnings: [String]
        var rawModelOutput: String
        var usedEngine: TranslationTask.EngineChoice
    }

    /// 执行翻译
    func translate(lines: [OCRLine],
                    target: Language,
                    context: AppContext?,
                    engine: TranslationTask.EngineChoice,
                    apiConfigID: UUID?,
                    referenceLines: [String] = [],
                    localModelID: String? = nil) async throws -> Output {
        guard !lines.isEmpty else {
            return Output(translations: [:], warnings: [], rawModelOutput: "", usedEngine: engine)
        }

        let selection: ModelSelection = engine == .local ? .local(modelID: localModelID) : .api(configID: apiConfigID)
        let includeContext = shouldIncludeContext(for: selection)

        // 在 MainActor 上采集上下文快照
        let promptContext = PromptContext.make(from: context,
                                               useGlossary: AppContextDetector.shared.useGlossary)
        let system = PromptBuilder.buildSystemPrompt(base: systemPromptBase, target: target,
                                                     promptContext: promptContext,
                                                     includeContext: includeContext)
        let budget = max(1, maxContextChars)
        if engine == .api && lines.contains(where: { $0.text.count > budget }) {
            throw NSError(domain: "Translation", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "单段原文超过 API 每次发送的上限（\(budget) 字）。请分段翻译，或在「设置 → API」调整上限。"
            ])
        }

        // Live frames use sparse, long-lived IDs. Give the model a contiguous set for
        // each request and map it back only after validating the entire response.
        var rawResponses: [String] = []
        func infer(_ batch: [OCRLine]) async throws -> TranslationParser.ParseResult {
            try Task.checkCancellation()
            var numbered = batch
            for index in numbered.indices { numbered[index].id = index + 1 }
            let user = PromptBuilder.buildUserMessage(lines: numbered, target: target,
                promptContext: promptContext, includeContext: includeContext,
                referenceLines: includeContext ? referenceLines : [])
            let raw = try await inferText(system: system, user: user, selection: selection, useTranslationPrompt: true)
            rawResponses.append(raw)
            let original = Dictionary(uniqueKeysWithValues: numbered.map { ($0.id, $0.text) })
            return TranslationParser.parse(raw, expectedIDs: numbered.map(\.id), sourceTexts: original)
        }

        var warnings: [String] = []
        var translations: [Int: String] = [:]
        // A full page can exceed the local context even when the API character
        // limit allows it. Leave room for the prompt and completion on each call.
        var batchLimit = budget
        if engine == .local && lines.contains(where: OCRLineGrouper.isParagraph) {
            let llm = LocalLLMService.shared
            batchLimit = min(budget, max(256, llm.contextLength / 3), max(256, llm.maxTokens))
        }
        for batch in Self.batches(lines, characterLimit: batchLimit) {
            let parsed = try await infer(batch)
            if parsed.missingIDs.isEmpty {
                for (index, line) in batch.enumerated() {
                    translations[line.id] = parsed.translations[index + 1]
                }
                warnings += parsed.warnings
                continue
            }

            // A merged line can shift even the IDs present in a partial answer.
            for line in batch {
                AppPaths.log("translation retry individual id=\(line.id)")
                let retry = try await infer([line])
                guard let translated = retry.translations[1] else {
                    throw NSError(domain: "Translation", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "模型未返回第 \(line.id) 段译文，单独重试后仍失败。请重试。"
                    ])
                }
                translations[line.id] = translated
            }
        }
        return Output(translations: translations, warnings: warnings,
                      rawModelOutput: rawResponses.joined(separator: "\n"), usedEngine: engine)
    }

    static func batches(_ lines: [OCRLine], characterLimit: Int) -> [[OCRLine]] {
        var batches: [[OCRLine]] = []
        var batch: [OCRLine] = []
        var used = 0
        for line in lines {
            let length = line.text.count
            if !batch.isEmpty && (used + length > characterLimit || batch.count >= 24) {
                batches.append(batch)
                batch = []
                used = 0
            }
            batch.append(line)
            used += length
        }
        if !batch.isEmpty { batches.append(batch) }
        return batches
    }

    func shouldIncludeContext(for selection: ModelSelection) -> Bool {
        selection.engine == .local || AppContextDetector.shared.sendContextToAPI
    }

    func answer(system: String, user: String, selection: ModelSelection) async throws -> String {
        try await inferText(system: system, user: user, selection: selection, useTranslationPrompt: false)
    }

    private func inferText(system: String, user: String, selection: ModelSelection,
                           useTranslationPrompt: Bool) async throws -> String {
        try Task.checkCancellation()
        let text: String
        switch selection {
        case .local(let modelID):
            text = try await LocalLLMService.shared.generate(system: system, user: user, modelID: modelID)
        case .api(let configID):
            let store = APIConfigStore.shared
            let config = configID.map { store.config(id: $0) } ?? store.defaultConfig
            guard let config else {
                throw NSError(domain: "Translation", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "未找到所选 API。请在「设置 → API」中添加配置。"
                ])
            }
            let prompt = config.customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let sys = useTranslationPrompt && !prompt.isEmpty ? prompt + "\n\n" + system : system
            text = try await api.translate(
                APITranslator.Request(system: sys, user: user,
                                      temperature: config.temperature, maxTokens: config.maxTokens), config: config)
        }
        try Task.checkCancellation()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw APITranslator.APIError.empty }
        return text
    }

    /// 测试 API 连接
    func testAPI(config: APIConfig, apiKey: String?) async -> Result<String, Error> {
        await api.test(config: config, apiKey: apiKey)
    }

    func listAPIModels(config: APIConfig, apiKey: String?) async -> [String] {
        await api.listModels(config: config, apiKey: apiKey)
    }
}
