import Foundation
import CryptoKit

enum UpdateError: LocalizedError {
    case invalidRelease, missingPackage, invalidSignature, invalidApp, cannotInstall
    case modelDownload, launchFailed
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidRelease: return "无法识别 GitHub 正式版信息。"
        case .missingPackage: return "该版本尚未提供完整的签名更新包，请稍后再试。"
        case .invalidSignature: return "安装包大小、摘要或发布签名不匹配，已停止更新。"
        case .invalidApp: return "新版应用的版本、签名、运行环境或组件不符合要求。"
        case .cannotInstall: return "无法替换当前应用。请确认应用已移出磁盘映像，且你有权写入所在文件夹。"
        case .modelDownload: return "模型正在下载或校验，请等待完成后再更新。"
        case .launchFailed: return "更新助手未能就绪，已保留当前版本。"
        case .http(403), .http(429): return "GitHub 暂时限制了访问，请稍后再试。"
        case .http(404): return "GitHub 上暂时找不到该版本或安装包。"
        case .http(let status): return "GitHub 返回 HTTP \(status)，请稍后再试。"
        }
    }
}

struct UpdateRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let size: Int64
        let digest: String?
        let state: String
    }

    let tagName: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    var version: String { String(tagName.dropFirst()) }
    var fileName: String { "GerbeeTranslate-\(version)-arm64.dmg" }

    static func numbers(_ version: String) throws -> [Int] {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { throw UpdateError.invalidRelease }
        var result = [0, 0, 0]
        for (i, part) in parts.enumerated() {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = Int(part) else { throw UpdateError.invalidRelease }
            result[i] = value
        }
        return result
    }

    func compare(to current: String) throws -> ComparisonResult {
        guard !draft, !prerelease, tagName.first == "v" else { throw UpdateError.invalidRelease }
        let latest = try Self.numbers(version)
        let local = try Self.numbers(current)
        if latest == local { return .orderedSame }
        return local.lexicographicallyPrecedes(latest) ? .orderedDescending : .orderedAscending
    }

    func package() throws -> Asset {
        guard let image = assets.first(where: { $0.name == fileName && $0.state == "uploaded" }),
              (1...512 * 1024 * 1024).contains(image.size), image.digest?.hasPrefix("sha256:") == true,
              assets.contains(where: { $0.name == fileName + ".sig" && $0.state == "uploaded" && $0.size == 64 })
        else { throw UpdateError.missingPackage }
        return image
    }
}

