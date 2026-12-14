import Foundation

/// Helper 进程的 JSON 响应。
/// 字典在 Helper 的 IO 队列上由 JSON 解析创建，之后不再修改，因此可安全跨隔离域传递。
struct HelperResponse: @unchecked Sendable {
    let dict: [String: Any]

    subscript(_ key: String) -> Any? { dict[key] }

    var error: String? { dict["error"] as? String }
    var backend: String? { dict["backend"] as? String }
    var ok: Bool { dict["ok"] as? Bool ?? false }
}

/// Helper 进程管理器。
///
/// 设计要点（对应需求「通过独立 Helper 进程实现真正的内存释放」）：
/// - OCR 与 LLM 各自独立进程，独立生命周期，互不影响。
/// - 任务完成后启动空闲倒计时；倒计时结束**真正终止进程**，操作系统回收全部统一内存与 Metal 资源。
/// - 新任务到来时取消倒计时；正在执行的任务绝不被打断。
/// - 通过 stdin/stdout 的行分隔 JSON 通信，**不开放任何网络端口**。
final class HelperProcess: @unchecked Sendable {
    enum Kind: String {
        case ocr = "OCRHelper"
        case llm = "LLMHelper"
    }

    enum State: Equatable {
        case stopped
        case launching
        case ready
        case busy
        case failed(String)
    }

    let kind: Kind
    private var currentState: State = .stopped
    var state: State { lock.withLock { currentState } }
    var onStateChange: ((State) -> Void)?

    /// 实际使用的推理后端（由 Helper 报告）
    private(set) var backend: String = ""
    private(set) var loadMilliseconds: Int = 0

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var readBuffer = Data()
    private let lock = NSLock()
    private var idleTimer: DispatchSourceTimer?
    private var idleGeneration = UUID()
    private var idleHolds: Set<UUID> = []
    private var activeRequests = 0
    private var loadedConfiguration: Data?
    private var shuttingDown = false
    private let queue: DispatchQueue
    private var idleTimeout: TimeInterval

    /// 串行化所有对进程的读写
    private let ioQueue: DispatchQueue

    init(kind: Kind, idleTimeout: TimeInterval) {
        self.kind = kind
        self.idleTimeout = idleTimeout
        self.queue = DispatchQueue(label: "gerbee.helper.\(kind.rawValue).state")
        self.ioQueue = DispatchQueue(label: "gerbee.helper.\(kind.rawValue).io")
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return process?.isRunning ?? false
    }

    // MARK: - 生命周期

    /// Loading and inference are one queued operation so concurrent requests cannot swap models.
    func request(_ payload: [String: Any], loading loadRequest: [String: Any],
                 timeout: TimeInterval = 180) async throws -> HelperResponse {
        try Task.checkCancellation()
        let configuration = try JSONSerialization.data(withJSONObject: loadRequest, options: .sortedKeys)
        let requestData = try JSONSerialization.data(withJSONObject: payload)
        let cancellation = RequestCancellation()
        lock.withLock {
            activeRequests += 1
            cancelIdleTimerLocked()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ioQueue.async {
                    let result = Result {
                        try cancellation.check()
                        do {
                            if !self.isRunning || self.loadedConfiguration != configuration {
                                if self.isRunning { self.terminateOnQueue() }
                                self.setState(.launching)
                                try self.launch()
                                let loaded = try self.send(configuration, cancellation: cancellation)
                                if let error = loaded.error { throw HelperError.loadFailed(error) }
                                self.backend = loaded.backend ?? ""
                                self.loadMilliseconds = loaded["load_ms"] as? Int ?? 0
                                self.loadedConfiguration = configuration
                            }
                            try cancellation.check()
                            self.setState(.busy)
                            let response = try self.send(requestData, cancellation: cancellation, timeout: timeout)
                            if let error = response.error { throw HelperError.remote(error) }
                            try cancellation.check()
                            self.setState(.ready)
                            var fields = response.dict
                            if fields["backend"] == nil, !self.backend.isEmpty { fields["backend"] = self.backend }
                            return HelperResponse(dict: fields)
                        } catch is CancellationError {
                            if self.isRunning { self.setState(.ready) }
                            throw CancellationError()
                        } catch {
                            self.terminateOnQueue()
                            self.setState(.failed(error.localizedDescription))
                            throw error
                        }
                    }
                    self.lock.withLock { self.activeRequests -= 1 }
                    self.scheduleIdleExit()
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Queued releases cannot interrupt a different feature's in-flight inference.
    func terminate() {
        ioQueue.async { self.terminateOnQueue() }
    }

    /// The app's termination callback cannot wait for a long inference or an enqueued cleanup.
    func shutdownForAppExit() {
        let child = lock.withLock {
            shuttingDown = true
            return process
        }
        if let child, child.isRunning { child.terminate() }
    }

    private func terminateOnQueue(ifIdle generation: UUID? = nil, interrupt: Bool = false) {
        lock.lock()
        if let generation,
           idleGeneration != generation || activeRequests != 0 || !idleHolds.isEmpty {
            lock.unlock()
            return
        }
        cancelIdleTimerLocked()
        let p = process
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        readBuffer.removeAll()
        loadedConfiguration = nil
        backend = ""
        loadMilliseconds = 0
        lock.unlock()

        if generation != nil { AppPaths.log("\(kind.rawValue) idle → exiting to free memory") }
        if let p, p.isRunning {
            // 先礼貌退出，让 Helper 自行释放 llama/ORT 资源
            if !interrupt, let input = p.standardInput as? Pipe {
                try? input.fileHandleForWriting.write(contentsOf: Data("{\"cmd\":\"quit\"}\n".utf8))
            }
            let deadline = Date().addingTimeInterval(interrupt ? 0 : 1.5)
            while p.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if p.isRunning {
                p.terminate()
                let hard = Date().addingTimeInterval(1.0)
                while p.isRunning && Date() < hard {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }
        setState(.stopped)
        AppPaths.log("\(kind.rawValue) terminated; memory released")
    }

    // MARK: - 空闲倒计时

    /// Keeps an already loaded runtime warm while a live session is active.
    func acquireIdleHold() -> UUID {
        lock.withLock {
            let id = UUID()
            idleHolds.insert(id)
            cancelIdleTimerLocked()
            return id
        }
    }

    func releaseIdleHold(_ id: UUID) {
        if lock.withLock({ idleHolds.remove(id) != nil }) { scheduleIdleExit() }
    }

    func setIdleTimeout(_ seconds: TimeInterval) {
        lock.withLock { idleTimeout = max(10, seconds) }
        scheduleIdleExit()
    }

    private func scheduleIdleExit() {
        lock.withLock {
            cancelIdleTimerLocked()
            guard process != nil, activeRequests == 0, idleHolds.isEmpty else { return }
            let generation = idleGeneration
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + idleTimeout)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.ioQueue.async {
                    self.terminateOnQueue(ifIdle: generation)
                }
            }
            idleTimer = timer
            timer.resume()
        }
    }

    private func cancelIdleTimerLocked() {
        idleTimer?.cancel()
        idleTimer = nil
        idleGeneration = UUID()
    }

    var remainingIdleSeconds: Int? {
        lock.withLock {
            guard currentState == .ready, activeRequests == 0, idleHolds.isEmpty else { return nil }
            return Int(idleTimeout)
        }
    }

    private final class RequestCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() { lock.withLock { cancelled = true } }

        func check() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }
    }

    // MARK: - 进程通信

    private func launch() throws {
        let exe = AppPaths.helper(kind.rawValue)
        guard FileManager.default.isExecutableFile(atPath: exe.path) else {
            throw HelperError.notFound(exe.path)
        }
        let p = Process()
        p.executableURL = exe
        p.arguments = []
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        // 丢弃 stderr（Helper 的诊断日志），避免管道写满阻塞
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            _ = handle.availableData
        }
        var env = ProcessInfo.processInfo.environment
        // 让 dylib 从 .app/Contents/Frameworks 解析
        let frameworks = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks").path
        env["DYLD_LIBRARY_PATH"] = frameworks
        env["DYLD_FALLBACK_LIBRARY_PATH"] = frameworks
        p.environment = env

        lock.lock()
        defer { lock.unlock() }
        guard !shuttingDown else { throw HelperError.stopped }
        try p.run()
        process = p
        stdinPipe = inPipe
        stdoutPipe = outPipe
        readBuffer.removeAll()
        AppPaths.log("\(kind.rawValue) launched pid=\(p.processIdentifier)")
    }

