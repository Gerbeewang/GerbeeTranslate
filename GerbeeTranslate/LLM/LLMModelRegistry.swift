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

    var exists: Bool {
        let url = URL(fileURLWithPath: path)
        let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return info?.isRegularFile == true && info?.fileSize == Int(sizeBytes)
    }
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

    func isInstalled(_ catalog: CatalogModel) -> Bool {
        guard let file = catalog.files.first(where: { $0.role == .gguf }) else { return false }
        // 允许使用同名的旧版或自定义量化，但不因此隐藏当前目录版本的下载入口。
        return models.contains {
            $0.sizeBytes == file.size && URL(fileURLWithPath: $0.path).lastPathComponent == file.filename && $0.exists
        }
    }

    private func autoSelectIfNeeded() {
        if selectedModel == nil {
            selectedModelID = models.first(where: \.exists)?.id ?? ""
        }
    }

    func load() {
        // 与 save() 保持一致：installedAt 以 ISO8601 字符串存储
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: AppPaths.llmRegistry),
           let decoded = try? decoder.decode([InstalledLLMModel].self, from: data) {
            // 旧版注册表的训练上下文固定为 4096。按实际文件头刷新，保留原有 ID 和来源。
            models = decoded.compactMap { stored in
                guard let current = Self.inspect(gguf: URL(fileURLWithPath: stored.path)) else { return nil }
                var model = stored
                model.contextLength = current.contextLength
                model.parameterCount = current.parameterCount
                model.sizeBytes = current.sizeBytes
                return model
            }
        } else {
            models = []
        }
        scanDisk()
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
        defer { autoSelectIfNeeded() }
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
        // 同一路径下的文件可能已被修复下载替换，先清除陈旧记录再重新解析。
        let before = models.count
        models.removeAll { !$0.exists }
        var changed = models.count != before
        for path in found {
            if models.contains(where: { $0.path == path }) { continue }
            if let m = Self.inspect(gguf: URL(fileURLWithPath: path)) {
                models.append(m)
                changed = true
            }
        }
        if changed {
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
        guard let meta = GGUFReader.read(url: url) else { return nil }
        let name = meta.name ?? filename.replacingOccurrences(of: ".gguf", with: "")
        let quant = meta.quantization ?? inferQuantization(filename)
        let params = meta.parameterCount ?? inferParams(name)
        return InstalledLLMModel(
            id: url.path,
            name: name,
            path: url.path,
            sizeBytes: size,
            quantization: quant,
            parameterCount: params,
            contextLength: meta.contextLength ?? 4096,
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
        if let range = lower.range(of: #"[0-9]+(?:\.[0-9]+)?b\b"#, options: .regularExpression) {
            return lower[range].uppercased()
        }
        return "未知"
    }

    func register(_ model: InstalledLLMModel) {
        models.removeAll { $0.path == model.path }
        models.append(model)
        models.sort { $0.name < $1.name }
        autoSelectIfNeeded()
        save()
    }

    func delete(_ model: InstalledLLMModel) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: model.path) {
            try fm.removeItem(atPath: model.path)
        }
        models.removeAll { $0.id == model.id }
        autoSelectIfNeeded()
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
            try? fm.removeItem(at: dest)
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
        // 只触及文件头和张量目录的页，不加载数 GB 的权重或构造完整词表。
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        return try? data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var reader = Reader(bytes: bytes)
            return try reader.readHeader()
        }
    }

    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var index = 0
        let invalid = CocoaError(.fileReadCorruptFile)

        mutating func skip(_ count: Int) throws {
            guard count <= bytes.count - index else { throw invalid }
            index += count
        }

        mutating func number<T: FixedWidthInteger>(_ type: T.Type) throws -> Int {
            let start = index
            try skip(MemoryLayout<T>.size)
            let value = bytes.loadUnaligned(fromByteOffset: start, as: type)
            guard let result = Int(exactly: T(littleEndian: value)) else { throw invalid }
            return result
        }

        mutating func string() throws -> String {
            let length = try number(UInt64.self)
            guard length <= 1 << 20 else { throw invalid }
            let start = index
            try skip(length)
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }

        mutating func skipValues(type: Int, count: Int) throws {
            if type == 8 { // GGUF 字符串按字节数编码，包括词表中非 UTF-8 的词元。
                for _ in 0..<count {
                    let length = try number(UInt64.self)
                    try skip(length)
                }
            } else {
                let width: Int
                switch type {
                case 0, 1, 7: width = 1
                case 2, 3: width = 2
                case 4, 5, 6: width = 4
                case 10, 11, 12: width = 8
                default: throw invalid
                }
                guard count <= (bytes.count - index) / width else { throw invalid }
                try skip(count * width)
            }
        }

        mutating func readHeader() throws -> Meta {
            guard bytes.starts(with: "GGUF".utf8) else { throw invalid }
            try skip(4)
            guard try (2...3).contains(number(UInt32.self)) else { throw invalid }
            let tensorCount = try number(UInt64.self)
            let kvCount = try number(UInt64.self)
            guard tensorCount > 0 else { throw invalid }

            var meta = Meta()
            var alignment = 32
            for _ in 0..<kvCount {
                let key = try string()
                let type = try number(UInt32.self)
                switch type {
                case 4, 5:
                    let value = try number(UInt32.self)
                    if key.hasSuffix(".context_length") { meta.contextLength = value }
                    if key == "general.alignment" { alignment = value }
                case 8 where key == "general.name": meta.name = try string()
                case 8 where key == "general.size_label": meta.parameterCount = try string()
                case 9:
                    let elementType = try number(UInt32.self)
                    let count = try number(UInt64.self)
                    try skipValues(type: elementType, count: count)
                default: try skipValues(type: type, count: 1)
                }
            }

            // 元数据齐全不代表权重完整。偏移相对于对齐后的数据区，须校验到最后一个张量。
            var required = 0
            for _ in 0..<tensorCount {
                try skipValues(type: 8, count: 1)
                let dimensions = try number(UInt32.self)
                guard (1...4).contains(dimensions) else { throw invalid }
                var elements = 1
                for _ in 0..<dimensions {
                    let length = try number(UInt64.self)
                    guard length > 0, length <= Int.max / elements else { throw invalid }
                    elements *= length
                }
                let type = try number(UInt32.self)
                let offset = try number(UInt64.self)
                // F32、F16 和 BF16 按实际宽度检查。量化张量仅检查起始位置，下载另有 SHA256 校验。
                let width = type == 0 ? 4 : (type == 1 || type == 30 ? 2 : 0)
                let (length, overflow) = elements.multipliedReportingOverflow(by: width)
                guard !overflow, offset <= bytes.count - max(1, length) else { throw invalid }
                required = max(required, offset + max(1, length))
            }
            guard alignment > 0 else { throw invalid }
            try skip((alignment - index % alignment) % alignment)
            try skip(required)
            return meta
        }
    }
}
