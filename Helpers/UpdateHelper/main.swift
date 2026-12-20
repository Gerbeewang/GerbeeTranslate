import AppKit
import Security

private let bundleID = "com.gerbee.GerbeeTranslate"

private struct UpdateFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Keep track of the actual directories, not just their names. A second installer
// may replace the destination while the original app exits or the new one starts.
private struct Directory: Equatable {
    let device: dev_t
    let inode: ino_t

    init(_ url: URL, privateStage: Bool = false) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              url.resolvingSymlinksInPath().path == url.path,
              !privateStage || (info.st_uid == geteuid() && info.st_mode & 0o777 == 0o700)
        else { throw UpdateFailure("更新目录不安全或已被移动。") }
        device = info.st_dev
        inode = info.st_ino
    }
}

private func version(_ app: URL) throws -> String {
    let plist = app.appendingPathComponent("Contents/Info.plist")
    let data = try Data(contentsOf: plist)
    guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          info["CFBundleIdentifier"] as? String == bundleID,
          info["CFBundleExecutable"] as? String == "GerbeeTranslate",
          let number = info["CFBundleShortVersionString"] as? String,
          number.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil
    else { throw UpdateFailure("应用标识或版本号不正确。") }
    return number
}

private func executablePath(_ pid: pid_t) -> String? {
    var bytes = [UInt8](repeating: 0, count: 4096)
    let count = proc_pidpath(pid, &bytes, UInt32(bytes.count))
    guard count > 0 else { return nil }
    return URL(fileURLWithPath: String(decoding: bytes.prefix(Int(count)), as: UTF8.self))
        .resolvingSymlinksInPath().path
}

private struct Update {
    let app, stage, candidate: URL
    let old, staging, new: Directory
    let target: String

    init(app: URL, stage: URL, target: String) throws {
        let prefix = ".GerbeeTranslate-"
        guard app.pathExtension == "app",
              stage.deletingLastPathComponent().path == app.deletingLastPathComponent().path,
              stage.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(stage.lastPathComponent.dropFirst(prefix.count))) != nil
        else { throw UpdateFailure("安装位置不正确。") }
        self.app = app
        self.stage = stage
        self.target = target
        candidate = stage.appendingPathComponent("GerbeeTranslate.app")
        old = try Directory(app)
        staging = try Directory(stage, privateStage: true)
        new = try Directory(candidate)
        try validate()
    }

    private func matches(_ installed: Directory, _ pending: Directory) -> Bool {
        (try? Directory(stage, privateStage: true)) == staging &&
        (try? Directory(app)) == installed && (try? Directory(candidate)) == pending
    }

    private func validate() throws {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard matches(old, new), try version(candidate) == target,
              try version(app).compare(target, options: .numeric) == .orderedAscending,
              SecStaticCodeCreateWithPath(candidate as CFURL, [], &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
        else { throw UpdateFailure("新版应用的版本或签名验证失败。") }
    }

    private func swap(_ installed: Directory, _ pending: Directory) throws {
        guard matches(installed, pending),
              renamex_np(app.path, candidate.path, UInt32(RENAME_SWAP)) == 0
        else { throw UpdateFailure("无法安全地交换新旧应用，已保留暂存文件。") }
    }

    private func clean(_ installed: Directory, _ pending: Directory) {
        guard matches(installed, pending) else { return }
        try? FileManager.default.removeItem(at: candidate)
        _ = rmdir(stage.path) // Never recursively remove unrelated items.
    }

    // The swapped-out app is kept until its replacement finishes launching.
    @MainActor
    func install() throws {
        do {
            try validate()
            try swap(old, new)
            do {
                try launch(app)
            } catch {
                guard runningApp(at: app) == nil else {
                    throw UpdateFailure("新版进程仍在运行，已保留原版备份。")
                }
                try swap(new, old)
                throw error
            }
        } catch {
            guard (try? Directory(app)) == old else { throw error }
            try launch(app)
            clean(old, new)
            throw UpdateFailure("已重新启动原版本。\n\(error.localizedDescription)")
        }
        clean(new, old)
    }
}

private func runningApp(at app: URL) -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
        $0.processIdentifier != getpid() && !$0.isTerminated &&
        $0.bundleURL?.resolvingSymlinksInPath().path == app.path
    }
}

@MainActor
private func launch(_ app: URL) throws {
    @MainActor final class Launch {
        var result: Result<NSRunningApplication, Error>?
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.addsToRecentItems = false
    configuration.promptsUserIfNeeded = false
    let request = Launch()
    NSWorkspace.shared.openApplication(at: app, configuration: configuration) { process, error in
        DispatchQueue.main.async {
            if let process { request.result = .success(process) }
            else { request.result = .failure(error ?? UpdateFailure("无法启动应用。")) }
        }
    }
    // NSRunningApplication's state changes only as the main run loop advances.
    let process: NSRunningApplication
    let openDeadline = ContinuousClock.now + .seconds(60)
    while true {
        if let result = request.result { process = try result.get(); break }
        if ContinuousClock.now >= openDeadline {
            if runningApp(at: app)?.isFinishedLaunching == true { return }
            throw UpdateFailure("等待系统启动应用超时。")
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    guard process.bundleURL?.resolvingSymlinksInPath().path == app.path,
          process.bundleIdentifier == bundleID else { throw UpdateFailure("启动的应用与安装路径不符。") }
    let deadline = ContinuousClock.now + .seconds(45)
    while !process.isFinishedLaunching && !process.isTerminated && ContinuousClock.now < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    guard process.isFinishedLaunching, !process.isTerminated else {
        if !process.isTerminated {
            process.terminate()
            let deadline = ContinuousClock.now + .seconds(5)
            while !process.isTerminated && ContinuousClock.now < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            }
        }
        throw UpdateFailure("应用未能完成启动。")
    }
}

@MainActor
private func run() throws {
    let args = CommandLine.arguments
    guard args.count == 5, let pid = pid_t(args[3]), pid > 1, pid == getppid(),
          executablePath(pid) == args[1] + "/Contents/MacOS/GerbeeTranslate",
          executablePath(getpid()) == args[1] + "/Contents/Helpers/UpdateHelper"
    else { throw UpdateFailure("请通过 GerbeeTranslate 的「检查更新」安装新版。") }
    let update = try Update(app: URL(fileURLWithPath: args[1]), stage: URL(fileURLWithPath: args[2]), target: args[4])
    FileHandle.standardOutput.write(Data("READY\n".utf8))
    do {
        let deadline = ContinuousClock.now + .seconds(30)
        while kill(pid, 0) == 0 || errno != ESRCH {
            guard ContinuousClock.now < deadline else { throw UpdateFailure("原应用未能退出，已取消更新。") }
            Thread.sleep(forTimeInterval: 0.1)
        }
        try update.install()
    } catch {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "GerbeeTranslate 更新失败"
        alert.informativeText = error.localizedDescription
        alert.runModal()
        exit(EXIT_FAILURE)
    }
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(EXIT_FAILURE)
}