    private func send(_ payload: Data, cancellation: RequestCancellation, timeout: TimeInterval = 120) throws -> HelperResponse {
        lock.lock()
        guard let inHandle = stdinPipe?.fileHandleForWriting,
              let outHandle = stdoutPipe?.fileHandleForReading else {
            lock.unlock()
            throw HelperError.stopped
        }
        lock.unlock()

        var line = payload
        line.append(0x0A)
        try inHandle.write(contentsOf: line)

        // 读取一行 JSON
        let deadline = Date().addingTimeInterval(timeout)
        let newline = Data([0x0A])
        while true {
            if let range = readBuffer.range(of: newline) {
                let lineData = readBuffer.subdata(in: 0..<range.lowerBound)
                readBuffer.removeSubrange(0..<range.upperBound)
                if lineData.isEmpty { continue }
                guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                    throw HelperError.badResponse(String(data: lineData.prefix(200), encoding: .utf8) ?? "?")
                }
                return HelperResponse(dict: obj)
            }
            let milliseconds = Int32(max(0, deadline.timeIntervalSinceNow * 1_000))
            guard milliseconds > 0 else { throw HelperError.timeout(Int(timeout)) }
            var descriptor = pollfd(fd: outHandle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            // Only interrupt the request currently owning the pipe. A queued cancellation
            // must never kill a different caller's model or consume its response.
            do {
                try cancellation.check()
            } catch {
                terminateOnQueue(interrupt: true)
                throw error
            }
            let available = poll(&descriptor, 1, min(milliseconds, 100))
            if available == 0 { continue }
            if available < 0 {
                if errno == EINTR { continue }
                throw HelperError.crashed(kind.rawValue)
            }
            let chunk = outHandle.availableData
            if chunk.isEmpty {
                throw HelperError.crashed(kind.rawValue)
            }
            readBuffer.append(chunk)
        }
    }

    private func setState(_ new: State) {
        lock.lock()
        currentState = new
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(new)
        }
    }

    enum HelperError: LocalizedError {
        case notFound(String)
        case loadFailed(String)
        case remote(String)
        case stopped
        case timeout(Int)
        case badResponse(String)
        case crashed(String)

        var errorDescription: String? {
            switch self {
            case .notFound(let p): return "找不到 Helper 可执行文件：\(p)"
            case .loadFailed(let m): return "模型加载失败：\(m)"
            case .remote(let m): return m
            case .stopped: return "推理进程未运行"
            case .timeout(let s): return "推理超时（\(s) 秒）"
            case .badResponse(let s): return "Helper 返回了无法解析的内容：\(s)"
            case .crashed(let n): return "\(n) 进程意外退出"
            }
        }
    }
}
