import Foundation

/// 已安装的 OCR 模型记录
struct InstalledOCRModel: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var version: String
    var languages: [String]
    var kind: Kind
    /// 模型目录（位于 OCRModels 下）
    var directory: String
    var detectorPath: String?
    var recognizerPath: String
    var dictionaryPath: String
    /// 预处理参数（从 inference.yml 读取）
    var detLimitSideLen: Int
    var detLimitType: String
    var recHeight: Int
    var recMaxWidth: Int
    var detThresh: Double
    var detBoxThresh: Double
    var detUnclipRatio: Double
    /// 仅识别器扩展包引用的检测模型 id
    var requiresDetector: String?
    var source: String
    var license: String
    var installedAt: Date
    var sizeBytes: Int64

    enum Kind: String, Codable {
        case full
        case recognizer
    }

    static func hasIncompleteDownload(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(".incomplete").path)
    }

    var hasIncompleteDownload: Bool {
        Self.hasIncompleteDownload(in: URL(fileURLWithPath: directory))
    }

    var isComplete: Bool {
        func hasContent(_ path: String) -> Bool {
            let url = URL(fileURLWithPath: path)
            let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            return info?.isRegularFile == true && (info?.fileSize ?? 0) > 0
        }
        return !hasIncompleteDownload && hasContent(recognizerPath) && hasContent(dictionaryPath)
            && (kind == .recognizer || detectorPath.map(hasContent) == true)
    }
}

/// OCR 模型注册表：负责磁盘扫描、导入校验、增删改查。
@MainActor
final class OCRModelRegistry: ObservableObject {
    static let shared = OCRModelRegistry()

    @Published private(set) var models: [InstalledOCRModel] = []
    @Published var selectedModelID: String {
        didSet { UserDefaults.standard.set(selectedModelID, forKey: "ocr.selectedModelID") }
    }

    private init() {
        selectedModelID = UserDefaults.standard.string(forKey: "ocr.selectedModelID") ?? ""
        load()
        // 注意：Swift 的 didSet 在 init 期间赋值时不会触发，
        // 因此 load() 里自动选中的模型不会写入 UserDefaults。
        // 这里显式持久化，确保下次启动与 OCRService 能拿到选中项。
        UserDefaults.standard.set(selectedModelID, forKey: "ocr.selectedModelID")
        AppPaths.log("OCR registry: \(models.count) model(s), selected='\(selectedModelID)'")
    }

    var selectedModel: InstalledOCRModel? {
        models.first { $0.id == selectedModelID && $0.isComplete && resolvedDetector(for: $0) != nil }
    }

    func isInstalled(_ catalog: CatalogModel) -> Bool {
        models.contains {
            ($0.id == catalog.directoryName || $0.id == catalog.id || $0.name == catalog.name)
                && $0.isComplete && ($0.kind == .full || catalog.kind == .ocrRecognizer)
        }
    }

    /// 当前可用的识别器列表（含引用了已安装检测模型的扩展包）
    var usableModels: [InstalledOCRModel] {
        models.filter { model in
            guard model.isComplete else { return false }
            if model.kind == .recognizer {
                return resolvedDetector(for: model) != nil
            }
            return true
        }
    }

    /// 为识别器扩展包解析可用的检测模型
    func resolvedDetector(for model: InstalledOCRModel) -> InstalledOCRModel? {
        guard model.kind == .recognizer else { return model }
        if let req = model.requiresDetector,
           let det = models.first(where: { $0.id == req && $0.kind == .full && $0.isComplete }) {
            return det
        }
        // 回退：任意已安装的完整模型
        return models.first { $0.kind == .full && $0.isComplete }
    }

    // MARK: - 持久化

