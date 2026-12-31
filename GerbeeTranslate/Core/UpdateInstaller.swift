import Foundation
import CryptoKit

enum UpdateSource: String, Sendable, Equatable {
    case github
    case mirror

    var displayName: String {
        switch self {
        case .github: "GitHub"
        case .mirror: "国内镜像站"
        }
    }
}

enum UpdateError: LocalizedError {
    case invalidRelease, missingPackage, invalidSignature, missingChecksum, invalidApp, cannotInstall
    case modelDownload, launchFailed
    case http(Int, source: UpdateSource)
    case dualSourceFailed(github: String, mirror: String)

    var errorDescription: String? {
        switch self {
        case .invalidRelease: return "无法识别正式版信息。"
        case .missingPackage: return "该版本尚未提供完整的签名更新包，请稍后再试。"
        case .invalidSignature: return "安装包大小、摘要或发布签名不匹配，已停止更新。"
        case .missingChecksum: return "未能获取安装包 SHA-256 校验信息，已停止更新。"
        case .invalidApp: return "新版应用的版本、签名、运行环境或组件不符合要求。"
        case .cannotInstall: return "无法替换当前应用。请确认应用已移出磁盘映像，且你有权写入所在文件夹。"
        case .modelDownload: return "模型正在下载或校验，请等待完成后再更新。"
        case .launchFailed: return "更新助手未能就绪，已保留当前版本。"
        case .http(403, let source), .http(429, let source):
            return "\(source.displayName)暂时限制了访问，请稍后再试。"
        case .http(404, let source):
            return "\(source.displayName)上暂时找不到该版本或安装包。"
        case .http(let status, let source):
            return "\(source.displayName)返回 HTTP \(status)，请稍后再试。"
        case .dualSourceFailed(let github, let mirror):
            return "GitHub 与国内镜像站均无法获取更新。\n\n• GitHub：\(github)\n• 国内镜像站：\(mirror)"
        }
    }
}

struct UpdateRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let size: Int64
        let digest: String?
        let state: String
        let sha256: String?

        init(name: String, size: Int64, digest: String?, state: String, sha256: String? = nil) {
            self.name = name
            self.size = size
            self.digest = digest
            self.state = state
            self.sha256 = sha256
        }

        private enum CodingKeys: String, CodingKey {
            case name, size, digest, state, sha256
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            size = try container.decode(Int64.self, forKey: .size)
            digest = try container.decodeIfPresent(String.self, forKey: .digest)
            sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
            state = try container.decodeIfPresent(String.self, forKey: .state) ?? "uploaded"
        }

        var normalizedDigest: String? {
            if let digest, Self.isValidDigestPrefixed(digest) { return digest.lowercased() }
            if let sha256, Self.isValidHexSHA256(sha256) { return "sha256:" + sha256.lowercased() }
            return nil
        }

        static func isValidHexSHA256(_ value: String) -> Bool {
            value.count == 64 && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }
        }

        static func isValidDigestPrefixed(_ value: String) -> Bool {
            guard value.lowercased().hasPrefix("sha256:") else { return false }
            return isValidHexSHA256(String(value.dropFirst("sha256:".count)))
        }
    }

    let tagName: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
    let mirrorSource: String?

    init(tagName: String, draft: Bool, prerelease: Bool, assets: [Asset], mirrorSource: String? = nil) {
        self.tagName = tagName
        self.draft = draft
        self.prerelease = prerelease
        self.assets = assets
        self.mirrorSource = mirrorSource
    }

    private enum CodingKeys: String, CodingKey {
        case tagName, draft, prerelease, assets, mirrorSource
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tagName = try container.decode(String.self, forKey: .tagName)
        mirrorSource = try container.decodeIfPresent(String.self, forKey: .mirrorSource)
        if mirrorSource != nil {
            draft = try container.decodeIfPresent(Bool.self, forKey: .draft) ?? false
            prerelease = try container.decodeIfPresent(Bool.self, forKey: .prerelease) ?? false
        } else {
            draft = try container.decode(Bool.self, forKey: .draft)
            prerelease = try container.decode(Bool.self, forKey: .prerelease)
        }
        assets = try container.decode([Asset].self, forKey: .assets)
    }

    static func decode(from data: Data, source: UpdateSource) throws -> UpdateRelease {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let release = try? decoder.decode(UpdateRelease.self, from: data) else {
            throw UpdateError.invalidRelease
        }
        if source == .mirror && release.mirrorSource != "gerbee-mirror" {
            // Still tolerate mirror JSON matching the repo metadata layout if tag/assets are valid.
            guard release.tagName.first == "v", !release.assets.isEmpty else {
                throw UpdateError.invalidRelease
            }
        }
        return release
    }

    static func parseSHA256Sums(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            guard Asset.isValidHexSHA256(hash) else { continue }
            var name = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") { name.removeFirst() }
            let fileName = (name as NSString).lastPathComponent
            if !fileName.isEmpty { result[fileName] = hash }
        }
        return result
    }

    var version: String { String(tagName.dropFirst()) }
    var fileName: String { "GerbeeTranslate-\(version)-universal.dmg" }

    // Older releases published only GerbeeTranslate-<version>-arm64.dmg.
    // Accept it as a fallback when a release does not carry the universal asset
    // (for example when checking a release published before Universal packages existed).
    var packageCandidates: [String] {
        ["GerbeeTranslate-\(version)-universal.dmg", "GerbeeTranslate-\(version)-arm64.dmg"]
    }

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
        for name in packageCandidates {
            guard let image = assets.first(where: { $0.name == name && $0.state == "uploaded" }),
                  (1...512 * 1024 * 1024).contains(image.size), image.normalizedDigest != nil,
                  assets.contains(where: { $0.name == name + ".sig" && $0.state == "uploaded" && $0.size == 64 })
            else { continue }
            return image
        }
        throw UpdateError.missingPackage
    }

    var hasChecksumFile: Bool {
        assets.contains { $0.name == "SHA256SUMS.txt" && $0.state == "uploaded" && $0.size > 0 }
    }
}

