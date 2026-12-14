import Foundation
import CryptoKit

/// 同一 URLSessionDownloadTask 负责进度、取消和最终文件。委托队列串行交付回调。
private final class FileTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let partialURL: URL
    let progress: @Sendable (Int64) -> Void
    let completion: CheckedContinuation<Void, Error>
    // 只在 URLSession 的串行委托队列读写。统一在 didCompleteWithError 恢复 continuation，
    // 包括文件已到达但用户同时取消的情况。
    private var result: Result<Void, Error> = .failure(URLError(.cannotCreateFile))

    init(partialURL: URL, progress: @escaping @Sendable (Int64) -> Void,
         completion: CheckedContinuation<Void, Error>) {
        self.partialURL = partialURL
        self.progress = progress
        self.completion = completion
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // URLSession 会在回调返回时移除临时文件。
        result = Result {
            guard let response = downloadTask.response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            guard (200...299).contains(response.statusCode) else {
                throw DownloadError.http(response.statusCode)
            }
            try FileManager.default.moveItem(at: location, to: partialURL)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            completion.resume(throwing: error)
        } else {
            completion.resume(with: result)
        }
    }
}

private enum DownloadError: LocalizedError {
    case http(Int)
    case invalidFile

    var errorDescription: String? {
        switch self {
        case .http(let code): return "HTTP \(code)"
        case .invalidFile: return "模型文件大小或 SHA256 校验失败，请重试。"
        }
    }
}

@MainActor
final class DownloadTask: ObservableObject, Identifiable {
    let id = UUID()
    let modelID: String
    let fileLabel: String
    let destination: URL
    private let file: CatalogFile

    @Published private(set) var progress: Double = 0
    @Published private(set) var downloadedBytes: Int64 = 0
    @Published private(set) var speed: Double = 0
    @Published private(set) var state: State = .waiting

    enum State: Equatable {
        case waiting, downloading, verifying, completed, cancelled
        case failed(String)
    }

    private var request: URLSessionDownloadTask?
    private var verifier: Task<Bool, Error>?
    private var startTime = Date()
    private var startBytes: Int64?
    private var resumeURL: URL { destination.appendingPathExtension("partial.resume") }

    init(model: CatalogModel, index: Int, directory: URL) {
        modelID = model.id
        fileLabel = "\(model.name) (\(index + 1)/\(model.files.count))"
        file = model.files[index]
        destination = directory.appendingPathComponent(file.filename)
    }

    var isActive: Bool {
        state == .waiting || state == .downloading || state == .verifying
    }

    func cancel() {
        guard isActive else { return }
        state = .cancelled
        verifier?.cancel()
        // resumeData 随委托的取消错误传回，在允许下一次重试前持久化。
        request?.cancel(byProducingResumeData: { _ in })
    }

    private func checkCancellation() throws {
        try Task.checkCancellation()
        if state == .cancelled { throw CancellationError() }
    }

    private func updateProgress(_ bytes: Int64) {
        guard state == .downloading, bytes > downloadedBytes else { return }
        if startBytes == nil { startBytes = bytes }
        downloadedBytes = bytes
        progress = min(1, Double(bytes) / Double(file.size))
        let elapsed = Date().timeIntervalSince(startTime)
        if elapsed > 0.5 { speed = Double(bytes - (startBytes ?? 0)) / elapsed }
    }

    private func transfer(to partialURL: URL) async throws {
        guard let url = URL(string: file.url) else { throw URLError(.badURL) }
        state = .downloading
        startTime = Date()
        let resume = try? Data(contentsOf: resumeURL)
        try? FileManager.default.removeItem(at: resumeURL)
        defer { request = nil }
        do {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = FileTransfer(partialURL: partialURL, progress: { [weak self] bytes in
                    Task { @MainActor in self?.updateProgress(bytes) }
                }, completion: continuation)
                let config = URLSessionConfiguration.default
                config.waitsForConnectivity = true
                config.timeoutIntervalForResource = 7200
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let download = resume.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
                request = download
                download.resume()
                session.finishTasksAndInvalidate()
            }
        } catch {
            if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                try? data.write(to: resumeURL, options: .atomic)
            }
            throw error
        }
    }

    private func verify(_ url: URL) async throws -> Bool {
        state = .verifying
        let check = Task.detached(priority: .utility) { [file] in
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.size] as? Int64 == file.size else { return false }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                hasher.update(data: chunk)
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return digest == file.sha256.lowercased()
        }
        verifier = check
        defer { verifier = nil }
        let valid = try await check.value
        try checkCancellation()
        return valid
    }

    func run() async {
        let fm = FileManager.default
        let folder = destination.deletingLastPathComponent()
        let partialURL = folder.appendingPathComponent(".\(id).partial")
        defer { try? fm.removeItem(at: partialURL) }
        do {
            try checkCancellation()
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var valid = false
            if fm.fileExists(atPath: destination.path) {
                valid = try await verify(destination)
            }
            if !valid {
                try await transfer(to: partialURL)
                try checkCancellation()
                guard try await verify(partialURL) else { throw DownloadError.invalidFile }
                // 只有新文件通过完整校验后才替换旧文件。
                if fm.fileExists(atPath: destination.path) {
                    _ = try fm.replaceItemAt(destination, withItemAt: partialURL)
                } else {
                    try fm.moveItem(at: partialURL, to: destination)
                }
            }
            try? fm.removeItem(at: resumeURL)
            downloadedBytes = file.size
            progress = 1
            state = .completed
        } catch {
            if state != .cancelled {
                state = error is CancellationError ? .cancelled : .failed(error.localizedDescription)
            }
        }
    }
}

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()
    @Published private(set) var tasks: [DownloadTask] = []
    @Published private var activeModelIDs: Set<String> = []

    private init() {}

    func clearFinished() {
        tasks.removeAll { !$0.isActive }
    }

    func isDownloading(modelID: String) -> Bool {
        activeModelIDs.contains(modelID)
    }

    /// 同一模型在所有文件完成或取消前只允许一个下载入口。
    func download(model: CatalogModel, to directory: URL) async -> Bool {
        guard !model.files.isEmpty, activeModelIDs.insert(model.id).inserted else { return false }
        defer { activeModelIDs.remove(model.id) }
        tasks.removeAll { $0.modelID == model.id }
        let marker = directory.appendingPathComponent(".incomplete")
        if model.kind != .llm {
            // 已经下载的单文件可在下次重试时复用，整包完成前禁止扫描器提前登记。
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? Data().write(to: marker)
        }
        for index in model.files.indices {
            let task = DownloadTask(model: model, index: index, directory: directory)
            tasks.append(task)
            await withTaskCancellationHandler {
                await task.run()
            } onCancel: {
                Task { @MainActor in task.cancel() }
            }
            guard task.state == .completed else { return false }
        }
        if model.kind != .llm { try? FileManager.default.removeItem(at: marker) }
        return true
    }
}
