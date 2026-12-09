import Foundation
import Security

/// macOS Keychain 封装：API Key 只存 Keychain，不落明文文件。
enum Keychain {
    private static let service = "com.gerbee.GerbeeTranslate"

    static func set(_ value: String, for key: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    static func get(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// API 配置（Key 存 Keychain）
struct APIConfig: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var baseURL: String
    var modelID: String
    /// 自定义翻译提示词（空则使用全局默认）
    var customPrompt: String
    var temperature: Double
    var maxTokens: Int
    var isDefault: Bool

    init(id: UUID = UUID(), name: String, baseURL: String, modelID: String,
         customPrompt: String = "", temperature: Double = 0.2, maxTokens: Int = 2048,
         isDefault: Bool = false) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.modelID = modelID
        self.customPrompt = customPrompt
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.isDefault = isDefault
    }

    /// Keychain 中的键名
    var keychainKey: String { "apikey.\(id.uuidString)" }

    var apiKey: String? { Keychain.get(keychainKey) }
    var hasAPIKey: Bool { (apiKey ?? "").isEmpty == false }

    /// 补全后的完整端点
    var endpoint: URL? {
        var s = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/chat/completions") {
            return URL(string: s)
        }
        return URL(string: s + "/chat/completions")
    }
}

/// API 配置管理
@MainActor
final class APIConfigStore: ObservableObject {
    static let shared = APIConfigStore()

    @Published var configs: [APIConfig] = []

    private init() { load() }

    var defaultConfig: APIConfig? {
        configs.first(where: \.isDefault) ?? configs.first
    }

    func config(id: UUID) -> APIConfig? { configs.first { $0.id == id } }

    func load() {
        let url = AppPaths.config.appendingPathComponent("api_configs.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([APIConfig].self, from: data) else {
            configs = []
            return
        }
        configs = decoded
    }

    func save() {
        AppPaths.ensureDirectories()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(configs) {
            try? data.write(to: AppPaths.config.appendingPathComponent("api_configs.json"))
        }
    }

    func add(_ config: APIConfig, apiKey: String) {
        var c = config
        if configs.isEmpty { c.isDefault = true }
        if c.isDefault {
            for i in configs.indices { configs[i].isDefault = false }
        }
        configs.append(c)
        if !apiKey.isEmpty { _ = Keychain.set(apiKey, for: c.keychainKey) }
        save()
    }

    func update(_ config: APIConfig, apiKey: String?) {
        guard let i = configs.firstIndex(where: { $0.id == config.id }) else { return }
        var c = config
        if c.isDefault {
            for j in configs.indices { configs[j].isDefault = false }
        }
        configs[i] = c
        if let key = apiKey, !key.isEmpty {
            _ = Keychain.set(key, for: c.keychainKey)
        }
        save()
    }

    func delete(_ config: APIConfig) {
        configs.removeAll { $0.id == config.id }
        Keychain.delete(config.keychainKey)
        if !configs.contains(where: \.isDefault), let first = configs.first {
            configs[0].isDefault = true
            _ = first
        }
        save()
    }

    func setDefault(_ config: APIConfig) {
        for i in configs.indices { configs[i].isDefault = (configs[i].id == config.id) }
        save()
    }

    func setAPIKey(_ key: String, for config: APIConfig) {
        _ = Keychain.set(key, for: config.keychainKey)
        objectWillChange.send()
    }
}
