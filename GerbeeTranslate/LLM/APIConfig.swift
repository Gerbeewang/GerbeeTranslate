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
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    // Rendering the settings list should not decrypt the secret or prompt for access.
    static func contains(_ key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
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
    /// 是否支持视觉识图（单次截图时跳过本地 OCR 识别，仅用系统 Vision 定位文字框并将图片直传多模态 API）
    var supportsVision: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, baseURL, modelID, customPrompt, temperature, maxTokens, isDefault, supportsVision
    }

    init(id: UUID = UUID(), name: String, baseURL: String, modelID: String,
         customPrompt: String = "", temperature: Double = 0.2, maxTokens: Int = 2048,
         isDefault: Bool = false, supportsVision: Bool = false) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.modelID = modelID
        self.customPrompt = customPrompt
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.isDefault = isDefault
        self.supportsVision = supportsVision
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        baseURL = try c.decode(String.self, forKey: .baseURL)
        modelID = try c.decode(String.self, forKey: .modelID)
        customPrompt = try c.decodeIfPresent(String.self, forKey: .customPrompt) ?? ""
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? 0.2
        maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens) ?? 2048
        isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        supportsVision = try c.decodeIfPresent(Bool.self, forKey: .supportsVision) ?? false
    }

    /// Keychain 中的键名
    var keychainKey: String { "apikey.\(id.uuidString)" }

    var apiKey: String? { Keychain.get(keychainKey) }
    var hasAPIKey: Bool { Keychain.contains(keychainKey) }

    /// 补全后的完整端点
    var endpoint: URL? { url(for: "/chat/completions") }
    var modelsEndpoint: URL? { url(for: "/models") }

    private func url(for path: String) -> URL? {
        guard var components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil else {
            return nil
        }
        while components.path.hasSuffix("/") { components.path.removeLast() }
        if components.path.hasSuffix("/chat/completions") {
            components.path.removeLast("/chat/completions".count)
        }
        components.path += path
        return components.url
    }
}

/// API 配置管理
@MainActor
final class APIConfigStore: ObservableObject {
    static let shared = APIConfigStore()

    @Published private(set) var configs: [APIConfig] = []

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

    private func save(_ updated: [APIConfig], key: String? = nil, for config: APIConfig? = nil) throws {
        AppPaths.ensureDirectories()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let url = AppPaths.config.appendingPathComponent("api_configs.json")
        try encoder.encode(updated).write(to: url, options: .atomic)
        if let config, let key, !key.isEmpty, !Keychain.set(key, for: config.keychainKey) {
            try encoder.encode(configs).write(to: url, options: .atomic)
            throw NSError(domain: "APIConfig", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "无法将 API Key 保存到钥匙串，请检查钥匙串访问权限。"
            ])
        }
        configs = updated
    }

    func store(_ config: APIConfig, apiKey: String) throws {
        var updated = configs
        if let index = updated.firstIndex(where: { $0.id == config.id }) {
            updated[index] = config
        } else {
            updated.append(config)
        }
        if config.isDefault {
            for index in updated.indices { updated[index].isDefault = updated[index].id == config.id }
        } else if !updated.contains(where: \.isDefault) {
            updated[0].isDefault = true
        }
        try save(updated, key: apiKey, for: config)
    }

    func delete(_ config: APIConfig) throws {
        var updated = configs.filter { $0.id != config.id }
        if !updated.isEmpty && !updated.contains(where: \.isDefault) {
            updated[0].isDefault = true
        }
        try save(updated)
        Keychain.delete(config.keychainKey)
    }

    func setDefault(_ config: APIConfig) throws {
        guard var selected = self.config(id: config.id) else { return }
        selected.isDefault = true
        try store(selected, apiKey: "")
    }
}