actor UpdateInstaller {
    private static let signingKey = "xgiT+dYtdRGYDJ4dCxG+Ha6Zdf/lE27tapJXq1tzsCE="
    private let fm = FileManager.default
    private let installed: URL
    private var activeTransfer: URLSessionDownloadTask?

    init(installed: URL = Bundle.main.bundleURL) {
        self.installed = installed.resolvingSymlinksInPath()
    }

    static func session(delegate: URLSessionDelegate? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    static func checkResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.url?.scheme == "https",
              let host = http.url?.host,
              ["api.github.com", "github.com", "release-assets.githubusercontent.com",
               "objects.githubusercontent.com"].contains(host) else { throw UpdateError.invalidRelease }
        guard http.statusCode == 200 else { throw UpdateError.http(http.statusCode) }
    }

    static func verify(image: URL, signature: Data, asset: UpdateRelease.Asset) throws {
        let bytes = try Data(contentsOf: image, options: .mappedIfSafe)
        guard bytes.count == asset.size, signature.count == 64,
              "sha256:" + SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == asset.digest,
              let raw = Data(base64Encoded: signingKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              key.isValidSignature(signature, for: bytes) else { throw UpdateError.invalidSignature }
    }

    // Derive the asset URLs from a strictly numeric tag. Never follow URLs supplied in release text.
    private func download(_ release: UpdateRelease, to image: URL,
                          progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = try release.package()
        let base = URL(string: "https://github.com/Gerbeewang/GerbeeTranslate/releases/download")!
        let url = base.appendingPathComponent(release.tagName).appendingPathComponent(asset.name)
        let signatureFile = image.appendingPathExtension("sig")
        try await transfer(url.appendingPathExtension("sig"), to: signatureFile, limit: 64) { _ in }
        let signature = try Data(contentsOf: signatureFile)
        guard signature.count == 64 else { throw UpdateError.invalidSignature }
        try await transfer(url, to: image, limit: asset.size, progress: progress)
        try Task.checkCancellation()
        try Self.verify(image: image, signature: signature, asset: asset)
    }

    private func transfer(_ url: URL, to destination: URL, limit: Int64,
                          progress: @escaping @Sendable (Double) -> Void) async throws {
        defer { activeTransfer = nil }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { completion in
                let delegate = FileTransfer(partialURL: destination, limit: limit, validate: Self.checkResponse,
                                            progress: { progress(Double($0) / Double(limit)) }, completion: completion)
                let session = Self.session(delegate: delegate)
                let task = session.downloadTask(with: url)
                activeTransfer = task
                task.resume()
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            Task { await self.cancelTransfer() }
        }
    }

    private func cancelTransfer() { activeTransfer?.cancel() }

    func prepare(_ release: UpdateRelease, current: String,
                 progress: @escaping @Sendable (Double) -> Void,
                 staging: @MainActor @Sendable () throws -> Void) async throws -> URL {
        guard try release.compare(to: current) == .orderedDescending else { throw UpdateError.invalidRelease }
        let parent = installed.deletingLastPathComponent()
        guard installed.pathExtension == "app", !installed.path.hasPrefix("/Volumes/"),
              !installed.path.contains("/AppTranslocation/"), fm.isWritableFile(atPath: parent.path),
              fm.isExecutableFile(atPath: installed.appendingPathComponent("Contents/Helpers/UpdateHelper").path)
        else { throw UpdateError.cannotInstall }

        let temp = fm.temporaryDirectory.appendingPathComponent("GerbeeTranslate-\(UUID())")
        let stage = parent.appendingPathComponent(".GerbeeTranslate-\(UUID())")
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        let image = temp.appendingPathComponent(release.fileName)
        try await download(release, to: image, progress: progress)
        try Task.checkCancellation()
        try await staging()
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { throw UpdateError.cannotInstall }
        do {
            try extract(image: image, in: temp, to: stage, version: release.version)
            return stage
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    private func extract(image: URL, in temp: URL, to stage: URL, version: String) throws {
        let mount = temp.appendingPathComponent("mount")
        try fm.createDirectory(at: mount, withIntermediateDirectories: false)
        try run("hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path])
        defer {
            do { try run("hdiutil", ["detach", mount.path]) }
            catch { _ = try? run("hdiutil", ["detach", "-force", mount.path]) }
        }

        let source = mount.appendingPathComponent("GerbeeTranslate.app")
        let target = stage.appendingPathComponent("GerbeeTranslate.app")
        guard source.resolvingSymlinksInPath().path == mount.resolvingSymlinksInPath().appendingPathComponent("GerbeeTranslate.app").path,
              let bundle = Bundle(url: source),
              bundle.bundleIdentifier == "com.gerbee.GerbeeTranslate",
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
              let minimum = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String,
              let minimumVersion = try? UpdateRelease.numbers(minimum),
              ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
                majorVersion: minimumVersion[0], minorVersion: minimumVersion[1], patchVersion: minimumVersion[2]))
        else { throw UpdateError.invalidApp }
        try run("codesign", ["--verify", "--deep", "--strict", source.path])
        try run("ditto", [source.path, target.path])
        for executable in ["MacOS/GerbeeTranslate", "Helpers/OCRHelper", "Helpers/LLMHelper", "Helpers/UpdateHelper"] {
            guard fm.isExecutableFile(atPath: target.appendingPathComponent("Contents/" + executable).path)
            else { throw UpdateError.invalidApp }
        }
        try preserveSigningIdentity(of: target)
        try run("codesign", ["--verify", "--deep", "--strict", target.path])
    }

    // Only an existing locally signed development install may use its original identity.
    // Public ad-hoc installations never need a private code signing certificate.
    private func preserveSigningIdentity(of target: URL) throws {
        let local = "GerbeeTranslate Local Signing"
        let old = try run("codesign", ["-dvv", installed.path])
        if old.contains("Signature=adhoc") { return }
        if old.contains("Authority=\(local)\n"),
           try run("codesign", ["-dvv", target.path]).contains("Signature=adhoc") {
            for path in ["Contents/Frameworks", "Contents/Helpers"] {
                let children = try fm.contentsOfDirectory(at: target.appendingPathComponent(path),
                                                          includingPropertiesForKeys: [.isSymbolicLinkKey])
                for file in children where try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true {
                    try run("codesign", ["--force", "-s", local, "--timestamp=none", file.path])
                }
            }
            try run("codesign", ["--force", "-s", local, "--timestamp=none", target.path])
        }
        let requirements = try run("codesign", ["-dr-", installed.path])
        guard let line = requirements.split(separator: "\n").first(where: { $0.hasPrefix("designated => ") }) else {
            throw UpdateError.invalidApp
        }
        try run("codesign", ["--verify", "-R=" + line.dropFirst("designated => ".count), target.path])
    }

    @discardableResult
    private func run(_ command: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/" + command)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw command == "ditto" ? UpdateError.cannotInstall : UpdateError.invalidApp
        }
        return String(decoding: output, as: UTF8.self)
    }

    func handOff(stage: URL, version: String) throws {
        let helper = Process()
        helper.executableURL = installed.appendingPathComponent("Contents/Helpers/UpdateHelper")
        helper.arguments = [installed.path, stage.path, String(getpid()), version]
        let ready = Pipe()
        helper.standardOutput = ready
        helper.standardInput = FileHandle.nullDevice
        try helper.run()
        var descriptor = pollfd(fd: ready.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, 30_000) == 1 else {
            if helper.isRunning { helper.terminate() }
            throw UpdateError.launchFailed
        }
        let bytes = try ready.fileHandleForReading.read(upToCount: 6)
        guard bytes == Data("READY\n".utf8) else { throw UpdateError.launchFailed }
    }
}
