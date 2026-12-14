import SwiftUI
import AppKit
import KeyboardShortcuts

@main
struct GerbeeTranslateApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var flow = TranslationFlowController.shared

    var body: some Scene {
        // 主窗口：设置界面
        Window("GerbeeTranslate", id: "settings") {
            SettingsRootView()
                .frame(minWidth: 860, minHeight: 600)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("关于 GerbeeTranslate") {
                    NSApp.orderFrontStandardAboutPanel(options: [
                        .applicationName: "GerbeeTranslate",
                        .applicationVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
                    ])
                }
            }
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { UpdateChecker.shared.check() }
                Button("打开设置…") {
                    delegate.showSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
                Button("请作者喝杯咖啡") {
                    delegate.showCoffeeSupport()
                }
            }
            CommandMenu("翻译") {
                Button("翻译选中文字") {
                    Task { await TranslationFlowController.shared.translateSelectedText() }
                }
                Button("截图区域翻译") {
                    Task { await TranslationFlowController.shared.translateScreenshot() }
                }
                Button("打开文本翻译输入框…") {
                    ManualTranslationWindowController.shared.show()
                }
                Button("开始或停止实时翻译") {
                    Task { await LiveTranslationController.shared.toggle() }
                }
                Button("打开 AI 对话…") {
                    ChatWindowController.shared.show()
                }
                Divider()
                Button("查看截图译文…") {
                    OverlayWindowController.shared.showDetails()
                }
                Button("清除截图译文") {
                    OverlayWindowController.shared.close()
                }
                Divider()
                Button("释放推理内存") {
                    LiveTranslationController.shared.stop()
                    OCRService.shared.releaseMemory()
                    LocalLLMService.shared.releaseMemory()
                }
            }
        }
    }
}

/// App 代理：菜单栏图标、权限检查、启动初始化
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppPaths.ensureDirectories()
        AppPaths.log("GerbeeTranslate launched")

        // 初始化各子系统（触发单例创建）
        _ = ShortcutManager.shared
        _ = OCRModelRegistry.shared
        _ = LLMModelRegistry.shared
        _ = AppProfileStore.shared
        _ = APIConfigStore.shared
        _ = AppearanceStore.shared

        setupMenuBar()
        applyIconSettings()
        NotificationCenter.default.addObserver(self, selector: #selector(applyIconSettings),
                                                name: .iconSettingsChanged, object: nil)
        checkPermissions()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 主程序不退出：菜单栏与设置页面始终可用
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        LiveTranslationController.shared.stop()
        // 退出时终止 Helper 进程，确保不留孤儿进程
        OCRService.shared.helper.shutdownForAppExit()
        LocalLLMService.shared.helper.shutdownForAppExit()
        AppPaths.log("GerbeeTranslate terminated")
    }

    // MARK: - 菜单栏

    @objc private func applyIconSettings() {
        let defaults = UserDefaults.standard
        let hideDock = defaults.bool(forKey: "general.hideDockIcon")
        let showMenu = defaults.object(forKey: "general.showMenuBarIcon") as? Bool ?? true
        if hideDock && !showMenu { defaults.set(true, forKey: "general.showMenuBarIcon") }
        statusItem?.isVisible = showMenu || hideDock
        let policy: NSApplication.ActivationPolicy = hideDock ? .accessory : .regular
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    private func setupMenuBar() {

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let img = NSImage(named: "MenuBarIcon") {
                img.isTemplate = true
                img.size = NSSize(width: 18, height: 18)
                button.image = img
            } else {
                button.image = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: "GerbeeTranslate")
            }
            button.toolTip = "GerbeeTranslate"
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "翻译选中文字", action: #selector(translateSelection), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "截图区域翻译", action: #selector(translateScreenshot), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "打开文本翻译输入框…", action: #selector(showManualTranslation), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "开始或停止实时翻译", action: #selector(toggleLiveTranslation), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "打开 AI 对话…", action: #selector(showChat), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "查看截图译文…", action: #selector(showScreenshotTranslation), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "清除截图译文", action: #selector(clearScreenshotTranslation), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "设置…", action: #selector(showSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "请作者喝杯咖啡", action: #selector(showCoffeeSupport), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "释放推理内存", action: #selector(releaseMemory), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 GerbeeTranslate", action: #selector(quit), keyEquivalent: "q"))
        for mi in menu.items where mi.action != nil && mi.target == nil {
            mi.target = self
        }
        item.menu = menu
        statusItem = item
    }

    @objc private func translateSelection() {
        Task { await TranslationFlowController.shared.translateSelectedText() }
    }

    @objc private func translateScreenshot() {
        Task { await TranslationFlowController.shared.translateScreenshot() }
    }

    @objc private func showChat() {
        ChatWindowController.shared.show()
    }

    @objc private func showManualTranslation() {
        ManualTranslationWindowController.shared.show()
    }

    @objc private func toggleLiveTranslation() {
        Task { await LiveTranslationController.shared.toggle() }
    }

    @objc private func showScreenshotTranslation() {
        OverlayWindowController.shared.showDetails()
    }

    @objc private func clearScreenshotTranslation() {
        OverlayWindowController.shared.close()
    }

    @objc private func releaseMemory() {
        LiveTranslationController.shared.stop()
        OCRService.shared.releaseMemory()
        LocalLLMService.shared.releaseMemory()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    @objc private func checkForUpdates() {
        UpdateChecker.shared.check()
    }

    @objc func showCoffeeSupport() {
        CoffeeSupportWindowController.shared.show()
    }

    @objc func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        // SwiftUI 的 Window scene 由系统管理，这里通过查找已有窗口并前置
        for w in NSApp.windows where w === settingsWindow || w.title == "GerbeeTranslate 设置" || w.identifier?.rawValue.contains("settings") == true {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
            return
        }
        // 没有窗口时创建一个新的设置窗口
        let hosting = NSHostingView(rootView: SettingsRootView())
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "GerbeeTranslate 设置"
        w.isReleasedWhenClosed = false
        w.contentMinSize = NSSize(width: 860, height: 600)
        w.titlebarAppearsTransparent = true
        w.contentView = hosting
        w.center()
        w.makeKeyAndOrderFront(nil)
        settingsWindow = w
    }

    // MARK: - 权限

    private func checkPermissions() {
        // 实际读取选中文字时才请求辅助功能权限。
        if !AXIsProcessTrusted() {
            AppPaths.log("accessibility permission not granted yet")
        }
        if !ScreenCapture.hasPermission() {
            AppPaths.log("screen recording permission not granted yet")
        }
    }
}
