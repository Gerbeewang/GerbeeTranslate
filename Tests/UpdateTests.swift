import Foundation
import CryptoKit

private final class MockState: @unchecked Sendable {
    private let lock = NSLock()
    private var _handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
    private var _requests: [URL] = []

    func reset(_ handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        defer { lock.unlock() }
        _handler = handler
        _requests = []
    }

    func record(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        _requests.append(url)
    }

    func requests() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    func handle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        lock.lock()
        let handler = _handler
        lock.unlock()
        guard let handler else { throw URLError(.badServerResponse) }
        return try handler(request)
    }
}

private let mockState = MockState()

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let url = request.url { mockState.record(url) }
        do {
            let (response, data) = try mockState.handle(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class SourceTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [UpdateSource] = []
    func append(_ source: UpdateSource) {
        lock.lock()
        defer { lock.unlock() }
        _events.append(source)
    }
    func events() -> [UpdateSource] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }
}

// Pass a signed release image and its .sig sibling. No installation or network access.
@main
struct UpdateTests {
    static func reject(_ body: () throws -> Void) {
        do { try body(); fatalError("Expected rejection") }
        catch is UpdateError { return }
        catch { fatalError("Unexpected failure: \(error)") }
    }

    static func rejectAsync(_ body: @Sendable () async throws -> Void) async {
        do { try await body(); fatalError("Expected rejection") }
        catch is UpdateError { return }
        catch { fatalError("Unexpected failure: \(error)") }
    }

