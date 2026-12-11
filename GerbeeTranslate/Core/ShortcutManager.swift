import SwiftUI
import KeyboardShortcuts
import Carbon.HIToolbox

extension KeyboardShortcuts.Name {
    static let translateSelection = Self("translateSelection")
    static let translateScreenshot = Self("translateScreenshot")
    static let manualTranslation = Self("manualTranslation")
    static let liveTranslation = Self("liveTranslation")
    static let openChat = Self("openChat")
}

@MainActor
final class ShortcutManager: ObservableObject {
    static let shared = ShortcutManager()

    struct Binding {
        let name: KeyboardShortcuts.Name
        let title: String
        let key: KeyboardShortcuts.Key
        let oldKey: KeyboardShortcuts.Key?
    }

    static let bindings: [Binding] = [
        Binding(name: .translateSelection, title: "翻译选中文字", key: .e, oldKey: .t),
        Binding(name: .translateScreenshot, title: "截图区域翻译", key: .a, oldKey: .a),
        Binding(name: .manualTranslation, title: "打开文本翻译输入框", key: .i, oldKey: .q),
        Binding(name: .liveTranslation, title: "开始或停止实时翻译", key: .l, oldKey: .w),
        Binding(name: .openChat, title: "打开 AI 对话", key: .j, oldKey: nil),
    ]
    private static let modifiers: NSEvent.ModifierFlags = [.control, .shift, .command]
    private static let unavailableKey = "shortcut.unavailableDefaults"

    private var accepted: [KeyboardShortcuts.Name: KeyboardShortcuts.Shortcut] = [:]
    @Published private(set) var recorderRevision = 0
    @Published private(set) var unavailableDefaults: [String] {
        didSet { UserDefaults.standard.set(unavailableDefaults, forKey: Self.unavailableKey) }
    }

    private init() {
        unavailableDefaults = UserDefaults.standard.stringArray(forKey: Self.unavailableKey) ?? []
        migrateDefaults()
        for binding in Self.bindings {
            accepted[binding.name] = KeyboardShortcuts.getShortcut(for: binding.name)
        }

        KeyboardShortcuts.onKeyUp(for: .translateSelection) {
            Task { @MainActor in await TranslationFlowController.shared.translateSelectedText() }
        }
        KeyboardShortcuts.onKeyUp(for: .translateScreenshot) {
            Task { @MainActor in await TranslationFlowController.shared.translateScreenshot() }
        }
        KeyboardShortcuts.onKeyUp(for: .manualTranslation) {
            Task { @MainActor in ManualTranslationWindowController.shared.show() }
        }
        KeyboardShortcuts.onKeyUp(for: .liveTranslation) {
            Task { @MainActor in await LiveTranslationController.shared.toggle() }
        }
        KeyboardShortcuts.onKeyUp(for: .openChat) {
            Task { @MainActor in ChatWindowController.shared.show() }
        }
    }

    /// Replace the old Option-only defaults once. Keep user-chosen keys and cleared fields.
    private func migrateDefaults() {
        let defaults = UserDefaults.standard
        let versionKey = "shortcut.defaultLayoutVersion"
        guard defaults.integer(forKey: versionKey) < 2 else { return }

        KeyboardShortcuts.setShortcut(nil, for: .init("smartTranslate"))
        defaults.removeObject(forKey: "shortcut.smartMode")
        let hadPreviousLayout = defaults.bool(forKey: "shortcut.initialized.manualTranslation")
            || defaults.bool(forKey: "shortcut.initialized.liveTranslation")
        for binding in Self.bindings {
            let old = KeyboardShortcuts.getShortcut(for: binding.name)
            if let old {
                guard let oldKey = binding.oldKey, old == .init(oldKey, modifiers: .option) else { continue }
                KeyboardShortcuts.setShortcut(nil, for: binding.name)
            } else if binding.oldKey != nil && hadPreviousLayout {
                continue
            }

            let proposed = KeyboardShortcuts.Shortcut(binding.key, modifiers: Self.modifiers)
            if owner(of: proposed, excluding: binding.name) == nil && Self.canRegister(proposed) {
                KeyboardShortcuts.setShortcut(proposed, for: binding.name)
            } else {
                unavailableDefaults.append(binding.title)
                AppPaths.log("shortcut unavailable action=\(binding.name.rawValue)")
            }
        }
        defaults.set(2, forKey: versionKey)
    }

    func acceptChange(_ shortcut: KeyboardShortcuts.Shortcut?, for name: KeyboardShortcuts.Name) -> Bool {
        let previous = accepted[name]
        guard let shortcut else {
            accepted[name] = nil
            removeUnavailable(for: name)
            return true
        }
        if shortcut == previous { return true }

        // The recorder has already stored the new key. Undo it before testing availability.
        let existingOwner = owner(of: shortcut, excluding: name)
        KeyboardShortcuts.setShortcut(nil, for: name)
        if let existingOwner {
            // Removing the temporary duplicate also unregisters the other action's Carbon key.
            KeyboardShortcuts.setShortcut(shortcut, for: existingOwner)
        }
        guard existingOwner == nil, Self.canRegister(shortcut) else {
            KeyboardShortcuts.setShortcut(previous, for: name)
            recorderRevision += 1
            return false
        }
        KeyboardShortcuts.setShortcut(shortcut, for: name)
        accepted[name] = shortcut
        removeUnavailable(for: name)
        return true
    }

    private func owner(of shortcut: KeyboardShortcuts.Shortcut,
                       excluding name: KeyboardShortcuts.Name) -> KeyboardShortcuts.Name? {
        Self.bindings.map(\.name).first { $0 != name && KeyboardShortcuts.getShortcut(for: $0) == shortcut }
    }

    private func removeUnavailable(for name: KeyboardShortcuts.Name) {
        guard let title = Self.bindings.first(where: { $0.name == name })?.title else { return }
        unavailableDefaults.removeAll { $0 == title }
    }

    /// Probe the running system, then immediately release the temporary registration.
    /// The recorder also checks system shortcuts and this app's menu equivalents.
    private static func canRegister(_ shortcut: KeyboardShortcuts.Shortcut) -> Bool {
        var systemHotKeys: Unmanaged<CFArray>?
        if CopySymbolicHotKeys(&systemHotKeys) == noErr,
           let entries = systemHotKeys?.takeRetainedValue() as? [[String: Any]],
           entries.contains(where: { entry in
               guard entry[kHISymbolicHotKeyEnabled] as? Bool == true,
                     let key = entry[kHISymbolicHotKeyCode] as? Int,
                     let flags = entry[kHISymbolicHotKeyModifiers] as? Int else { return false }
               return shortcut == .init(carbonKeyCode: key, carbonModifiers: flags)
           }) {
            return false
        }
        var token: EventHotKeyRef?
        let result = RegisterEventHotKey(
            UInt32(shortcut.carbonKeyCode), UInt32(shortcut.carbonModifiers),
            EventHotKeyID(signature: 0x47544245, id: 1),
            GetEventDispatcherTarget(), OptionBits(kEventHotKeyExclusive), &token
        )
        guard result == noErr, let token else { return false }
        UnregisterEventHotKey(token)
        return true
    }
}