    func load() {
        // 必须与 save() 的编码策略一致：注册表中的 installedAt 是 ISO8601 字符串，
        // 默认的 .deferredToDate 无法解析，会导致解码失败并跳过自动选中。
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: AppPaths.ocrRegistry),
              let decoded = try? decoder.decode([InstalledOCRModel].self, from: data) else {
            models = []
            scanDisk()
            return
        }
        models = decoded
        scanDisk()
    }

    /// 若当前选中的模型不可用，自动选中第一个完整可用的模型
    private func autoSelectIfNeeded() {
        let available = usableModels
        if !available.contains(where: { $0.id == selectedModelID }) {
            selectedModelID = available.first { $0.kind == .full }?.id ?? ""
        }
    }

    private func save() {
        AppPaths.ensureDirectories()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(models) {
            try? data.write(to: AppPaths.ocrRegistry)
        }
    }

    /// 扫描 OCRModels 目录，自动注册未登记的模型文件夹
    func scanDisk() {
        defer { autoSelectIfNeeded() }
        let fm = FileManager.default
        // 修复下载也会写入标记，已登记的旧记录不能绕过未完成检查。
        let before = models.count
        models.removeAll { $0.hasIncompleteDownload || !fm.fileExists(atPath: $0.directory) }
        guard let dirs = try? fm.contentsOfDirectory(at: AppPaths.ocrModels,
                                                    includingPropertiesForKeys: [.isDirectoryKey],
                                                    options: [.skipsHiddenFiles]) else { return }
        var changed = models.count != before
        for dir in dirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let id = dir.lastPathComponent
            if models.contains(where: { $0.id == id }) { continue }
            if let model = try? Self.inspect(directory: dir), model.isComplete {
                models.append(model)
                changed = true
            }
        }
        if changed {
            models.sort { $0.name < $1.name }
            save()
        }
    }

    // MARK: - 导入

    enum ImportError: LocalizedError {
        case notDirectory(String)
        case missingRecognizer
        case missingDictionary
        case missingDetector
        case alreadyExists(String)
        case copyFailed(String)
        case invalidPackage(String)

        var errorDescription: String? {
            switch self {
            case .notDirectory(let p): return "不是文件夹：\(p)"
            case .missingRecognizer: return "缺少识别模型文件（rec.onnx / *.onnx）"
            case .missingDictionary: return "缺少字典文件（dict.txt）"
            case .missingDetector: return "缺少检测模型文件（det.onnx）。单独的识别模型不是完整的 OCR 模型，请同时提供检测模型，或导入为语言扩展包。"
            case .alreadyExists(let n): return "同名模型已存在：\(n)"
            case .copyFailed(let m): return "复制失败：\(m)"
            case .invalidPackage(let m): return "模型包无效：\(m)"
            }
        }
    }

    private static func checkDownloadStatus(in directory: URL) throws {
        if InstalledOCRModel.hasIncompleteDownload(in: directory) {
            throw ImportError.invalidPackage("模型下载未完成，请先继续下载")
        }
    }

    /// 检查一个模型目录并生成记录（不复制）
    static func inspect(directory: URL) throws -> InstalledOCRModel {
        try checkDownloadStatus(in: directory)
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey],
                                                options: [.skipsHiddenFiles])) ?? []
        let onnx = files.filter { $0.pathExtension.lowercased() == "onnx" }
        guard !onnx.isEmpty else { throw ImportError.missingRecognizer }

        // 通过文件名或大小判断检测 / 识别模型
        var detector: URL?
        var recognizer: URL?
        for f in onnx {
            let n = f.lastPathComponent.lowercased()
            if n.contains("det") { detector = f }
            else if n.contains("rec") { recognizer = f }
        }
        if detector == nil && recognizer == nil {
            // 单个 ONNX：按大小推断（检测模型通常更小但更宽），默认当作识别器
            recognizer = onnx.max(by: { size($0) < size($1) })
            if onnx.count > 1 { detector = onnx.min(by: { size($0) < size($1) }) }
        }
        guard let rec = recognizer else { throw ImportError.missingRecognizer }

        // 字典：优先 dict.txt，其次从 inference.yml 提取
        var dict = files.first { $0.lastPathComponent.lowercased().contains("dict") && $0.pathExtension == "txt" }
        let configs = files.filter { ["yml", "yaml"].contains($0.pathExtension.lowercased()) }
        let recYml = configs.first { $0.lastPathComponent.lowercased().contains("rec") }
            ?? configs.first { $0.deletingPathExtension().lastPathComponent.lowercased() == "inference" }
            ?? configs.first { !$0.lastPathComponent.lowercased().contains("det") }
        if dict == nil, let recYml {
            dict = try extractDictionary(from: recYml, to: directory.appendingPathComponent("dict.txt"))
        }
        guard let dictionary = dict else { throw ImportError.missingDictionary }

        // 读取 manifest.json（若存在）
        var name = directory.lastPathComponent
        var version = "1.0"
        var languages: [String] = []
        var source = "本地导入"
        var license = "未知"
        var requiresDetector: String? = nil
        let manifestURL = directory.appendingPathComponent("manifest.json")
        if let data = try? Data(contentsOf: manifestURL),
           let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            name = m["name"] as? String ?? name
            version = m["version"] as? String ?? version
            languages = m["languages"] as? [String] ?? []
            source = m["source"] as? String ?? source
            license = m["license"] as? String ?? license
            requiresDetector = m["requires_detector"] as? String
        }

        // 预处理参数：优先从 det.yml 读取
        var detLimitSideLen = 736
        var detLimitType = "min"
        var detThresh = 0.2
        var detBoxThresh = 0.45
        var detUnclipRatio = 1.4
        var recHeight = 48
        var recMaxWidth = 320
        if let detYml = configs.first(where: { $0.lastPathComponent.lowercased().contains("det") }) ?? recYml {
            let params = parseInferenceYML(detYml)
            if let v = params["limit_side_len"], let side = Int(exactly: v), side > 0 { detLimitSideLen = side }
            if let v = params["limit_type_max"] { detLimitType = v > 0.5 ? "max" : "min" }
            if let v = params["thresh"] { detThresh = v }
            if let v = params["box_thresh"] { detBoxThresh = v }
            if let v = params["unclip_ratio"] { detUnclipRatio = v }
        }
        if let recYml {
            let params = parseInferenceYML(recYml)
            if let v = params["image_shape_h"], let height = Int(exactly: v), height > 0 { recHeight = height }
            if let v = params["image_shape_w"], let width = Int(exactly: v), width > 0 { recMaxWidth = width }
        }

        let kind: InstalledOCRModel.Kind = detector != nil ? .full : .recognizer

        var size: Int64 = 0
        for f in files {
            size += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }

        return InstalledOCRModel(
            id: directory.lastPathComponent,
            name: name,
            version: version,
            languages: languages,
            kind: kind,
            directory: directory.path,
            detectorPath: detector?.path,
            recognizerPath: rec.path,
            dictionaryPath: dictionary.path,
            detLimitSideLen: detLimitSideLen,
            detLimitType: detLimitType,
            recHeight: recHeight,
            recMaxWidth: recMaxWidth,
            detThresh: detThresh,
            detBoxThresh: detBoxThresh,
            detUnclipRatio: detUnclipRatio,
            requiresDetector: requiresDetector,
            source: source,
            license: license,
            installedAt: Date(),
            sizeBytes: size
        )
    }

    private static func size(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// 从 inference.yml 提取 character_dict 并追加空格字符。
    /// 关键：官方 ppocrv6_dict.txt 只有 10239 项，而 v6 识别模型输出维度为 18710
    /// （blank + 18708 项 + 空格），必须使用完整字典并追加空格，否则识别结果全错。
    static func extractDictionary(from yml: URL, to output: URL) throws -> URL {
        let text = try String(contentsOf: yml, encoding: .utf8)
        let lines = text.components(separatedBy: .newlines)
        guard let start = lines.firstIndex(where: { $0.contains("character_dict:") }) else {
            throw ImportError.invalidPackage("inference.yml 中找不到 character_dict")
        }
        var chars: [String] = []
        var i = start + 1
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("  - ") {
                var v = String(line.dropFirst(4))
                // YAML 单引号转义
                if v.count >= 2, v.hasPrefix("'"), v.hasSuffix("'") {
                    v = String(v.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
                }
                chars.append(v)
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
                // 允许空行
            } else {
                break
            }
            i += 1
        }
        guard !chars.isEmpty else {
            throw ImportError.invalidPackage("character_dict 为空")
        }
        // use_space_char=True：末尾追加空格字符
        if !chars.contains(" ") { chars.append(" ") }
        let content = chars.joined(separator: "\n") + "\n"
        try content.write(to: output, atomically: true, encoding: .utf8)
        return output
    }

    /// 解析 inference.yml 中的预处理/后处理参数
    static func parseInferenceYML(_ url: URL) -> [String: Double] {
        var result: [String: Double] = [:]
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return result }
        let lines = text.components(separatedBy: .newlines)

        // image_shape: [C, H, W] —— 逐行读取其后的三个数字
        if let idx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("image_shape:") }) {
            var nums: [Double] = []
            var i = idx + 1
            while i < lines.count, nums.count < 3 {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("- ") {
                    if let d = Double(t.dropFirst(2).trimmingCharacters(in: .whitespaces)) { nums.append(d) }
                } else if !t.isEmpty {
                    break
                }
                i += 1
            }
            if nums.count >= 3 {
                result["image_shape_h"] = nums[1]
                result["image_shape_w"] = nums[2]
            }
        }

        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            for key in ["limit_side_len", "thresh", "box_thresh", "unclip_ratio"] {
                if t.hasPrefix("\(key):") {
                    let v = t.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
                    if let d = Double(v) { result[key] = d }
                }
            }
            // limit_type 用字符串单独返回
            if t.hasPrefix("limit_type:") {
                let v = t.dropFirst("limit_type:".count).trimmingCharacters(in: .whitespaces)
                result["limit_type_max"] = (v == "max") ? 1 : 0
            }
        }
        return result
    }

    /// 导入模型文件夹或 .gtocr 包
    func importModel(from url: URL) throws -> InstalledOCRModel {
        let fm = FileManager.default
        var sourceDir = url
        let work = AppPaths.ocrTemp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        if url.pathExtension.lowercased() == "gtocr" {
            // .gtocr 是目录型包；若为压缩包则解压
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                let extractDir = work.appendingPathComponent("extract", isDirectory: true)
                try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                p.arguments = ["-x", "-k", url.path, extractDir.path]
                try p.run()
                p.waitUntilExit()
                guard p.terminationStatus == 0 else {
                    throw ImportError.invalidPackage("无法解压 .gtocr 包")
                }
                // 若解压后只有一层目录，则进入该目录
                let items = try fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil,
                                                       options: [.skipsHiddenFiles])
                    .filter { $0.lastPathComponent != "__MACOSX" }
                if items.count == 1 {
                    var isD: ObjCBool = false
                    if fm.fileExists(atPath: items[0].path, isDirectory: &isD), isD.boolValue {
                        sourceDir = items[0]
                    } else {
                        sourceDir = extractDir
                    }
                } else {
                    sourceDir = extractDir
                }
            }
        } else {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                // 单个 ONNX 文件：明确提示缺失配套文件
                if url.pathExtension.lowercased() == "onnx" {
                    throw ImportError.missingDetector
                }
                throw ImportError.notDirectory(url.path)
            }
        }
        // 拷贝时跳过隐藏文件，必须在此之前检查下载标记。
        try Self.checkDownloadStatus(in: sourceDir)
        // 从只读来源导入时也能提取字典。通过检查后才将整个目录移入注册表。
        let folderName = url.pathExtension.lowercased() == "gtocr"
            ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
        let staged = work.appendingPathComponent("staged").appendingPathComponent(folderName)
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        let items = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil,
                                               options: [.skipsHiddenFiles])
        for item in items {
            let target = staged.appendingPathComponent(item.lastPathComponent)
            try fm.copyItem(at: item, to: target)
        }
        let probe = try Self.inspect(directory: staged)
        guard probe.isComplete else { throw ImportError.invalidPackage("模型文件为空或不完整") }
        let destID = sanitizedID(probe.name.isEmpty ? sourceDir.lastPathComponent : probe.name)
        let dest = AppPaths.ocrModels.appendingPathComponent(destID, isDirectory: true)
        if fm.fileExists(atPath: dest.path) { throw ImportError.alreadyExists(destID) }
        try fm.moveItem(at: staged, to: dest)
        let installed: InstalledOCRModel
        do {
            installed = try Self.inspect(directory: dest)
        } catch {
            try? fm.removeItem(at: dest)
            throw error
        }
        register(installed)
        AppPaths.log("OCR model imported: \(installed.name) (\(installed.kind.rawValue))")
        return installed
    }

    private func sanitizedID(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let filtered = s.unicodeScalars.filter { allowed.contains($0) }
        let r = String(String.UnicodeScalarView(filtered))
        return r.isEmpty ? "model-\(UUID().uuidString.prefix(8))" : r
    }

    func delete(_ model: InstalledOCRModel) throws {
        let fm = FileManager.default
        // 检查是否有扩展包依赖此检测模型
        let dependents = models.filter { $0.requiresDetector == model.id && $0.id != model.id }
        if !dependents.isEmpty {
            let names = dependents.map(\.name).joined(separator: "、")
            throw NSError(domain: "OCRModelRegistry", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "以下识别扩展包依赖此检测模型：\(names)。请先删除它们。"
            ])
        }
        if fm.fileExists(atPath: model.directory) {
            try fm.removeItem(atPath: model.directory)
        }
        models.removeAll { $0.id == model.id }
        autoSelectIfNeeded()
        save()
    }

    func registerDownload(_ catalog: CatalogModel, directory: URL) throws {
        try Self.checkDownloadStatus(in: directory)
        // 旧版下载中断后可能遗留与当前识别器不匹配的字典。
        if let config = catalog.files.first(where: { $0.filename == "rec.yml" }) {
            _ = try Self.extractDictionary(from: directory.appendingPathComponent(config.filename),
                                           to: directory.appendingPathComponent("dict.txt"))
        }
        var installed = try Self.inspect(directory: directory)
        if catalog.kind == .ocrFull && installed.kind != .full { throw ImportError.missingDetector }
        installed.name = catalog.name
        installed.languages = catalog.languages
        installed.license = catalog.license
        installed.source = catalog.sourceRepo
        installed.requiresDetector = OCRCatalog.models.first { $0.id == catalog.requiresDetector }?.directoryName
        register(installed)
    }

    private func register(_ model: InstalledOCRModel) {
        models.removeAll { $0.id == model.id }
        models.append(model)
        models.sort { $0.name < $1.name }
        autoSelectIfNeeded()
        save()
    }
}
