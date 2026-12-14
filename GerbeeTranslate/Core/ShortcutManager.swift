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
        let version2Key: KeyboardShortcuts.Key
        let legacyKey: KeyboardShortcuts.Key?
    }

    static let bindings: [Binding] = [
        Binding(name: .translateSelection, title: "翻译选中文字", key: .w, version2Key: .e, legacyKey: .t),
        Binding(name: .translateScreenshot, title: "截图区域翻译", key: .q, version2Key: .a, legacyKey: .a),
        Binding(name: .manualTranslation, title: "打开文本翻译输入框", key: .i, version2Key: .i, legacyKey: .q),
        Binding(name: .liveTranslation, title: "开始或停止实时翻译", key: .l, version2Key: .l, legacyKey: .w),
        Binding(name: .openChat, title: "打开 AI 对话", key: .j, version2Key: .j, legacyKey: nil),
    ]
    private static let modifiers: NSEvent.ModifierFlags = [.control, .shift]
    private static let unavailableKey = "shortcut.unavailableDefaults"

    private var accepted: [KeyboardShortcuts.Name: KeyboardShortcuts.Shortcut] = [:]
    @Published private(set) var recorderRevision = 0
    @Published private(set) var unavailableDefaults: [String] {
        didSet { UserDefaults.standard.set(unavailableDefaults, forKey: Self.unavailableKey) }
    }

    private init() {
        unavailableDefaults = []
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

    /// Only migrate known defaults. An empty recorder can also mean the user disabled it.
    private func migrateDefaults() {
        let defaults = UserDefaults.standard
        let versionKey = "shortcut.defaultLayoutVersion"
        let version = defaults.integer(forKey: versionKey)
        let unavailable = defaults.stringArray(forKey: Self.unavailableKey) ?? []
        let hadLegacyLayout = defaults.bool(forKey: "shortcut.initialized.manualTranslation")
            || defaults.bool(forKey: "shortcut.initialized.liveTranslation")
        if version < 2 {
            KeyboardShortcuts.setShortcut(nil, for: .init("smartTranslate"))
            defaults.removeObject(forKey: "shortcut.smartMode")
        }
        var conflicts: [String] = []
        for binding in Self.bindings {
            let current = KeyboardShortcuts.getShortcut(for: binding.name)
            let needsDefault: Bool
            if let current {
                if version == 2 {
                    needsDefault = current == .init(binding.version2Key, modifiers: [.control, .shift, .command])
                } else {
                    needsDefault = version < 2 && binding.legacyKey.map {
                        current == .init($0, modifiers: .option)
                    } == true
                }
            } else {
                needsDefault = unavailable.contains(binding.title)
                    || (version < 2 && (!hadLegacyLayout || binding.legacyKey == nil))
            }

            if needsDefault {
                let proposed = KeyboardShortcuts.Shortcut(binding.key, modifiers: Self.modifiers)
                if owner(of: proposed, excluding: binding.name) == nil && Self.canRegister(proposed) {
                    KeyboardShortcuts.setShortcut(proposed, for: binding.name)
                    continue
                }
                // Keep the previous binding usable when the new default is already taken.
                conflicts.append(binding.title)
            } else if let current, !Self.canRegister(current) {
                conflicts.append(binding.title)
            }
        }
        unavailableDefaults = conflicts
        if version < 3 { defaults.set(3, forKey: versionKey) }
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
               let modifiers = flags & Int(cmdKey | controlKey | optionKey | shiftKey)
               return shortcut == .init(carbonKeyCode: key, carbonModifiers: modifiers)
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
