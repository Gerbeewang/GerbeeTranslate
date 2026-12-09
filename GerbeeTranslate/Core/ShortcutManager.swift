import SwiftUI
import AppKit
import KeyboardShortcuts

/// 全局快捷键名称
extension KeyboardShortcuts.Name {
    /// 翻译当前选中文字（默认 Option + T）
    static let translateSelection = Self("translateSelection")
    /// 截图区域翻译（默认 Option + A）
    static let translateScreenshot = Self("translateScreenshot")
    /// 智能模式（默认 Option + S）
    static let smartTranslate = Self("smartTranslate")
}

/// 快捷键管理器
@MainActor
final class ShortcutManager: ObservableObject {
    static let shared = ShortcutManager()

    /// 是否启用智能模式快捷键
    @Published var smartModeEnabled: Bool {
        didSet { UserDefaults.standard.set(smartModeEnabled, forKey: "shortcut.smartMode") }
    }

    private init() {
        smartModeEnabled = UserDefaults.standard.object(forKey: "shortcut.smartMode") as? Bool ?? true
        setup()
    }

    private func setup() {
        // 注册默认值（仅当用户未设置时）
        if KeyboardShortcuts.getShortcut(for: .translateSelection) == nil {
            KeyboardShortcuts.setShortcut(.init(.t, modifiers: .option), for: .translateSelection)
        }
        if KeyboardShortcuts.getShortcut(for: .translateScreenshot) == nil {
            KeyboardShortcuts.setShortcut(.init(.a, modifiers: .option), for: .translateScreenshot)
        }
        if KeyboardShortcuts.getShortcut(for: .smartTranslate) == nil {
            KeyboardShortcuts.setShortcut(.init(.s, modifiers: .option), for: .smartTranslate)
        }

        KeyboardShortcuts.onKeyUp(for: .translateSelection) {
            Task { @MainActor in
                await TranslationFlowController.shared.translateSelectedText()
            }
        }
        KeyboardShortcuts.onKeyUp(for: .translateScreenshot) {
            Task { @MainActor in
                await TranslationFlowController.shared.translateScreenshot()
            }
        }
        KeyboardShortcuts.onKeyUp(for: .smartTranslate) {
            Task { @MainActor in
                guard ShortcutManager.shared.smartModeEnabled else { return }
                await TranslationFlowController.shared.smartTranslate()
            }
        }
    }
}
