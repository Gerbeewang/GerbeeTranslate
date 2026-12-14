import SwiftUI

/// 本地 LLM 设置
struct LLMSettingsView: View {
    @ObservedObject private var registry = LLMModelRegistry.shared
    @ObservedObject private var service = LocalLLMService.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var showImporter = false
    @State private var errorMessage: String?
    @State private var showError = false
    @State private var pendingDeletion: InstalledLLMModel?

    var body: some View {
        Form {
            Section("当前模型") {
                if registry.models.isEmpty {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("尚未安装本地模型。请在下方下载，或导入 GGUF 文件。")
                    }
                } else {
                    Picker("模型", selection: $registry.selectedModelID) {
                        ForEach(registry.models) { m in
                            Text("\(m.name) · \(m.quantization)").tag(m.id)
                        }
                    }
                    .onChange(of: registry.selectedModelID) { _, _ in
                        service.restart()
                    }
                    if let model = registry.selectedModel {
                        LabeledContent("参数量") { Text(model.parameterCount) }
                        LabeledContent("量化") { Text(model.quantization) }
                        LabeledContent("大小") {
                            Text(ByteCountFormatter.string(fromByteCount: model.sizeBytes, countStyle: .file))
                        }
                        LabeledContent("训练上下文") { Text("\(model.contextLength) tokens") }
                    }
                }
                LabeledContent("运行状态") {
                    Text(service.stateDescription)
                        .foregroundStyle(service.isReady ? .green : .secondary)
                }
                if !service.backendDescription.isEmpty {
                    LabeledContent("实际推理后端") {
                        Text(service.backendDescription)
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
                if service.lastGenTokens > 0 {
                    LabeledContent("上次推理") {
                        Text("\(service.lastGenTokens) tokens · \(service.lastTotalMs)ms · 首字 \(service.lastTTFTms)ms")
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
            }

            Section("已安装模型") {
                if registry.models.isEmpty {
                    Text("没有已安装的模型").foregroundStyle(.secondary)
                } else {
                    ForEach(registry.models) { model in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.name).font(.system(size: 13, weight: .medium))
                                HStack(spacing: 8) {
                                    Text(model.parameterCount)
                                    Text(model.quantization)
                                    Text(ByteCountFormatter.string(fromByteCount: model.sizeBytes, countStyle: .file))
                                }
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                Text(model.path)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            if model.id != registry.selectedModelID {
                                Button("使用") {
                                    registry.selectedModelID = model.id
                                }
                                .controlSize(.small)
                            } else {
                                Text("当前使用")
                                    .font(.system(size: 10))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.15))
                                    .cornerRadius(4)
                            }
                            Button(role: .destructive) {
                                pendingDeletion = model
                            } label: {
                                Image(systemName: "trash")
                            }
                            .controlSize(.small)
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }

            Section("下载模型") {
                ForEach(LLMCatalog.models) { model in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(model.name).font(.system(size: 13, weight: .medium))
                                if model.recommended {
                                    Text("推荐")
                                        .font(.system(size: 10))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.green.opacity(0.15))
                                        .cornerRadius(4)
                                }
                            }
                            Text(model.summary)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text("\(ByteCountFormatter.string(fromByteCount: model.totalBytes, countStyle: .file)) · \(model.license)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if registry.isInstalled(model) {
                            Label("已安装", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.green)
                        } else if downloads.isDownloading(modelID: model.id) {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("下载") { download(model) }
                                .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Text("模型名称不写死：任何 llama.cpp 支持的 GGUF 模型都可以导入使用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !downloads.tasks.isEmpty {
                Section("下载进度") {
                    ForEach(downloads.tasks) { task in
                        DownloadRow(task: task)
                    }
                    Button("清除已完成") { downloads.clearFinished() }
                }
            }

            Section("导入模型") {
                Button("导入 GGUF 模型文件…") { showImporter = true }
                Text("支持在 Finder 中直接拖入 .gguf 文件。模型会被复制到 LLMModels 目录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("推理参数") {
                LabeledContent("上下文长度") {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(service.contextLength) },
                            set: { service.contextLength = Int($0) }
                        ), in: 1024...32768, step: 1024)
                        Text("\(service.contextLength)")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 56, alignment: .trailing)
                    }
                }
                LabeledContent("温度") {
                    HStack {
                        Slider(value: $service.temperature, in: 0...1, step: 0.05)
                        Text(String(format: "%.2f", service.temperature))
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                LabeledContent("Top P") {
                    HStack {
                        Slider(value: $service.topP, in: 0.1...1, step: 0.05)
                        Text(String(format: "%.2f", service.topP))
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                LabeledContent("Top K") {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(service.topK) },
                            set: { service.topK = Int($0) }
                        ), in: 1...100, step: 1)
                        Text("\(service.topK)")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                LabeledContent("最大输出 tokens") {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(service.maxTokens) },
                            set: { service.maxTokens = Int($0) }
                        ), in: 256...8192, step: 256)
                        Text("\(service.maxTokens)")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 56, alignment: .trailing)
                    }
                }
                LabeledContent("GPU 层数") {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(service.gpuLayers) },
                            set: { service.gpuLayers = Int($0) }
                        ), in: -1...100, step: 1)
                        Text(service.gpuLayers < 0 ? "全部" : "\(service.gpuLayers)")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                Text("不使用无意义的高上下文设置：建议 4096～8192，足够单次截图翻译。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("内存管理") {
                LabeledContent("自动释放内存时间") {
                    HStack {
                        Slider(value: $service.idleTimeout, in: 10...600, step: 10)
                        Text("\(Int(service.idleTimeout)) 秒")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 60, alignment: .trailing)
                    }
                }
                Text("翻译完成后，空闲超过该时间会自动退出推理进程，真正释放模型占用的统一内存与 Metal 资源。下次截图时自动重新启动并加载模型。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("立即释放内存") { service.releaseMemory() }
            }

            Section("模型保存位置") {
                LabeledContent("路径") {
                    Text(AppPaths.llmModels.path)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
                Button("打开模型文件夹") {
                    NSWorkspace.shared.open(AppPaths.llmModels)
                }
                Text("模型文件独立于应用程序：软件升级不会删除模型，删除应用也不会删除模型。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .confirmationDialog("删除模型文件？", isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { model in
            Button("删除模型文件", role: .destructive) { delete(model) }
            Button("取消", role: .cancel) {}
        } message: { model in
            Text("将从磁盘删除 \(URL(fileURLWithPath: model.path).lastPathComponent)，无法恢复。")
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { importURL(url) }
            case .failure(let error):
                errorMessage = error.localizedDescription
                showError = true
            }
        }
        .alert("操作失败", isPresented: $showError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in importURL(url) }
            }
            return true
        }
    }

    private func download(_ model: CatalogModel) {
        guard !downloads.isDownloading(modelID: model.id) else { return }
        Task {
            let dir = AppPaths.llmModels.appendingPathComponent(model.directoryName, isDirectory: true)
            guard await downloads.download(model: model, to: dir) else { return }
            registry.scanDisk()
            if !registry.isInstalled(model) {
                errorMessage = "无法读取下载的 GGUF 模型信息。"
                showError = true
                return
            }
            AppPaths.log("LLM model installed: \(model.name)")
        }
    }

    private func importURL(_ url: URL) {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
        do {
            let m = try registry.importModel(from: url)
            AppPaths.log("imported GGUF: \(m.name)")
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    private func delete(_ model: InstalledLLMModel) {
        do {
            try registry.delete(model)
            service.restart()
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }
}
