import Foundation
import CryptoKit

/// 下载任务状态
@MainActor
final class DownloadTask: ObservableObject, Identifiable {
    let id: UUID = UUID()
    let modelID: String
    let modelName: String
    let fileIndex: Int
    let totalFiles: Int
    let url: URL
    let destination: URL
    let expectedSize: Int64
    let expectedSHA256: String
    /// 断点续传临时文件
    let partialURL: URL

    @Published var progress: Double = 0
    @Published var downloadedBytes: Int64 = 0
    @Published var speed: Double = 0
    @Published var state: State = .waiting
    @Published var message: String = ""

    enum State: Equatable {
        case waiting
        case downloading
        case verifying
        case completed
        case failed(String)
        case cancelled
    }

    private var task: URLSessionDownloadTask?
    /// 供 DownloadManager 等待完成用的会话
    private(set) var session: URLSession?
    private var resumeData: Data?
    private var startTime = Date()
    private var startBytes: Int64 = 0

    init(modelID: String, modelName: String, fileIndex: Int, totalFiles: Int,
         url: URL, destination: URL, expectedSize: Int64, expectedSHA256: String) {
        self.modelID = modelID
        self.modelName = modelName
        self.fileIndex = fileIndex
        self.totalFiles = totalFiles
        self.url = url
        self.destination = destination
        self.expectedSize = expectedSize
        self.expectedSHA256 = expectedSHA256
        self.partialURL = destination.deletingLastPathComponent()
            .appendingPathComponent(destination.lastPathComponent + ".partial")
    }

    var fileLabel: String { "\(modelName) (\(fileIndex + 1)/\(totalFiles))" }

    func start() {
        state = .downloading
        startTime = Date()
        // 断点续传：优先使用上次中断的 resumeData
        let resumeFile = partialURL.deletingLastPathComponent()
            .appendingPathComponent(partialURL.lastPathComponent + ".resume")
        if let data = try? Data(contentsOf: resumeFile) {
            resumeData = data
            try? FileManager.default.removeItem(at: resumeFile)
        }
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForResource = 7200
        let s = URLSession(configuration: cfg)
        session = s
        let t: URLSessionDownloadTask
        if let rd = resumeData {
            t = s.downloadTask(withResumeData: rd)
        } else {
            t = s.downloadTask(with: url)
        }
        task = t
        startBytes = downloadedBytes
        t.resume()
    }

    /// 由 DownloadManager 的 delegate 回调驱动
    func updateProgress(downloaded: Int64, total: Int64) {
        downloadedBytes = downloaded
        let denom = total > 0 ? total : expectedSize
        if denom > 0 { progress = min(1, Double(downloaded) / Double(denom)) }
        let elapsed = Date().timeIntervalSince(startTime)
        if elapsed > 0.5 {
            speed = Double(downloaded - startBytes) / elapsed
        }
    }

