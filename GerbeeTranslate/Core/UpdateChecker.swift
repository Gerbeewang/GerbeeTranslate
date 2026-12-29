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
    @Published private(set) var source = UpdateSource.github
    @Published private(set) var statusMessage = ""
    var isChecking: Bool { phase != .idle }
    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"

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
                statusMessage = ""
            }
            do {
                let (release, checkSource) = try await UpdateInstaller.fetchLatestRelease(currentVersion: currentVersion)
                source = checkSource
                let comparison = try release.compare(to: currentVersion)
                let alert = NSAlert()
                alert.informativeText = "当前版本 \(currentVersion) · 来源：\(checkSource.displayName) · 正式版 \(release.tagName)"
                NSApp.activate(ignoringOtherApps: true)
                guard comparison == .orderedDescending else {
                    alert.messageText = comparison == .orderedSame ? "已是最新版本" : "当前版本高于正式版"
                    alert.addButton(withTitle: "好")
                    alert.runModal()
                    return
                }

                let package = try release.package()
                let size = ByteCountFormatter.string(fromByteCount: package.size, countStyle: .file)
                alert.messageText = "发现新版本 \(release.tagName)"
                alert.informativeText = "当前版本 \(currentVersion) · 来源：\(checkSource.displayName) · 下载大小 \(size)\n\n更新完成后将自动重启 GerbeeTranslate。已安装的模型、设置和快捷键都会保留。"
                alert.addButton(withTitle: "一键更新")
                alert.addButton(withTitle: "稍后").keyEquivalent = "\u{1b}"
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                try await install(release, source: checkSource)
            } catch {
                guard !Task.isCancelled else { return }
                closeProgress()
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = phase == .checking ? "检查更新失败" : "未能完成更新"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "好")
                alert.addButton(withTitle: "查看 GitHub 发布")
                alert.addButton(withTitle: "打开国内镜像站")
                NSApp.activate(ignoringOtherApps: true)
                let response = alert.runModal()
                if response == .alertSecondButtonReturn {
                    NSWorkspace.shared.open(UpdateInstaller.releasesPage)
                } else if response == .alertThirdButtonReturn {
                    NSWorkspace.shared.open(UpdateInstaller.mirrorPortal)
                }
            }
        }
    }

    private func install(_ release: UpdateRelease, source initialSource: UpdateSource) async throws {
        let installer = UpdateInstaller()
        phase = .downloading
        source = initialSource
        statusMessage = "正在从\(initialSource.displayName)下载并验证更新包"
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

        let stage = try await installer.prepare(
            release,
            source: initialSource,
            current: currentVersion,
            onSourceChange: { [weak self] newSource in
                Task { @MainActor in
                    guard let self, self.phase == .downloading else { return }
                    self.source = newSource
                    self.progress = 0
                    self.statusMessage = newSource == .mirror
                        ? "正在切换至国内镜像站下载…"
                        : "正在从\(newSource.displayName)下载并验证更新包"
                }
            },
            progress: { [weak self] fraction in
                Task { @MainActor in
                    guard let self, self.phase == .downloading else { return }
                    self.progress = max(self.progress, fraction)
                }
            },
            staging: {
                try Task.checkCancellation()
                self.phase = .installing
                self.statusMessage = "正在准备安装，完成后将自动重启"
            }
        )
        do {
            guard !DownloadManager.shared.hasActiveDownloads else { throw UpdateError.modelDownload }
            try await installer.handOff(stage: stage, version: release.version)
        } catch {
            try? FileManager.default.removeItem(at: stage)
            throw error
        }
        AppPaths.log("update verified \(currentVersion) -> \(release.version) (source: \(source.rawValue)), restarting")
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
                    Text(checker.statusMessage.isEmpty
                         ? (checker.phase == .installing ? "正在准备安装，完成后将自动重启" : "正在下载并验证更新包")
                         : checker.statusMessage)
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