    static func httpResponse(_ url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    static func main() async throws {
        let image = URL(fileURLWithPath: CommandLine.arguments[1])
        let signature = try Data(contentsOf: image.appendingPathExtension("sig"))
        let data = try Data(contentsOf: image)
        let rawSHA = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let digest = "sha256:" + rawSHA
        let asset = UpdateRelease.Asset(name: image.lastPathComponent, size: Int64(data.count), digest: digest, state: "uploaded")
        let sig = UpdateRelease.Asset(name: asset.name + ".sig", size: Int64(signature.count), digest: nil, state: "uploaded")
        let version = image.lastPathComponent
            .replacingOccurrences(of: "GerbeeTranslate-", with: "")
            .replacingOccurrences(of: "-universal.dmg", with: "")
            .replacingOccurrences(of: "-arm64.dmg", with: "")
        precondition(version != image.lastPathComponent)
        let tag = "v" + version
        let sumsText = "\(rawSHA)  \(asset.name)\n0000000000000000000000000000000000000000000000000000000000000000  ignored.txt\n"
        let sumsData = Data(sumsText.utf8)

        func release(_ tag: String, draft: Bool = false, preview: Bool = false) -> UpdateRelease {
            UpdateRelease(tagName: tag, draft: draft, prerelease: preview, assets: [asset, sig])
        }

        // 1) Original version ordering, invalid tags, draft/prerelease, signature & SHA-256 tests.
        let newer = try release("v1.10.1").compare(to: "1.9.9")
        let older = try release("v1.1.0").compare(to: "1.1.1")
        let same = try release("v1.2.0").compare(to: "1.2")
        precondition(newer == .orderedDescending && older == .orderedAscending && same == .orderedSame)
        for badTag in ["v", "v1..2", "v1.1.0-beta", "v../1", "v1.2.3/other", "v1.0.0.1"] {
            reject { _ = try release(badTag).compare(to: "1.0") }
        }
        reject { _ = try release("v9.0.0", draft: true).compare(to: "1.0") }
        reject { _ = try release("v9.0.0", preview: true).compare(to: "1.0") }
        reject { _ = try release("v0.0.0").package() }
        reject { _ = try UpdateRelease(tagName: tag, draft: false, prerelease: false, assets: [asset]).package() }
        let valid = try release(tag).package()
        try UpdateInstaller.verify(image: image, signature: signature, asset: valid, expectedSHA256: rawSHA, requireChecksum: true)
        // Asset naming: universal preferred, legacy -arm64 fallback, never pick unsigned/wrong-arch-only names.
        if asset.name.hasSuffix("-universal.dmg") {
            let legacyAlias = UpdateRelease.Asset(name: asset.name.replacingOccurrences(of: "-universal", with: "-arm64"),
                                                  size: asset.size, digest: asset.digest, state: "uploaded")
            let legacySig = UpdateRelease.Asset(name: legacyAlias.name + ".sig", size: 64, digest: nil, state: "uploaded")
            let both = try UpdateRelease(tagName: tag, draft: false, prerelease: false,
                                         assets: [legacyAlias, legacySig, asset, sig]).package()
            precondition(both.name == asset.name)
            let legacyOnly = try UpdateRelease(tagName: tag, draft: false, prerelease: false,
                                               assets: [legacyAlias, legacySig]).package()
            precondition(legacyOnly.name == legacyAlias.name)
        }
        let x64Only = UpdateRelease.Asset(name: "GerbeeTranslate-\(version)-x86_64.dmg",
                                          size: asset.size, digest: asset.digest, state: "uploaded")
        let x64Sig = UpdateRelease.Asset(name: x64Only.name + ".sig", size: 64, digest: nil, state: "uploaded")
        reject { _ = try UpdateRelease(tagName: tag, draft: false, prerelease: false,
                                       assets: [x64Only, x64Sig]).package() }
        var invalidSig = signature
        invalidSig[0] ^= 1
        reject { try UpdateInstaller.verify(image: image, signature: invalidSig, asset: valid) }
        let wrongDigestAsset = UpdateRelease.Asset(name: asset.name, size: asset.size, digest: "sha256:0000", state: "uploaded")
        reject { try UpdateInstaller.verify(image: image, signature: signature, asset: wrongDigestAsset) }
        let noDigestAsset = UpdateRelease.Asset(name: asset.name, size: asset.size, digest: nil, state: "uploaded")
        reject { try UpdateInstaller.verify(image: image, signature: signature, asset: noDigestAsset, expectedSHA256: nil, requireChecksum: true) }
        reject { try UpdateInstaller.verify(image: image, signature: signature, asset: valid, expectedSHA256: String(repeating: "0", count: 64), requireChecksum: true) }

        // 2) Mirror latest.json decoding and SHA256SUMS parsing.
        let mirrorJSON = Data("""
        {
          "tag_name": "\(tag)",
          "mirror_source": "gerbee-mirror",
          "assets": [
            { "name": "\(asset.name)", "size": \(data.count), "sha256": "\(rawSHA)" },
            { "name": "\(sig.name)", "size": \(signature.count), "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
            { "name": "SHA256SUMS.txt", "size": \(sumsData.count), "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" }
          ]
        }
        """.utf8)
        let decodedMirror = try UpdateRelease.decode(from: mirrorJSON, source: .mirror)
        precondition(decodedMirror.tagName == tag && !decodedMirror.draft && !decodedMirror.prerelease)
        precondition(decodedMirror.hasChecksumFile)
        let mirrorPackage = try decodedMirror.package()
        precondition(mirrorPackage.normalizedDigest == digest)
        let parsedSums = UpdateRelease.parseSHA256Sums("# comment\n\(rawSHA) *\(asset.name)\n")
        precondition(parsedSums[asset.name] == rawSHA)

        // 3) Strict host/scheme response validation.
        try UpdateInstaller.checkResponse(httpResponse(UpdateInstaller.mirrorEndpoint, status: 200), source: .mirror)
        reject { try UpdateInstaller.checkResponse(httpResponse(URL(string: "http://evil.example:18888/mirror/Gerbeewang/GerbeeTranslate/latest.json")!, status: 200), source: .mirror) }
        reject { try UpdateInstaller.checkResponse(httpResponse(URL(string: "http://www.gerbee.top:18888/other/latest.json")!, status: 200), source: .mirror) }
        reject { try UpdateInstaller.checkResponse(httpResponse(URL(string: "http://api.github.com/repos/Gerbeewang/GerbeeTranslate/releases/latest")!, status: 200), source: .github) }

        // 4) Candidate list rule: mirror check must never re-try GitHub.
        precondition(UpdateInstaller.downloadCandidates(initialSource: .github) == [.github, .mirror])
        precondition(UpdateInstaller.downloadCandidates(initialSource: .mirror) == [.mirror])

        // 5) Check update: GitHub 500 -> mirror fallback.
        mockState.reset { req in
            if req.url?.host == "api.github.com" {
                return (httpResponse(req.url!, status: 500), Data())
            }
            return (httpResponse(req.url!, status: 200), mirrorJSON)
        }
        let fallbackCheck = try await UpdateInstaller.fetchLatestRelease(currentVersion: "1.0.0", protocolClasses: [MockURLProtocol.self])
        precondition(fallbackCheck.source == .mirror && fallbackCheck.release.tagName == tag)
        precondition(mockState.requests().contains(where: { $0.host == "api.github.com" }))
        precondition(mockState.requests().contains(where: { $0.host == "www.gerbee.top" }))

        // 6) Check update: GitHub 10s timeout -> mirror fallback.
        mockState.reset { req in
            if req.url?.host == "api.github.com" {
                throw URLError(.timedOut)
            }
            return (httpResponse(req.url!, status: 200), mirrorJSON)
        }
        let timeoutCheck = try await UpdateInstaller.fetchLatestRelease(currentVersion: "1.0.0", protocolClasses: [MockURLProtocol.self])
        precondition(timeoutCheck.source == .mirror && timeoutCheck.release.tagName == tag)

        // 7) Check update: both sources fail -> dualSourceFailed.
        mockState.reset { req in
            if req.url?.host == "api.github.com" {
                return (httpResponse(req.url!, status: 403), Data())
            }
            throw URLError(.cannotConnectToHost)
        }
        do {
            _ = try await UpdateInstaller.fetchLatestRelease(currentVersion: "1.0.0", protocolClasses: [MockURLProtocol.self])
            fatalError("Expected dualSourceFailed")
        } catch let error as UpdateError {
            guard case .dualSourceFailed = error else { fatalError("Unexpected UpdateError: \(error)") }
            let desc = error.localizedDescription
            precondition(desc.contains("GitHub") && desc.contains("国内镜像站"))
        }

        // 8) Download: GitHub check succeeded, GitHub download fails -> mirror fallback succeeds.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("gt-update-test-\(UUID())")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let installer = UpdateInstaller(installed: tempDir, protocolClasses: [MockURLProtocol.self])
        let tracker = SourceTracker()
        mockState.reset { req in
            let url = req.url!
            if url.host == "github.com" {
                return (httpResponse(url, status: 502), Data())
            }
            if url.lastPathComponent == asset.name + ".sig" { return (httpResponse(url, status: 200), signature) }
            if url.lastPathComponent == asset.name { return (httpResponse(url, status: 200), data) }
            if url.lastPathComponent == "SHA256SUMS.txt" { return (httpResponse(url, status: 200), sumsData) }
            return (httpResponse(url, status: 404), Data())
        }
        let downloadedFrom = try await installer.download(
            decodedMirror, initialSource: .github, to: tempDir.appendingPathComponent("fallback.dmg"),
            onSourceChange: { tracker.append($0) }, progress: { _ in }
        )
        precondition(downloadedFrom == .mirror && tracker.events() == [.mirror])

        // 9) Download: Mirror check source -> never touches GitHub!
        let mirrorOnlyTarget = tempDir.appendingPathComponent("mirror-only.dmg")
        mockState.reset { req in
            let url = req.url!
            if url.lastPathComponent == asset.name + ".sig" { return (httpResponse(url, status: 200), signature) }
            if url.lastPathComponent == asset.name { return (httpResponse(url, status: 200), data) }
            if url.lastPathComponent == "SHA256SUMS.txt" { return (httpResponse(url, status: 200), sumsData) }
            return (httpResponse(url, status: 404), Data())
        }
        let mirrorOnlyFrom = try await installer.download(
            decodedMirror, initialSource: .mirror, to: mirrorOnlyTarget, progress: { _ in }
        )
        precondition(mirrorOnlyFrom == .mirror)
        precondition(mockState.requests().allSatisfy { $0.host == "www.gerbee.top" })

        // 10) Download: Mirror SHA-256 mismatch -> strictly rejected & temp file removed.
        let badHashTarget = tempDir.appendingPathComponent("bad-hash.dmg")
        let badSums = Data("\(String(repeating: "f", count: 64))  \(asset.name)\n".utf8)
        mockState.reset { req in
            let url = req.url!
            if url.lastPathComponent == asset.name + ".sig" { return (httpResponse(url, status: 200), signature) }
            if url.lastPathComponent == asset.name { return (httpResponse(url, status: 200), data) }
            if url.lastPathComponent == "SHA256SUMS.txt" { return (httpResponse(url, status: 200), badSums) }
            return (httpResponse(url, status: 404), Data())
        }
        await rejectAsync {
            _ = try await installer.download(decodedMirror, initialSource: .mirror, to: badHashTarget, progress: { _ in })
        }
        precondition(!FileManager.default.fileExists(atPath: badHashTarget.path))
        precondition(!FileManager.default.fileExists(atPath: badHashTarget.appendingPathExtension("sig").path))

        print("PASS \(version): numeric ordering, invalid tags, mirror decoding, SHA256SUMS, ATS host validation, GitHub->mirror check/download fallback, mirror-only download, bad checksum rejection, Ed25519 signature")
    }
}
