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
    static let manualTranslation = Self("manualTranslation")
    static let liveTranslation = Self("liveTranslation")
}

/// 快捷键管理器
@MainActor
final class ShortcutManager: ObservableObject {
    static let shared = ShortcutManager()
    private let names: [KeyboardShortcuts.Name] = [
        .translateSelection, .translateScreenshot, .smartTranslate, .manualTranslation, .liveTranslation,
    ]
    private var accepted: [KeyboardShortcuts.Name: KeyboardShortcuts.Shortcut] = [:]
    @Published private(set) var recorderRevision = 0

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
        registerDefault(.init(.q, modifiers: .option), for: .manualTranslation)
        registerDefault(.init(.w, modifiers: .option), for: .liveTranslation)
        for name in names { accepted[name] = KeyboardShortcuts.getShortcut(for: name) }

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
        KeyboardShortcuts.onKeyUp(for: .manualTranslation) {
            Task { @MainActor in ManualTranslationWindowController.shared.show() }
        }
        KeyboardShortcuts.onKeyUp(for: .liveTranslation) {
            Task { @MainActor in await LiveTranslationController.shared.toggle() }
        }
    }

    private func registerDefault(_ shortcut: KeyboardShortcuts.Shortcut, for name: KeyboardShortcuts.Name) {
        let key = "shortcut.initialized.\(name.rawValue)"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        if KeyboardShortcuts.getShortcut(for: name) == nil, !isInUse(shortcut, excluding: name) {
            KeyboardShortcuts.setShortcut(shortcut, for: name)
        }
        UserDefaults.standard.set(true, forKey: key)
    }

    func acceptChange(_ shortcut: KeyboardShortcuts.Shortcut?, for name: KeyboardShortcuts.Name) -> Bool {
        if let shortcut, isInUse(shortcut, excluding: name) {
            KeyboardShortcuts.setShortcut(accepted[name], for: name)
            recorderRevision += 1
            return false
        }
        accepted[name] = shortcut
        return true
    }

    private func isInUse(_ shortcut: KeyboardShortcuts.Shortcut, excluding name: KeyboardShortcuts.Name) -> Bool {
        names.contains { $0 != name && KeyboardShortcuts.getShortcut(for: $0) == shortcut }
    }
}