actor UpdateInstaller {
    static let githubEndpoint = URL(string: "https://api.github.com/repos/Gerbeewang/GerbeeTranslate/releases/latest")!
    static let mirrorBase = URL(string: "http://www.gerbee.top:18888/mirror/Gerbeewang/GerbeeTranslate")!
    static let mirrorEndpoint = mirrorBase.appendingPathComponent("latest.json")
    static let mirrorPortal = URL(string: "http://www.gerbee.top:18888/mirror/")!
    static let releasesPage = URL(string: "https://github.com/Gerbeewang/GerbeeTranslate/releases")!
    static let checkTimeout: TimeInterval = 10
    static let downloadRequestTimeout: TimeInterval = 10

    private static let signingKey = "xgiT+dYtdRGYDJ4dCxG+Ha6Zdf/lE27tapJXq1tzsCE="
    private let fm = FileManager.default
    private let installed: URL
    private let protocolClasses: [AnyClass]?
    private var activeTransfer: URLSessionDownloadTask?

    init(installed: URL = Bundle.main.bundleURL, protocolClasses: [AnyClass]? = nil) {
        self.installed = installed.resolvingSymlinksInPath()
        self.protocolClasses = protocolClasses
    }

    static func session(delegate: URLSessionDelegate? = nil,
                        requestTimeout: TimeInterval = downloadRequestTimeout,
                        resourceTimeout: TimeInterval = 600,
                        protocolClasses: [AnyClass]? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    static func checkResponse(_ response: URLResponse, source: UpdateSource = .github) throws {
        guard let http = response as? HTTPURLResponse, let url = http.url else {
            throw UpdateError.invalidRelease
        }
        switch source {
        case .github:
            guard url.scheme == "https", let host = url.host,
                  ["api.github.com", "github.com", "release-assets.githubusercontent.com",
                   "objects.githubusercontent.com"].contains(host) else {
                throw UpdateError.invalidRelease
            }
        case .mirror:
            let validScheme = (url.scheme == "http" && url.port == 18888) ||
                (url.scheme == "https" && (url.port == nil || url.port == 443 || url.port == 18888))
            guard validScheme, url.host == "www.gerbee.top",
                  url.path.hasPrefix("/mirror/Gerbeewang/GerbeeTranslate/") else {
                throw UpdateError.invalidRelease
            }
        }
        guard http.statusCode == 200 else { throw UpdateError.http(http.statusCode, source: source) }
    }

    static func downloadCandidates(initialSource: UpdateSource) -> [UpdateSource] {
        initialSource == .mirror ? [.mirror] : [.github, .mirror]
    }

    static func assetURL(for release: UpdateRelease, name: String, source: UpdateSource) -> URL {
        switch source {
        case .github:
            return URL(string: "https://github.com/Gerbeewang/GerbeeTranslate/releases/download")!
                .appendingPathComponent(release.tagName)
                .appendingPathComponent(name)
        case .mirror:
            return mirrorBase
                .appendingPathComponent("releases")
                .appendingPathComponent(release.tagName)
                .appendingPathComponent(name)
        }
    }

    static func fetchLatestRelease(currentVersion: String,
                                   protocolClasses: [AnyClass]? = nil,
                                   timeout: TimeInterval = checkTimeout) async throws -> (release: UpdateRelease, source: UpdateSource) {
        let githubError: Error
        do {
            let release = try await fetchMetadata(from: githubEndpoint, source: .github,
                                                  currentVersion: currentVersion,
                                                  timeout: timeout, protocolClasses: protocolClasses)
            return (release, .github)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            githubError = error
        }

        do {
            let release = try await fetchMetadata(from: mirrorEndpoint, source: .mirror,
                                                  currentVersion: currentVersion,
                                                  timeout: timeout, protocolClasses: protocolClasses)
            return (release, .mirror)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw UpdateError.dualSourceFailed(
                github: githubError.localizedDescription,
                mirror: error.localizedDescription
            )
        }
    }

    private static func fetchMetadata(from url: URL, source: UpdateSource,
                                      currentVersion: String, timeout: TimeInterval,
                                      protocolClasses: [AnyClass]?) async throws -> UpdateRelease {
        let session = session(requestTimeout: timeout, resourceTimeout: timeout, protocolClasses: protocolClasses)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue(source == .github ? "application/vnd.github+json" : "application/json",
                         forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("GerbeeTranslate/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        try checkResponse(response, source: source)
        let release = try UpdateRelease.decode(from: data, source: source)
        _ = try release.compare(to: currentVersion)
        return release
    }

    static func sha256Hex(of file: URL) throws -> String {
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func verify(image: URL, signature: Data, asset: UpdateRelease.Asset,
                       expectedSHA256: String? = nil, requireChecksum: Bool = false) throws {
        let bytes = try Data(contentsOf: image, options: .mappedIfSafe)
        guard bytes.count == asset.size else { throw UpdateError.invalidSignature }
        let actualDigest = "sha256:" + SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined()
        let checksumDigest: String?
        if let expectedSHA256 {
            guard UpdateRelease.Asset.isValidHexSHA256(expectedSHA256) else { throw UpdateError.missingChecksum }
            checksumDigest = "sha256:" + expectedSHA256.lowercased()
        } else {
            checksumDigest = nil
        }
        let assetDigest = asset.normalizedDigest
        if requireChecksum && checksumDigest == nil && assetDigest == nil {
            throw UpdateError.missingChecksum
        }
        if let rawDigest = asset.digest {
            guard UpdateRelease.Asset.isValidDigestPrefixed(rawDigest),
                  actualDigest == rawDigest.lowercased() else { throw UpdateError.invalidSignature }
        }
        if let rawSHA256 = asset.sha256 {
            guard UpdateRelease.Asset.isValidHexSHA256(rawSHA256),
                  actualDigest == "sha256:" + rawSHA256.lowercased() else { throw UpdateError.invalidSignature }
        }
        if let checksumDigest, actualDigest != checksumDigest { throw UpdateError.invalidSignature }
        guard signature.count == 64,
              let raw = Data(base64Encoded: signingKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              key.isValidSignature(signature, for: bytes) else { throw UpdateError.invalidSignature }
    }

    static func fetchExpectedSHA256(for release: UpdateRelease, asset: UpdateRelease.Asset,
                                    initialSource: UpdateSource, downloadSource: UpdateSource,
                                    protocolClasses: [AnyClass]? = nil) async -> String? {
        if release.hasChecksumFile {
            let candidates: [(UpdateSource, TimeInterval)] = initialSource == .mirror
                ? [(.mirror, 10)]
                : [(.github, downloadSource == .mirror ? 5 : 10), (.mirror, 10)]
            for (source, timeout) in candidates {
                let url = assetURL(for: release, name: "SHA256SUMS.txt", source: source)
                let session = session(requestTimeout: timeout, resourceTimeout: timeout, protocolClasses: protocolClasses)
                defer { session.finishTasksAndInvalidate() }
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                guard let (data, response) = try? await session.data(for: request),
                      (try? checkResponse(response, source: source)) != nil,
                      let text = String(data: data, encoding: .utf8),
                      let hash = UpdateRelease.parseSHA256Sums(text)[asset.name] else {
                    continue
                }
                return hash
            }
        }
        if let digest = asset.normalizedDigest {
            return String(digest.dropFirst("sha256:".count))
        }
        return nil
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    // Derive the asset URLs from a strictly numeric tag. Never follow URLs supplied in release text.
    func download(_ release: UpdateRelease, initialSource: UpdateSource, to image: URL,
                  onSourceChange: (@Sendable (UpdateSource) -> Void)? = nil,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> UpdateSource {
        let asset = try release.package()
        let signatureFile = image.appendingPathExtension("sig")
        let candidates = Self.downloadCandidates(initialSource: initialSource)
        var lastError: Error = UpdateError.missingPackage

        for (index, source) in candidates.enumerated() {
            try Task.checkCancellation()
            if index > 0 { onSourceChange?(source) }
            try? fm.removeItem(at: signatureFile)
            try? fm.removeItem(at: image)
            progress(0)

            let imageURL = Self.assetURL(for: release, name: asset.name, source: source)
            let signatureURL = Self.assetURL(for: release, name: asset.name + ".sig", source: source)
            do {
                try await transfer(signatureURL, to: signatureFile, limit: 64, source: source) { _ in }
                let signature = try Data(contentsOf: signatureFile)
                guard signature.count == 64 else { throw UpdateError.invalidSignature }
                try await transfer(imageURL, to: image, limit: asset.size, source: source, progress: progress)
                try Task.checkCancellation()
                let expectedSHA256 = await Self.fetchExpectedSHA256(
                    for: release, asset: asset, initialSource: initialSource,
                    downloadSource: source, protocolClasses: protocolClasses
                )
                try Task.checkCancellation()
                try Self.verify(image: image, signature: signature, asset: asset,
                                expectedSHA256: expectedSHA256, requireChecksum: source == .mirror)
                return source
            } catch {
                try? fm.removeItem(at: signatureFile)
                try? fm.removeItem(at: image)
                if Self.isCancellation(error) { throw CancellationError() }
                // Never fall back to another source when a downloaded package fails cryptographic verification.
                if let updateError = error as? UpdateError {
                    switch updateError {
                    case .invalidSignature, .missingChecksum: throw updateError
                    default: break
                    }
                }
                lastError = error
            }
        }
        throw lastError
    }

    private func transfer(_ url: URL, to destination: URL, limit: Int64, source: UpdateSource,
                          progress: @escaping @Sendable (Double) -> Void) async throws {
        defer { activeTransfer = nil }
        let protocolClasses = self.protocolClasses
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { completion in
                let delegate = FileTransfer(
                    partialURL: destination,
                    limit: limit,
                    validate: { try Self.checkResponse($0, source: source) },
                    progress: { progress(Double($0) / Double(limit)) },
                    completion: completion
                )
                let session = Self.session(delegate: delegate,
                                           requestTimeout: Self.downloadRequestTimeout,
                                           resourceTimeout: 600,
                                           protocolClasses: protocolClasses)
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

    func prepare(_ release: UpdateRelease, source: UpdateSource = .github, current: String,
                 onSourceChange: (@Sendable (UpdateSource) -> Void)? = nil,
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
        let image = temp.appendingPathComponent((try release.package()).name)
        _ = try await download(release, initialSource: source, to: image,
                               onSourceChange: onSourceChange, progress: progress)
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
