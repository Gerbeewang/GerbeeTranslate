import SwiftUI

/// API 设置
struct APISettingsView: View {
    @ObservedObject private var store = APIConfigStore.shared
    @ObservedObject private var toolbar = ToolbarPreferences.shared
    @ObservedObject private var detector = AppContextDetector.shared
    @ObservedObject private var coordinator = TranslationCoordinator.shared
    @State private var editing: APIConfig?
    @State private var testingID: UUID?
    @State private var testResult: [UUID: String] = [:]
    @State private var errorMessage: String?
    @State private var showError = false

    var body: some View {
        Form {
            Section("默认翻译引擎") {
                Picker("引擎", selection: $toolbar.engine) {
                    ForEach(TranslationTask.EngineChoice.allCases, id: \.self) { e in
                        Text(e.displayName).tag(e)
                    }
                }
                .pickerStyle(.segmented)
                Text("选择「本地模型」时不会启动 API 请求；选择「API 模型」时不会启动本地 LLM Runtime。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("API 配置") {
                if store.configs.isEmpty {
                    Text("还没有 API 配置。点击下方「添加配置」。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.configs) { config in
                        APIConfigRow(config: config,
                                     isTesting: testingID == config.id,
                                     testResult: testResult[config.id]) {
                            test(config)
                        } onEdit: {
                            editing = config
                        } onDelete: {
                            updateStore { try store.delete(config) }
                        } onSetDefault: {
                            updateStore { try store.setDefault(config) }
                        }
                    }
                }
                Button("添加配置…") {
                    editing = APIConfig(name: "OpenAI", baseURL: "https://api.openai.com/v1",
                                        modelID: "gpt-4o-mini")
                }
            }

            Section("翻译提示词") {
                TextEditor(text: $coordinator.customSystemPrompt)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(minHeight: 160)
                HStack {
                    Text("留空则使用内置提示词。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复默认") {
                        coordinator.customSystemPrompt = ""
                    }
                    .controlSize(.small)
                }
                Text("内置提示词要求模型：翻译成目标语言、保持原意、保留专业术语、不添加解释、不遗漏文字、不改变 ID 与顺序、返回严格 JSON。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("上下文与隐私") {
                Toggle("API 模式下发送应用上下文", isOn: $detector.sendContextToAPI)
                Text("开启后可附带应用名称、专业领域、窗口标题、相关术语和附近文字。未开启「视觉识图」的配置仅发送文字，不上传截图；开启「视觉识图」后，单次截图区域将附带编号标框直接发送给所选多模态 API 识别并翻译。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent("每次翻译原文字数上限") {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(coordinator.maxContextChars) },
                            set: { coordinator.maxContextChars = Int($0) }
                        ), in: 1000...20000, step: 500)
                        Text("\(coordinator.maxContextChars)")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 60, alignment: .trailing)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .sheet(item: $editing) { cfg in
            APIConfigEditor(config: cfg, isNew: !store.configs.contains(where: { $0.id == cfg.id })) { updated, key in
                try store.store(updated, apiKey: key)
                testResult[updated.id] = nil
                editing = nil
            } onCancel: {
                editing = nil
            }
            .frame(minWidth: 600, idealWidth: 600, minHeight: 440, idealHeight: 620)
        }
        .alert("操作失败", isPresented: $showError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func updateStore(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    private func test(_ config: APIConfig) {
        testingID = config.id
        testResult[config.id] = nil
        Task {
            let r = await coordinator.testAPI(config: config, apiKey: nil)
            switch r {
            case .success(let msg):
                testResult[config.id] = "✓ \(msg)"
            case .failure(let err):
                testResult[config.id] = "✗ \(err.localizedDescription)"
            }
            testingID = nil
        }
    }
}

/// API 配置行
struct APIConfigRow: View {
    let config: APIConfig
    let isTesting: Bool
    let testResult: String?
    let onTest: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onSetDefault: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(config.name).font(.system(size: 13, weight: .medium))
                if config.isDefault {
                    Text("默认")
                        .font(.system(size: 10))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15))
                        .cornerRadius(4)
                }
                if config.supportsVision {
                    Label("视觉识图", systemImage: "eye")
                        .font(.system(size: 10))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.15))
                        .foregroundStyle(.purple)
                        .cornerRadius(4)
                }
                if config.hasAPIKey {
                    Image(systemName: "key.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.green)
                } else {
                    Text("未配置 Key")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
                Spacer()
                if !config.isDefault {
                    Button("设为默认") { onSetDefault() }.controlSize(.small)
                }
                Button("测试连接") { onTest() }
                    .controlSize(.small)
                    .disabled(isTesting || !config.hasAPIKey)
                Button("编辑") { onEdit() }.controlSize(.small)
                Button(role: .destructive) { onDelete() } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
                .buttonStyle(.borderless)
            }
            HStack(spacing: 8) {
                Text(config.baseURL)
                Text("·")
                Text(config.modelID)
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)
            if isTesting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在测试连接…").font(.system(size: 11))
                }
            }
            if let r = testResult {
                Text(r)
                    .font(.system(size: 11))
                    .foregroundStyle(r.hasPrefix("✓") ? .green : .red)
            }
        }
        .padding(.vertical, 4)
    }
}

