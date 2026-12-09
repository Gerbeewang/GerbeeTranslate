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
    private(set) var state: State = .stopped {
        didSet { onStateChange?(state) }
    }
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
    private var activeRequests = 0
    private let queue: DispatchQueue
    private let idleTimeout: TimeInterval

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

    /// 启动进程并加载模型。已运行则直接返回。
    func ensureRunning(loadRequest: [String: Any]) async throws -> HelperResponse {
        // 注：返回值在 MainActor 上被读取，通过 nonisolated(unsafe) 传递
        if isRunning, state == .ready || state == .busy {
            cancelIdleTimer()
            return HelperResponse(dict: ["ok": true, "backend": backend, "already_running": true])
        }
        cancelIdleTimer()

        return try await withCheckedThrowingContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else { continuation.resume(throwing: HelperError.stopped); return }
                do {
                    if self.isRunning { self.terminate() }
                    try self.launch()
                    let resp = try self.send(loadRequest)
                    if let err = resp.error {
                        self.terminate()
                        self.setState(.failed(err))
                        continuation.resume(throwing: HelperError.loadFailed(err))
                        return
                    }
                    self.backend = resp.backend ?? ""
                    self.loadMilliseconds = resp["load_ms"] as? Int ?? 0
                    self.setState(.ready)
                    continuation.resume(returning: resp)
                } catch {
                    self.terminate()
                    self.setState(.failed("\(error)"))
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 发送请求并等待单行 JSON 响应
    func request(_ payload: [String: Any], timeout: TimeInterval = 180) async throws -> HelperResponse {
        cancelIdleTimer()
        return try await withCheckedThrowingContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else { continuation.resume(throwing: HelperError.stopped); return }
                self.lock.lock(); self.activeRequests += 1; self.lock.unlock()
                self.setState(.busy)
                defer {
                    self.lock.lock(); self.activeRequests -= 1; self.lock.unlock()
                    self.setState(.ready)
                    self.scheduleIdleExit()
                }
                do {
                    let resp = try self.send(payload, timeout: timeout)
                    if let err = resp.error {
                        continuation.resume(throwing: HelperError.remote(err))
                    } else {
                        continuation.resume(returning: resp)
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 立即终止进程（真正释放内存）
    func terminate() {
        lock.lock()
        idleTimer?.cancel()
        idleTimer = nil
        let p = process
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        readBuffer.removeAll()
        lock.unlock()

        if let p, p.isRunning {
            // 先礼貌退出，让 Helper 自行释放 llama/ORT 资源
            if let input = p.standardInput as? Pipe {
                try? input.fileHandleForWriting.write(contentsOf: Data("{\"cmd\":\"quit\"}\n".utf8))
            }
            let deadline = Date().addingTimeInterval(1.5)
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

    private func scheduleIdleExit() {
        lock.lock()
        idleTimer?.cancel()
        guard activeRequests == 0 else { lock.unlock(); return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + idleTimeout)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let busy = self.activeRequests > 0
            self.lock.unlock()
            if busy { return } // 正在执行的任务绝不中断
            AppPaths.log("\(self.kind.rawValue) idle for \(Int(self.idleTimeout))s → exiting to free memory")
            self.ioQueue.async { self.terminate() }
        }
        idleTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func cancelIdleTimer() {
        lock.lock()
        idleTimer?.cancel()
        idleTimer = nil
        lock.unlock()
    }

    /// 距离自动释放的剩余秒数（供界面展示）
    var remainingIdleSeconds: Int? {
        lock.lock(); defer { lock.unlock() }
        guard state == .ready, activeRequests == 0 else { return nil }
        return Int(idleTimeout)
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

        try p.run()
        lock.lock()
        process = p
        stdinPipe = inPipe
        stdoutPipe = outPipe
        readBuffer.removeAll()
        lock.unlock()
        AppPaths.log("\(kind.rawValue) launched pid=\(p.processIdentifier)")
    }

    private func send(_ payload: [String: Any], timeout: TimeInterval = 120) throws -> HelperResponse {
        lock.lock()
        guard let inHandle = stdinPipe?.fileHandleForWriting,
              let outHandle = stdoutPipe?.fileHandleForReading else {
            lock.unlock()
            throw HelperError.stopped
        }
        lock.unlock()

        let json = try JSONSerialization.data(withJSONObject: payload, options: [])
        var line = json
        line.append(0x0A)
        try inHandle.write(contentsOf: line)

        // 读取一行 JSON
        let deadline = Date().addingTimeInterval(timeout)
        var newline = Data([0x0A])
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
            if Date() > deadline {
                throw HelperError.timeout(Int(timeout))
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
        state = new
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
