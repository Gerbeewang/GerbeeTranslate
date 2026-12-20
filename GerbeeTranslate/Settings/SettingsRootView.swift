import SwiftUI
import ServiceManagement
import KeyboardShortcuts

/// 设置根视图：左侧分栏，右侧内容
struct SettingsRootView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case general = "常规"
        case ocr = "OCR"
        case llm = "本地 LLM"
        case api = "API"
        case appearance = "外观"
        case context = "智能上下文"
        case coffeeSupport = "请作者喝杯咖啡"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .ocr: return "text.viewfinder"
            case .llm: return "cpu"
            case .api: return "network"
            case .appearance: return "paintbrush"
            case .context: return "app.badge"
            case .coffeeSupport: return "cup.and.saucer"
            }
        }
    }

    @State private var selected: Tab = .general

    var body: some View {
        NavigationSplitView {
            List(Tab.allCases, selection: $selected) { tab in
                Label(tab.rawValue, systemImage: tab.icon)
                    .tag(tab)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                SidebarUpdateButton()
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            Group {
                switch selected {
                case .general: GeneralSettingsView()
                case .ocr: OCRSettingsView()
                case .llm: LLMSettingsView()
                case .api: APISettingsView()
                case .appearance: AppearanceSettingsView()
                case .context: ContextSettingsView()
                case .coffeeSupport: CoffeeSupportView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .navigationTitle("GerbeeTranslate 设置")
    }
}

private struct SidebarUpdateButton: View {
    @ObservedObject private var updates = UpdateChecker.shared

    var body: some View {
        Button(action: updates.check) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.tint)
                Text(updates.isChecking ? "正在检查…" : "检查更新")
                Spacer(minLength: 0)
                Text("v" + updates.currentVersion)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .padding(.vertical, 4)
        }
        .buttonStyle(.bordered)
        .disabled(updates.isChecking)
        .help("查看 GitHub 上的最新正式版")
        .padding(12)
    }
}

// MARK: - 通用设置

extension Notification.Name {
    static let iconSettingsChanged = Notification.Name("GerbeeTranslate.iconSettingsChanged")
}

struct GeneralSettingsView: View {
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var screenAccess = ScreenCapture.hasPermission()
    @AppStorage("general.showMenuBarIcon") private var showMenuBarIcon = true
    @AppStorage("general.hideDockIcon") private var hideDockIcon = false
    @AppStorage("live.interval") private var liveInterval = 1.0
    @State private var shortcutConflict = false
    @ObservedObject private var updates = UpdateChecker.shared
    @StateObject private var shortcuts = ShortcutManager.shared
    @ObservedObject private var textInput = TextSelectionInput.shared
    @ObservedObject private var ocr = OCRService.shared
    @ObservedObject private var llm = LocalLLMService.shared

    var body: some View {
        Form {
            Section("软件更新") {
                LabeledContent("GerbeeTranslate " + updates.currentVersion) {
                    Button(updates.isChecking ? "正在检查…" : "检查更新") { updates.check() }
                        .disabled(updates.isChecking)
                }
            }

            Section("启动与显示") {
                Toggle("开机自动启动", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: setLoginItem
                ))
                if loginStatus == .requiresApproval {
                    Button("在系统设置中允许登录项") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
                Toggle("显示菜单栏图标", isOn: $showMenuBarIcon)
                    .disabled(hideDockIcon)
                    .onChange(of: showMenuBarIcon) {
                        NotificationCenter.default.post(name: .iconSettingsChanged, object: nil)
                    }
                Toggle("隐藏 Dock 图标（仅菜单栏）", isOn: $hideDockIcon)
                    .onChange(of: hideDockIcon) {
                        NotificationCenter.default.post(name: .iconSettingsChanged, object: nil)
                    }
            }

            Section("全局快捷键") {
                ForEach(ShortcutManager.bindings, id: \.name) { binding in
                    shortcutRecorder(binding.title, binding.name)
                }
                Text("默认使用 Control + Shift 加字母。可为每项单独设置快捷键。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !shortcuts.unavailableDefaults.isEmpty {
                    Text("检测到快捷键冲突：\(shortcuts.unavailableDefaults.joined(separator: "、"))。请在上方选用其他组合。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("文本翻译") {
                LabeledContent("辅助功能权限") {
                    HStack {
                        if textInput.hasAccessibilityPermission {
                            Label("已授权", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else {
                            Label("未授权", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Button("去授权") { textInput.requestPermission() }
                        }
                    }
                }
                Toggle("允许使用 Cmd+C 备用方案获取选中文字", isOn: $textInput.allowClipboardFallback)
                Toggle("获取失败时提示改用截图 OCR", isOn: $textInput.showFallbackHint)
                Text("备用方案会临时复制选中文字，并尽可能恢复你原有的剪贴板内容。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("截图行为") {
                LabeledContent("屏幕录制权限") {
                    HStack {
                        if screenAccess {
                            Label("已授权", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else {
                            Label("未授权", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Button("去授权") { ScreenCapture.openPermissionSettings() }
                        }
                    }
                }
                Button("重新检查权限") {
                    refreshStatus()
                }
            }

            Section("实时滚动翻译") {
                Picker("截图监测间隔", selection: $liveInterval) {
                    Text("0.5 秒").tag(0.5)
                    Text("1 秒").tag(1.0)
                    Text("2 秒").tag(2.0)
                    Text("3 秒").tag(3.0)
                }
                Text("只翻译新出现或变化的文字。模型响应较慢时，下一轮会等待当前推理结束。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("默认语言") {
                Text("源语言默认自动识别。目标语言默认规则：原文为中文 → 英文；原文为非中文 → 简体中文。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("截图工具栏和划词翻译浮窗会分别记住目标语言。选择「自动」即可恢复默认规则。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("运行状态") {
                LabeledContent("OCR Runtime") {
                    Text(ocr.isReady ? (ocr.backendDescription.isEmpty ? "就绪" : ocr.backendDescription) : "未运行（内存已释放）")
                        .foregroundStyle(ocr.isReady ? .green : .secondary)
                }
                LabeledContent("LLM Runtime") {
                    Text(llm.isReady ? (llm.backendDescription.isEmpty ? "就绪" : llm.backendDescription) : "未运行（内存已释放）")
                        .foregroundStyle(llm.isReady ? .green : .secondary)
                }
                Button("立即释放推理内存") {
                    LiveTranslationController.shared.stop()
                    ocr.releaseMemory()
                    llm.releaseMemory()
                }
                Text("翻译完成后，空闲 \(Int(llm.idleTimeout)) 秒会自动退出推理进程并释放统一内存；下次截图时自动重新启动。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("目录") {
                Button("打开应用数据文件夹") {
                    NSWorkspace.shared.open(AppPaths.appSupport)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear(perform: refreshStatus)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshStatus()
        }
        .alert("快捷键已被占用", isPresented: $shortcutConflict) {
            Button("好", role: .cancel) {}
        } message: {
            Text("系统或应用正在使用这个快捷键。原有设置已保留，请选择不同的组合。")
        }
    }

    private func shortcutRecorder(_ title: String, _ name: KeyboardShortcuts.Name) -> some View {
        KeyboardShortcuts.Recorder(title, name: name) { shortcut in
            if !shortcuts.acceptChange(shortcut, for: name) { shortcutConflict = true }
        }
        .id(shortcuts.recorderRevision)
    }
    private func refreshStatus() {
        textInput.refreshPermission()
        screenAccess = ScreenCapture.hasPermission()
        loginStatus = SMAppService.mainApp.status
    }

    private func setLoginItem(_ enabled: Bool) {
        loginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginError = error.localizedDescription
        }
        loginStatus = SMAppService.mainApp.status
    }
}