/// API 配置编辑器
struct APIConfigEditor: View {
    @State var config: APIConfig
    let isNew: Bool
    let onSave: (APIConfig, String) throws -> Void
    let onCancel: () -> Void

    @State private var apiKey: String = ""
    @State private var fetchingModels = false
    @State private var modelList: [String] = []
    @State private var errorText: String?

    private var needsNewKey: Bool {
        guard let saved = APIConfigStore.shared.config(id: config.id) else { return true }
        return saved.endpoint?.host != config.endpoint?.host || saved.endpoint?.scheme != config.endpoint?.scheme
            || saved.endpoint?.port != config.endpoint?.port || !saved.hasAPIKey
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "添加 API 配置" : "编辑 API 配置")
                .font(.headline)
                .padding()

            Divider()

            Form {
                Section("基本信息") {
                    TextField("API 名称", text: $config.name)
                    TextField("Base URL", text: $config.baseURL)
                        .font(.system(size: 12, design: .monospaced))
                    Text("示例：https://api.openai.com/v1 或其他 OpenAI 兼容接口")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("认证") {
                    SecureField("API Key", text: $apiKey)
                    Text("API Key 保存在 macOS Keychain 中，不会写入配置文件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("模型") {
                    HStack {
                        TextField("Model ID", text: $config.modelID)
                            .font(.system(size: 12, design: .monospaced))
                        Button {
                            fetchModels()
                        } label: {
                            if fetchingModels {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("获取列表")
                            }
                        }
                        .disabled(fetchingModels || config.modelsEndpoint == nil || (apiKey.isEmpty && needsNewKey))
                    }
                    if !modelList.isEmpty {
                        Picker("选择模型", selection: $config.modelID) {
                            ForEach(modelList, id: \.self) { m in
                                Text(m).tag(m)
                            }
                        }
                    }
                    Toggle("支持视觉识图（截图直传图片）", isOn: $config.supportsVision)
                    Text("开启后，单次截图翻译仅用系统 Apple Vision 定位文字框，直接将带编号标框的截图发送给多模态 API 识别并翻译，无需启动本地 ONNX OCR；需所选模型支持图片输入（如 GPT-4o、Gemini、Claude、Qwen-VL）。实时滚动翻译仍使用本地 OCR 增量缓存。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("参数") {
                    LabeledContent("温度") {
                        HStack {
                            Slider(value: $config.temperature, in: 0...1, step: 0.05)
                            Text(String(format: "%.2f", config.temperature))
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                    LabeledContent("最大 tokens") {
                        TextField("", value: $config.maxTokens, format: .number)
                            .frame(width: 100)
                    }
                    Toggle("设为默认 API", isOn: $config.isDefault)
                }

                Section("自定义翻译提示词") {
                    TextEditor(text: $config.customPrompt)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 80)
                    Text("留空则使用全局提示词。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let err = errorText {
                    Section {
                        Text(err).foregroundStyle(.red).font(.system(size: 11))
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    var c = config
                    c.name = c.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    c.modelID = c.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
                    c.baseURL = c.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    if c.name.isEmpty {
                        errorText = "请填写 API 名称"
                        return
                    }
                    if c.endpoint == nil {
                        errorText = "请输入包含 http 或 https 的有效 Base URL"
                        return
                    }
                    if c.modelID.isEmpty {
                        errorText = "请填写 Model ID"
                        return
                    }
                    guard c.maxTokens > 0 else {
                        errorText = "最大 tokens 必须大于 0"
                        return
                    }
                    guard !key.isEmpty || !needsNewKey else {
                        errorText = "新增配置或更换服务地址后，请填写对应的 API Key。"
                        return
                    }
                    do {
                        try onSave(c, key)
                    } catch {
                        errorText = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding()
        }
        // 尺寸由调用方（sheet 容器）给定，这里不写死，避免与外层约束冲突
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fetchModels() {
        fetchingModels = true
        errorText = nil
        Task {
            let list = await TranslationCoordinator.shared.listAPIModels(
                config: config, apiKey: apiKey.isEmpty ? nil : apiKey)
            modelList = list
            if list.isEmpty {
                errorText = "未能获取模型列表（该服务端可能不支持 /models 接口），请手动填写 Model ID。"
            }
            fetchingModels = false
        }
    }
}