    func didFinish(tempURL: URL) {
        state = .verifying
        message = "正在校验完整性…"
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            // 校验大小
            if expectedSize > 0 {
                let attrs = try fm.attributesOfItem(atPath: tempURL.path)
                let size = attrs[.size] as? Int64 ?? 0
                // 允许 1% 误差（HF 的 size 字段可能与实际略有出入）
                let tolerance = max(Int64(1024), expectedSize / 100)
                if abs(size - expectedSize) > tolerance {
                    state = .failed("文件大小不符（预期 \(ByteCountFormatter.string(fromByteCount: expectedSize, countStyle: .file))，实际 \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))）")
                    return
                }
            }
            // 校验 SHA256（目录中只有完整哈希时才校验）
            if expectedSHA256.count == 64 {
                let digest = try Self.sha256(of: tempURL)
                if digest != expectedSHA256.lowercased() {
                    state = .failed("SHA256 校验失败，文件可能已损坏")
                    return
                }
            }
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: tempURL, to: destination)
            try? fm.removeItem(at: partialURL)
            state = .completed
            progress = 1
            message = "完成"
        } catch {
            state = .failed("保存失败：\(error.localizedDescription)")
        }
    }

    func didFail(error: Error, resumeData: Data?) {
        if let rd = resumeData {
            let resumeFile = partialURL.deletingLastPathComponent()
                .appendingPathComponent(partialURL.lastPathComponent + ".resume")
            try? rd.write(to: resumeFile)
        }
        state = .failed(error.localizedDescription)
        message = error.localizedDescription
    }

    func cancel() {
        task?.cancel { [weak self] data in
            if let data {
                let resumeFile = self?.partialURL.deletingLastPathComponent()
                    .appendingPathComponent((self?.partialURL.lastPathComponent ?? "") + ".resume")
                if let f = resumeFile { try? data.write(to: f) }
            }
        }
        state = .cancelled
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            guard let chunk = try? handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// 下载管理器：负责模型下载、进度、续传与校验
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var tasks: [DownloadTask] = []
    private var delegateSession: URLSession?

    private override init() {
        super.init()
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = true
        delegateSession = URLSession(configuration: cfg)
    }

    var activeTasks: [DownloadTask] {
        tasks.filter { $0.state == .downloading || $0.state == .verifying || $0.state == .waiting }
    }

    /// 恢复上次未完成的下载（应用重启后）
    func restorePending() {
        // partial 目录下存在 .resume 文件的任务将在下次 start() 时自动续传
    }

    func add(_ task: DownloadTask) {
        tasks.append(task)
    }

    func remove(_ task: DownloadTask) {
        task.cancel()
        tasks.removeAll { $0.id == task.id }
    }

    func clearFinished() {
        tasks.removeAll { $0.state == .completed || $0.state == .cancelled }
    }

    /// 当前是否有该模型的下载在进行
    func isDownloading(modelID: String) -> Bool {
        tasks.contains { $0.modelID == modelID && ($0.state == .downloading || $0.state == .waiting || $0.state == .verifying) }
    }

    /// 下载 OCR 模型（多文件）
    func downloadOCR(model: CatalogModel, to directory: URL) async -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var allOK = true
        for (i, file) in model.files.enumerated() {
            let dest = directory.appendingPathComponent(file.filename)
            if fm.fileExists(atPath: dest.path) {
                // 已存在则跳过（校验哈希）
                if file.sha256.count == 64 {
                    if let d = try? DownloadTask.sha256(of: dest), d == file.sha256.lowercased() {
                        continue
                    }
                } else {
                    continue
                }
            }
            guard let url = URL(string: file.url) else { allOK = false; continue }
            let ok = await downloadSingle(
                modelID: model.id, modelName: model.name,
                fileIndex: i, totalFiles: model.files.count,
                url: url, destination: dest,
                expectedSize: file.size, expectedSHA256: file.sha256
            )
            if !ok { allOK = false; break }
        }
        return allOK
    }

    /// 下载 GGUF 模型
    func downloadLLM(model: CatalogModel, to directory: URL) async -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let file = model.files.first, let url = URL(string: file.url) else { return false }
        let dest = directory.appendingPathComponent(file.filename)
        if fm.fileExists(atPath: dest.path) {
            if let d = try? DownloadTask.sha256(of: dest), d == file.sha256.lowercased() {
                return true
            }
            try? fm.removeItem(at: dest)
        }
        return await downloadSingle(
            modelID: model.id, modelName: model.name, fileIndex: 0, totalFiles: 1,
            url: url, destination: dest, expectedSize: file.size, expectedSHA256: file.sha256
        )
    }

    private func downloadSingle(modelID: String, modelName: String, fileIndex: Int, totalFiles: Int,
                                url: URL, destination: URL, expectedSize: Int64,
                                expectedSHA256: String) async -> Bool {
        let task = DownloadTask(modelID: modelID, modelName: modelName,
                                fileIndex: fileIndex, totalFiles: totalFiles,
                                url: url, destination: destination,
                                expectedSize: expectedSize, expectedSHA256: expectedSHA256)
        tasks.append(task)
        return await withCheckedContinuation { continuation in
            Task {
                await performDownload(task)
                continuation.resume(returning: task.state == .completed)
            }
        }
    }

    private func performDownload(_ task: DownloadTask) async {
        task.start()
        // 使用 URLSession 的 async API 等待完成
        guard let session = task.session else { return }
        do {
            let (tempURL, response) = try await session.download(from: task.url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                task.didFail(error: NSError(domain: "Download", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"
                ]), resumeData: nil)
                return
            }
            task.didFinish(tempURL: tempURL)
        } catch {
            task.didFail(error: error, resumeData: nil)
        }
    }
}
