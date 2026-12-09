import Foundation

/// 已安装的 GGUF 模型
struct InstalledLLMModel: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var path: String
    var sizeBytes: Int64
    var quantization: String
    var parameterCount: String
    var contextLength: Int
    var source: String
    var installedAt: Date
    var sha256: String

    var exists: Bool { FileManager.default.fileExists(atPath: path) }
}

/// GGUF 模型注册表
@MainActor
final class LLMModelRegistry: ObservableObject {
    static let shared = LLMModelRegistry()

    @Published private(set) var models: [InstalledLLMModel] = []
    @Published var selectedModelID: String {
        didSet { UserDefaults.standard.set(selectedModelID, forKey: "llm.selectedModelID") }
    }

    private init() {
        selectedModelID = UserDefaults.standard.string(forKey: "llm.selectedModelID") ?? ""
        load()
        // didSet 在 init 期间不触发，显式持久化 load() 自动选中的模型
        UserDefaults.standard.set(selectedModelID, forKey: "llm.selectedModelID")
        AppPaths.log("LLM registry: \(models.count) model(s), selected='\(selectedModelID)'")
    }

    var selectedModel: InstalledLLMModel? {
        models.first { $0.id == selectedModelID && $0.exists }
    }

    func load() {
        let fm = FileManager.default
        // 与 save() 保持一致：installedAt 以 ISO8601 字符串存储
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: AppPaths.llmRegistry),
           let decoded = try? decoder.decode([InstalledLLMModel].self, from: data) {
            models = decoded.filter { fm.fileExists(atPath: $0.path) }
        } else {
            models = []
        }
        scanDisk()
        if !models.contains(where: { $0.id == selectedModelID && $0.exists }) {
            selectedModelID = models.first?.id ?? ""
        }
    }

    private func save() {
        AppPaths.ensureDirectories()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(models) { try? data.write(to: AppPaths.llmRegistry) }
    }

    /// 递归扫描 LLMModels 目录，自动登记所有 .gguf 文件
    func scanDisk() {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: AppPaths.llmModels,
                                            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                            options: [.skipsHiddenFiles]) else { return }
        var found: [String] = []
        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "gguf" else { continue }
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            // 跳过 mmproj（视觉投影）与 mtp（多 token 预测）辅助文件
            let n = url.lastPathComponent.lowercased()
            if n.hasPrefix("mmproj") || n.hasPrefix("mtp-") { continue }
            found.append(url.path)
        }
        var changed = false
        for path in found {
            if models.contains(where: { $0.path == path }) { continue }
            if let m = Self.inspect(gguf: URL(fileURLWithPath: path)) {
                models.append(m)
                changed = true
            }
        }
        // 移除已不存在的记录
        let before = models.count
        models.removeAll { !fm.fileExists(atPath: $0.path) }
        if changed || models.count != before {
            models.sort { $0.name < $1.name }
            save()
        }
    }

    /// 解析 GGUF 元数据（文件名推断 + GGUF 头部读取）
    static func inspect(gguf url: URL) -> InstalledLLMModel? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64 else { return nil }
        let filename = url.lastPathComponent
        let meta = GGUFReader.read(url: url)
        let name = meta?.name ?? filename.replacingOccurrences(of: ".gguf", with: "")
        let quant = meta?.quantization ?? inferQuantization(filename)
        let params = meta?.parameterCount ?? inferParams(name)
        return InstalledLLMModel(
            id: url.path,
            name: name,
            path: url.path,
            sizeBytes: size,
            quantization: quant,
            parameterCount: params,
            contextLength: meta?.contextLength ?? 4096,
            source: "本地文件",
            installedAt: (attrs[.creationDate] as? Date) ?? Date(),
            sha256: ""
        )
    }

    static func inferQuantization(_ filename: String) -> String {
        let upper = filename.uppercased()
        for q in ["IQ1_S", "IQ1_M", "IQ2_XXS", "IQ2_XS", "IQ2_M", "IQ3_XXS", "IQ3_XS", "IQ3_M", "IQ4_NL", "IQ4_XS",
                  "Q2_K", "Q3_K_S", "Q3_K_M", "Q3_K_L", "Q4_0", "Q4_1", "Q4_K_S", "Q4_K_M",
                  "Q5_0", "Q5_1", "Q5_K_S", "Q5_K_M", "Q6_K", "Q8_0",
                  "BF16", "F16", "F32"] {
            if upper.contains(q) { return q }
        }
        return "未知"
    }

    static func inferParams(_ name: String) -> String {
        let lower = name.lowercased()
        for p in ["0.5b", "1b", "1.5b", "2b", "3b", "4b", "7b", "8b", "9b", "12b", "14b", "20b", "27b", "32b", "70b"] {
            if lower.contains(p) { return p.uppercased() }
        }
        return "未知"
    }

    func register(_ model: InstalledLLMModel) {
        models.removeAll { $0.path == model.path }
        models.append(model)
        models.sort { $0.name < $1.name }
        save()
    }

    func delete(_ model: InstalledLLMModel) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: model.path) {
            try fm.removeItem(atPath: model.path)
        }
        models.removeAll { $0.id == model.id }
        if selectedModelID == model.id {
            selectedModelID = models.first?.id ?? ""
        }
        save()
    }

    /// 导入 GGUF 文件（复制到 LLMModels）
    func importModel(from url: URL) throws -> InstalledLLMModel {
        let fm = FileManager.default
        guard url.pathExtension.lowercased() == "gguf" else {
            throw NSError(domain: "LLMModelRegistry", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "只支持 .gguf 格式的模型文件"
            ])
        }
        var destDir = AppPaths.llmModels
        let folder = url.deletingLastPathComponent().lastPathComponent
        if folder != "LLMModels" && !folder.isEmpty && folder != "Custom" {
            destDir = AppPaths.llmModels.appendingPathComponent(folder, isDirectory: true)
        } else {
            destDir = AppPaths.llmModels.appendingPathComponent("Custom", isDirectory: true)
        }
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let dest = destDir.appendingPathComponent(url.lastPathComponent)
        if fm.fileExists(atPath: dest.path) {
            throw NSError(domain: "LLMModelRegistry", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "同名模型文件已存在：\(url.lastPathComponent)"
            ])
        }
        try fm.copyItem(at: url, to: dest)
        guard let m = Self.inspect(gguf: dest) else {
            throw NSError(domain: "LLMModelRegistry", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "无法读取 GGUF 模型信息"
            ])
        }
        register(m)
        return m
    }
}

