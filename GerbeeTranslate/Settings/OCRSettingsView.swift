import SwiftUI
import UniformTypeIdentifiers

/// OCR 设置与模型管理中心
struct OCRSettingsView: View {
    @ObservedObject private var registry = OCRModelRegistry.shared
    @ObservedObject private var service = OCRService.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var showImporter = false
    @State private var importMessage: String?
    @State private var showImportError = false
    @State private var downloadingID: String?
    @State private var selectedCatalog: CatalogModel?
    @State private var showGreekNote = false

    var body: some View {
        Form {
            Section("OCR 引擎") {
                Picker("引擎", selection: $service.engine) {
                    ForEach(OCRService.Engine.allCases, id: \.self) { e in
                        Text(e.displayName).tag(e)
                    }
                }
                .pickerStyle(.segmented)

                LabeledContent("运行状态") {
                    Text(service.isReady ? "就绪" : "未运行（内存已释放）")
                        .foregroundStyle(service.isReady ? .green : .secondary)
                }
                if !service.backendDescription.isEmpty {
                    LabeledContent("实际推理后端") {
                        Text(service.backendDescription)
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
                Text("ONNX Runtime 优先使用 Core ML Execution Provider（Apple GPU / Neural Engine）；不支持的算子自动回退 CPU。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("当前使用模型") {
                if registry.usableModels.isEmpty {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("尚未安装可用的 OCR 模型。请在下方「推荐模型」中下载。")
                    }
                } else {
                    Picker("模型", selection: $registry.selectedModelID) {
                        ForEach(registry.usableModels) { m in
                            Text("\(m.name) · \(m.languages.prefix(3).joined(separator: "/"))").tag(m.id)
                        }
                    }
                    .onChange(of: registry.selectedModelID) { _, _ in
                        Task { await service.restart() }
                    }
                    if let model = registry.selectedModel {
                        LabeledContent("版本") { Text(model.version) }
                        LabeledContent("语言") { Text(model.languages.joined(separator: "、")) }
                        LabeledContent("大小") {
                            Text(ByteCountFormatter.string(fromByteCount: model.sizeBytes, countStyle: .file))
                        }
                        LabeledContent("类型") {
                            Text(model.kind == .full ? "完整模型（检测 + 识别）" : "识别扩展包")
                        }
                        Button("重启 OCR Runtime") {
                            Task { await service.restart() }
                        }
                    }
                }
            }

            Section("已安装模型") {
                if registry.models.isEmpty {
                    Text("没有已安装的模型")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(registry.models) { model in
                        InstalledOCRRow(model: model,
                                        isSelected: model.id == registry.selectedModelID) {
                            Task { await service.restart() }
                        } onDelete: {
                            deleteModel(model)
                        }
                    }
                }
            }

            Section("推荐模型与下载中心") {
                ForEach(OCRCatalog.models) { model in
                    CatalogOCRRow(model: model,
                                  isInstalled: registry.models.contains { $0.name == model.name },
                                  isDownloading: downloads.isDownloading(modelID: model.id)) {
                        download(model)
                    }
                }
                Button("查看未提供的模型说明") { showGreekNote.toggle() }
                if showGreekNote {
                    Text(OCRCatalog.greekUnavailableNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !downloads.tasks.isEmpty {
                Section("下载进度") {
                    ForEach(downloads.tasks) { task in
                        DownloadRow(task: task)
                    }
                    Button("清除已完成") { downloads.clearFinished() }
                }
            }

            Section("模型导入") {
                Button("导入模型文件夹或 .gtocr 包…") { showImporter = true }
                Text("支持拖入模型文件夹或 .gtocr 模型包。导入时会自动识别模型名称、版本、语言和类型，检查文件完整性，并建立注册记录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("注意：单个 .onnx 文件不是完整的 OCR 模型——缺少配套字典或检测模型时会明确提示缺失文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("模型保存位置") {
                LabeledContent("路径") {
                    Text(AppPaths.ocrModels.path)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
                Button("打开 OCR 模型文件夹") {
                    NSWorkspace.shared.open(AppPaths.ocrModels)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.folder, .data],
                      allowsMultipleSelection: false) { result in
            handleImport(result)
        }
        .alert("导入失败", isPresented: $showImportError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(importMessage ?? "")
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleDrop(providers)
            return true
        }
    }

    // MARK: - 操作

    private func download(_ model: CatalogModel) {
        guard !downloads.isDownloading(modelID: model.id) else { return }
        downloadingID = model.id
        Task {
            let dir = AppPaths.ocrModels.appendingPathComponent(model.name.replacingOccurrences(of: " ", with: "-"),
                                                                 isDirectory: true)
            let ok = await downloads.downloadOCR(model: model, to: dir)
            downloadingID = nil
            if ok {
                // 下载完成后自动从 inference.yml 提取字典并注册
                if let installed = try? OCRModelRegistry.inspect(directory: dir) {
                    registry.register(installed)
                    AppPaths.log("OCR model installed: \(installed.name)")
                }
                registry.scanDisk()
            }
        }
    }

    private func deleteModel(_ model: InstalledOCRModel) {
        do {
            try registry.delete(model)
            Task { await service.restart() }
        } catch {
            importMessage = error.localizedDescription
            showImportError = true
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            importURL(url)
        case .failure(let error):
            importMessage = error.localizedDescription
            showImportError = true
        }
    }

    private func importURL(_ url: URL) {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
        do {
            let model = try registry.importModel(from: url)
            // 导入成功后重启 OCR Runtime，新模型立即生效
            Task { await service.restart() }
            AppPaths.log("imported OCR model: \(model.name)")
        } catch {
            importMessage = error.localizedDescription
            showImportError = true
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) {
        guard let provider = providers.first else { return }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in importURL(url) }
        }
    }
}

/// 已安装模型行
struct InstalledOCRRow: View {
    let model: InstalledOCRModel
    let isSelected: Bool
    let onSelect: () -> Void
    let onDelete: () -> Void
    @State private var showDeleteConfirm = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(model.name).font(.system(size: 13, weight: .medium))
                    if isSelected {
                        Text("当前使用")
                            .font(.system(size: 10))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.15))
                            .cornerRadius(4)
                    }
                    if !model.isComplete {
                        Text("文件不完整")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                    }
                }
                Text(model.languages.joined(separator: "、"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(model.kind == .full ? "完整模型" : "识别扩展包")
                    Text(ByteCountFormatter.string(fromByteCount: model.sizeBytes, countStyle: .file))
                    if !model.license.isEmpty && model.license != "未知" {
                        Text(model.license)
                    }
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            }
            Spacer()
            if !isSelected && model.isComplete {
                Button("使用") {
                    OCRModelRegistry.shared.selectedModelID = model.id
                    onSelect()
                }
                .controlSize(.small)
            }
            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                Image(systemName: "trash")
            }
            .controlSize(.small)
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
        .confirmationDialog("确定删除「\(model.name)」？", isPresented: $showDeleteConfirm) {
            Button("删除模型文件", role: .destructive) { onDelete() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("模型文件会从磁盘上删除，无法恢复。")
        }
    }
}

/// 目录中的推荐模型行
struct CatalogOCRRow: View {
    let model: CatalogModel
    let isInstalled: Bool
    let isDownloading: Bool
    let onDownload: () -> Void

    var body: some View {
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
                    if model.kind == .ocrRecognizer {
                        Text("语言扩展包")
                            .font(.system(size: 10))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15))
                            .cornerRadius(4)
                    }
                }
                Text(model.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(model.languages.prefix(5).joined(separator: "、"))
                    Text(ByteCountFormatter.string(fromByteCount: model.totalBytes, countStyle: .file))
                    Text(model.license)
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            }
            Spacer()
            if isInstalled {
                Label("已安装", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            } else if isDownloading {
                ProgressView().controlSize(.small)
            } else {
                Button("下载") { onDownload() }
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

/// 下载进度行
struct DownloadRow: View {
    @ObservedObject var task: DownloadTask

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(task.fileLabel).font(.system(size: 12))
                Spacer()
                switch task.state {
                case .downloading:
                    Text("\(Int(task.progress * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                case .verifying:
                    Text("校验中…").font(.system(size: 11))
                case .completed:
                    Label("完成", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11)).foregroundStyle(.green)
                case .failed(let m):
                    Text(m).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2)
                case .cancelled:
                    Text("已取消").font(.system(size: 11)).foregroundStyle(.secondary)
                case .waiting:
                    Text("等待中").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            if task.state == .downloading {
                ProgressView(value: task.progress)
                HStack {
                    Text(ByteCountFormatter.string(fromByteCount: task.downloadedBytes, countStyle: .file))
                    Spacer()
                    if task.speed > 0 {
                        Text("\(ByteCountFormatter.string(fromByteCount: Int64(task.speed), countStyle: .file))/s")
                    }
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
