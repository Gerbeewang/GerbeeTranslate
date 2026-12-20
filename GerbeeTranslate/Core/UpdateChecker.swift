import SwiftUI

@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    enum Phase {
        case idle, checking, downloading, installing
        var title: String {
            switch self {
            case .idle: "检查更新"
            case .checking: "正在检查…"
            case .downloading: "正在下载…"
            case .installing: "正在安装…"
            }
        }
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var progress = 0.0
    var isChecking: Bool { phase != .idle }
    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"

    private static let endpoint = URL(string: "https://api.github.com/repos/Gerbeewang/GerbeeTranslate/releases/latest")!
    private static let releases = URL(string: "https://github.com/Gerbeewang/GerbeeTranslate/releases")!
    private var operation: Task<Void, Never>?
    private var panel: NSPanel?

    private init() {}

    func check() {
        guard !isChecking else {
            panel?.makeKeyAndOrderFront(nil)
            return
        }
        phase = .checking
        operation = Task {
            defer {
                operation = nil
                closeProgress()
                phase = .idle
            }
            do {
                let release = try await latestRelease()
                let comparison = try release.compare(to: currentVersion)
                let alert = NSAlert()
                alert.informativeText = "当前版本 \(currentVersion) · GitHub 正式版 \(release.tagName)"
                NSApp.activate(ignoringOtherApps: true)
                guard comparison == .orderedDescending else {
                    alert.messageText = comparison == .orderedSame ? "已是最新版本" : "当前版本高于 GitHub 正式版"
                    alert.addButton(withTitle: "好")
                    alert.runModal()
                    return
                }

                let package = try release.package()
                let size = ByteCountFormatter.string(fromByteCount: package.size, countStyle: .file)
                alert.messageText = "发现新版本 \(release.tagName)"
                alert.informativeText = "当前版本 \(currentVersion) · 下载大小 \(size)\n\n更新完成后将自动重启 GerbeeTranslate。已安装的模型、设置和快捷键都会保留。"
                alert.addButton(withTitle: "一键更新")
                alert.addButton(withTitle: "稍后").keyEquivalent = "\u{1b}"
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                try await install(release)
            } catch {
                guard !Task.isCancelled else { return }
                closeProgress()
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = phase == .checking ? "检查更新失败" : "未能完成更新"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "好")
                alert.addButton(withTitle: "查看发布记录")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(Self.releases) }
            }
        }
    }

    private func latestRelease() async throws -> UpdateRelease {
        let session = UpdateInstaller.session()
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("GerbeeTranslate/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        try UpdateInstaller.checkResponse(response)

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let release = try? decoder.decode(UpdateRelease.self, from: data) else { throw UpdateError.invalidRelease }
        return release
    }

    private func install(_ release: UpdateRelease) async throws {
        let installer = UpdateInstaller()
        phase = .downloading
        guard !DownloadManager.shared.hasActiveDownloads else { throw UpdateError.modelDownload }
        progress = 0
        let window = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "更新 GerbeeTranslate"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.contentView = NSHostingView(rootView: UpdateProgressView(checker: self, tag: release.tagName))
        window.center()
        window.makeKeyAndOrderFront(nil)
        panel = window

        let stage = try await installer.prepare(release, current: currentVersion) { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.phase == .downloading else { return }
                self.progress = max(self.progress, fraction)
            }
        } staging: {
            try Task.checkCancellation()
            self.phase = .installing
        }
        do {
            guard !DownloadManager.shared.hasActiveDownloads else { throw UpdateError.modelDownload }
            try await installer.handOff(stage: stage, version: release.version)
        } catch {
            try? FileManager.default.removeItem(at: stage)
            throw error
        }
        AppPaths.log("update verified \(currentVersion) -> \(release.version), restarting")
        NSApp.terminate(nil)
    }

    func cancel() {
        if phase == .downloading { operation?.cancel() }
    }

    private func closeProgress() {
        panel?.close()
        panel = nil
    }
}

private struct UpdateProgressView: View {
    @ObservedObject var checker: UpdateChecker
    let tag: String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text("GerbeeTranslate \(tag)").font(.headline)
                    Text(checker.phase == .installing ? "正在准备安装，完成后将自动重启" : "正在下载并验证更新包")
                        .foregroundStyle(.secondary)
                }
            }
            ProgressView(value: checker.phase == .installing ? nil : checker.progress)
                .progressViewStyle(.linear)
            HStack {
                if checker.phase == .downloading {
                    Text(checker.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                }
                Spacer()
                Button("取消") { checker.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(checker.phase != .downloading)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
