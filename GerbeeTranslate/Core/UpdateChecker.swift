import AppKit
import Combine

@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    @Published private(set) var isChecking = false
    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"

    private static let endpoint = URL(string: "https://api.github.com/repos/Gerbeewang/GerbeeTranslate/releases/latest")!
    private static let releases = URL(string: "https://github.com/Gerbeewang/GerbeeTranslate/releases")!

    private struct Release: Decodable {
        let tagName: String
        let draft: Bool
        let prerelease: Bool
    }

    private enum CheckError: LocalizedError {
        case invalidRelease
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .invalidRelease: return "无法识别正式版信息，请在 GitHub 上查看发布记录。"
            case .http(403), .http(429): return "GitHub 暂时限制了访问，请稍后再试。"
            case .http(404): return "未找到可用的正式版，请在 GitHub 上查看发布记录。"
            case .http(let status): return "GitHub 返回 HTTP \(status)，请稍后再试。"
            }
        }
    }

    private init() {}

    func check() {
        guard !isChecking else { return }
        isChecking = true
        Task {
            defer { isChecking = false }
            let alert = NSAlert()
            var link: URL?
            do {
                let release = try await latestRelease()
                let current = try Self.versionNumbers(currentVersion)
                let latest = try Self.versionNumbers(release.tagName)
                alert.informativeText = "当前版本 \(currentVersion) · GitHub 正式版 \(release.tagName)"
                if current.lexicographicallyPrecedes(latest) {
                    alert.messageText = "发现新版本 \(release.tagName)"
                    alert.addButton(withTitle: "前往 GitHub 下载")
                    alert.addButton(withTitle: "稍后")
                    link = Self.releases.appendingPathComponent("tag").appendingPathComponent(release.tagName)
                } else {
                    alert.messageText = current == latest ? "已是最新版本" : "当前版本高于 GitHub 正式版"
                    alert.addButton(withTitle: "好")
                }
            } catch {
                alert.alertStyle = .warning
                alert.messageText = "检查更新失败"
                alert.informativeText = "当前版本 \(currentVersion)\n\(error.localizedDescription)"
                alert.addButton(withTitle: "查看发布记录")
                alert.addButton(withTitle: "关闭")
                link = Self.releases
            }
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn, let link {
                NSWorkspace.shared.open(link)
            }
        }
    }

    private func latestRelease() async throws -> Release {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = 25
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("GerbeeTranslate/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CheckError.invalidRelease }
        guard http.statusCode == 200 else { throw CheckError.http(http.statusCode) }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let release = try? decoder.decode(Release.self, from: data),
              !release.draft, !release.prerelease else { throw CheckError.invalidRelease }
        return release
    }

    // GitHub tags use v1.2.3, while CFBundleShortVersionString omits the prefix.
    private static func versionNumbers(_ version: String) throws -> [Int] {
        let digits = version.hasPrefix("v") || version.hasPrefix("V") ? version.dropFirst() : version[...]
        let parts = digits.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { throw CheckError.invalidRelease }
        var numbers = [0, 0, 0]
        for (index, part) in parts.enumerated() {
            guard part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = Int(part) else { throw CheckError.invalidRelease }
            numbers[index] = value
        }
        return numbers
    }
}