/// 读取 GGUF 文件头部的元数据
enum GGUFReader {
    struct Meta {
        var name: String?
        var quantization: String?
        var parameterCount: String?
        var contextLength: Int?
    }

    static func read(url: URL) -> Meta? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4), magic == Data("GGUF".utf8) else { return nil }
        guard let _ = try? handle.read(upToCount: 4) else { return nil }  // version
        guard let t = try? handle.read(upToCount: 8), let tensorCount = u64(t) else { return nil }
        _ = tensorCount
        guard let k = try? handle.read(upToCount: 8), let kvCount = u64(k) else { return nil }

        var meta = Meta()
        for _ in 0..<min(kvCount, 64) {
            guard let kn = try? handle.read(upToCount: 8), let keyLen = u64(kn), keyLen < 1024 else { break }
            guard let keyData = try? handle.read(upToCount: Int(keyLen)),
                  let key = String(data: keyData, encoding: .utf8) else { break }
            guard let td = try? handle.read(upToCount: 4), let type = u32(td) else { break }
            switch type {
            case 0, 1, 7: _ = try? handle.read(upToCount: 1)           // int8/uint8/bool
            case 2, 3: _ = try? handle.read(upToCount: 2)               // int16/uint16
            case 4, 5, 6: _ = try? handle.read(upToCount: 4)            // int32/uint32/float
            case 10, 11, 12: _ = try? handle.read(upToCount: 8)         // uint64/int64/float64
            case 8:                                                      // string
                guard let sl = try? handle.read(upToCount: 8), let len = u64(sl), len < 1 << 20 else { return meta }
                guard let sd = try? handle.read(upToCount: Int(len)) else { return meta }
                let s = String(data: sd, encoding: .utf8)
                if key == "general.name" { meta.name = s }
            case 9:                                                      // array：跳过
                guard let et = try? handle.read(upToCount: 4), let elemType = u32(et),
                      let cl = try? handle.read(upToCount: 8), let count = u64(cl) else { return meta }
                if elemType == 8 {
                    for _ in 0..<min(count, 1000) {
                        guard let sl = try? handle.read(upToCount: 8), let len = u64(sl), len < 1 << 20 else { return meta }
                        _ = try? handle.read(upToCount: Int(len))
                    }
                } else {
                    let sz = [0:1, 1:1, 2:2, 3:2, 4:4, 5:4, 6:4, 7:1, 10:8, 11:8, 12:8][Int(elemType)] ?? 4
                    _ = try? handle.read(upToCount: Int(count) * sz)
                }
            default: return meta
            }
        }
        return meta
    }

    private static func u64(_ d: Data) -> UInt64? {
        guard d.count == 8 else { return nil }
        return d.withUnsafeBytes { $0.load(as: UInt64.self) }
    }
    private static func u32(_ d: Data) -> UInt32? {
        guard d.count == 4 else { return nil }
        return d.withUnsafeBytes { $0.load(as: UInt32.self) }
    }
}
