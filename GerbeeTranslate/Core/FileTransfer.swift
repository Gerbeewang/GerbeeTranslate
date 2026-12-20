import Foundation

/// 同一 URLSessionDownloadTask 负责进度、取消和最终文件。委托队列串行交付回调。
final class FileTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let partialURL: URL
    let limit: Int64?
    let validate: @Sendable (HTTPURLResponse) throws -> Void
    let progress: @Sendable (Int64) -> Void
    let completion: CheckedContinuation<Void, Error>
    // 只在 URLSession 的串行委托队列读写。统一在 didCompleteWithError 恢复 continuation，
    // 包括文件已到达但用户同时取消的情况。
    private var result: Result<Void, Error> = .failure(URLError(.cannotCreateFile))

    init(partialURL: URL, limit: Int64? = nil, validate: @escaping @Sendable (HTTPURLResponse) throws -> Void,
         progress: @escaping @Sendable (Int64) -> Void,
         completion: CheckedContinuation<Void, Error>) {
        self.partialURL = partialURL
        self.limit = limit
        self.validate = validate
        self.progress = progress
        self.completion = completion
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if let limit, totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            downloadTask.cancel()
            return
        }
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // URLSession 会在回调返回时移除临时文件。
        result = Result {
            guard let response = downloadTask.response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            try validate(response)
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
