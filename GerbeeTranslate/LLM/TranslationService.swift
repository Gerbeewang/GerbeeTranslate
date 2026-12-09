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
            helperIdleChanged?(idleTimeout)
        }
    }
    var helperIdleChanged: ((Double) -> Void)?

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
    func generate(system: String, user: String) async throws -> String {
        guard let model = LLMModelRegistry.shared.selectedModel else {
            throw NSError(domain: "LocalLLM", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "尚未选择本地模型。请在「设置 → 本地 LLM」中下载或导入 GGUF 模型。"
            ])
        }
        let loadResp = try await helper.ensureRunning(loadRequest: [
            "cmd": "load",
            "model": model.path,
            "n_ctx": contextLength,
            "n_gpu_layers": gpuLayers,
        ])
        if let b = loadResp.backend, !b.isEmpty { backendDescription = b }

        let resp = try await helper.request([
            "cmd": "generate",
            "system": system,
            "user": user,
            "n_predict": maxTokens,
            "temperature": temperature,
            "top_p": topP,
            "top_k": topK,
            "disable_thinking": true,
        ], timeout: 300)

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
                    apiConfigID: UUID?) async throws -> Output {
        guard !lines.isEmpty else {
            return Output(translations: [:], warnings: [], rawModelOutput: "", usedEngine: engine)
        }

        // 是否发送上下文：本地模型始终发送；API 由用户设置决定
        let includeContext: Bool
        switch engine {
        case .local: includeContext = true
        case .api: includeContext = AppContextDetector.shared.sendContextToAPI
        }

        // 在 MainActor 上采集上下文快照
        let promptContext = PromptContext.make(from: context,
                                               useGlossary: AppContextDetector.shared.useGlossary)
        let system = PromptBuilder.buildSystemPrompt(base: systemPromptBase, target: target,
                                                     promptContext: promptContext,
                                                     includeContext: includeContext)
        func infer(_ batch: [OCRLine]) async throws -> String {
            let user = PromptBuilder.buildUserMessage(lines: batch, target: target,
                promptContext: promptContext, includeContext: includeContext,
                maxContextChars: max(maxContextChars, batch.reduce(0) { $0 + $1.text.count }))
            switch engine {
            case .local:
                return try await LocalLLMService.shared.generate(system: system, user: user)
            case .api:
                guard let cfg = apiConfigID.flatMap({ APIConfigStore.shared.config(id: $0) })
                    ?? APIConfigStore.shared.defaultConfig else {
                    throw NSError(domain: "Translation", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "尚未配置 API。请在「设置 → API」中添加配置。"
                    ])
                }
                let prompt = cfg.customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                let sys = prompt.isEmpty ? system : (prompt + "\n\n" + system)
                return try await api.translate(
                    APITranslator.Request(system: sys, user: user,
                        temperature: cfg.temperature, maxTokens: cfg.maxTokens), config: cfg)
            }
        }
        let raw = try await infer(lines)

        let parsed = TranslationParser.parse(raw, expectedIDs: lines.map(\.id))
        var warnings = parsed.warnings
        var translations = parsed.translations
        // 缺失 ID 往往意味着模型合并了行，已有 ID 也可能对应错误的原文。
        // 此时整批逐行重新推理，保持一条输入、一条输出，不使用原文占位。
        if !parsed.missingIDs.isEmpty { translations.removeAll() }
        for line in lines where translations[line.id] == nil {
            AppPaths.log("translation retry individual id=\(line.id)")
            let retryRaw = try await infer([line])
            let retry = TranslationParser.parse(retryRaw, expectedIDs: [line.id])
            guard let translated = retry.translations[line.id] else {
                throw NSError(domain: "Translation", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "模型未返回第 \(line.id) 段译文，单独重试后仍失败。请重试。"
                ])
            }
            translations[line.id] = translated
        }
        if !parsed.missingIDs.isEmpty {
            warnings.removeAll { $0.hasPrefix("缺少 ") }
            AppPaths.log("translation recovered ids=\(parsed.missingIDs)")
        }
        return Output(translations: translations, warnings: warnings,
                      rawModelOutput: raw, usedEngine: engine)
    }

    /// 测试 API 连接
    func testAPI(config: APIConfig, apiKey: String?) async -> Result<String, Error> {
        await api.test(config: config, apiKey: apiKey)
    }

    func listAPIModels(config: APIConfig, apiKey: String?) async -> [String] {
        await api.listModels(config: config, apiKey: apiKey)
    }
}
