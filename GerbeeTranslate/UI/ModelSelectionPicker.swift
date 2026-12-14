import SwiftUI

/// Per-task routing. A temporary choice does not change the application's defaults.
enum ModelSelection: Hashable {
    case local(modelID: String?)
    case api(configID: UUID?)

    var engine: TranslationTask.EngineChoice {
        switch self {
        case .local: return .local
        case .api: return .api
        }
    }

    var localModelID: String? {
        if case .local(let id) = self { return id }
        return nil
    }

    var apiConfigID: UUID? {
        if case .api(let id) = self { return id }
        return nil
    }

    @MainActor static func current() -> Self {
        switch ToolbarPreferences.shared.engine {
        case .local: return .local(modelID: LLMModelRegistry.shared.selectedModel?.id)
        case .api: return .api(configID: APIConfigStore.shared.defaultConfig?.id)
        }
    }
}

private extension InstalledLLMModel {
    var pickerTitle: String {
        guard !quantization.isEmpty, !name.localizedCaseInsensitiveContains(quantization) else { return name }
        return "\(name) · \(quantization)"
    }
}

struct ModelSelectionPicker: View {
    @Binding var selection: ModelSelection
    var accessibilityTitle = "翻译模型"
    @ObservedObject private var local = LLMModelRegistry.shared
    @ObservedObject private var api = APIConfigStore.shared

    private var label: String {
        switch selection {
        case .local(let id):
            let model = id.flatMap { id in local.models.first { $0.id == id } } ?? (id == nil ? local.selectedModel : nil)
            return model?.pickerTitle ?? "本地模型"
        case .api(let id):
            return (id.flatMap { api.config(id: $0) } ?? (id == nil ? api.defaultConfig : nil))?.name ?? "API 模型"
        }
    }

    var body: some View {
        Menu {
            Section("本地模型") {
                ForEach(local.models.filter(\.exists)) { model in
                    option(model.pickerTitle, .local(modelID: model.id))
                }
                if !local.models.contains(where: \.exists) { Text("请在设置中导入本地模型") }
            }
            Section("API 模型") {
                ForEach(api.configs) { config in
                    option(config.name, .api(configID: config.id))
                }
                if api.configs.isEmpty { Text("请在设置中添加 API 配置") }
            }
        } label: {
            Label(label, systemImage: selection.engine == .local ? "cpu" : "network")
                .lineLimit(1)
        }
        .accessibilityLabel("\(accessibilityTitle)：\(label)")
    }

    private func option(_ name: String, _ option: ModelSelection) -> some View {
        Button { selection = option } label: {
            if selection == option { Label(name, systemImage: "checkmark") }
            else { Text(name) }
        }
    }
}
