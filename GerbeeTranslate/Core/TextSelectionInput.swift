import Foundation
import AppKit
import ApplicationServices

/// 选中文字获取结果
struct SelectedTextResult: Sendable {
    var text: String
    /// 附近上下文（当前段落、相邻文本、父级控件名称等）
    var contextText: String?
    var controlName: String?
    var windowTitle: String?
    /// 获取方式：accessibility / clipboard
    var method: Method
    /// 选区在屏幕上的位置（用于定位浮窗）
    var selectionRect: CGRect?

    enum Method: String {
        case accessibility = "Accessibility API"
        case clipboard = "Cmd+C 备用方案"
        case manual = "手动输入"
    }
}

/// 文本翻译输入模块。
///
/// 与 OCR 完全解耦：**本模块不创建截图、不启动 OCR Runtime**。
/// 优先使用 macOS Accessibility API 获取选中文字；
/// 失败时使用「模拟 Cmd+C」备用方案，并尽可能恢复用户原有剪贴板。
@MainActor
final class TextSelectionInput: ObservableObject {
    static let shared = TextSelectionInput()

    /// 是否已获得辅助功能权限
    @Published private(set) var hasAccessibilityPermission: Bool = false
    /// 是否允许使用 Cmd+C 备用方案（需要辅助功能权限才能发送按键）
    @Published var allowClipboardFallback: Bool {
        didSet { UserDefaults.standard.set(allowClipboardFallback, forKey: "text.allowClipboard") }
    }
    /// 备用方案失败时是否提示用户改用截图 OCR
    @Published var showFallbackHint: Bool {
        didSet { UserDefaults.standard.set(showFallbackHint, forKey: "text.showHint") }
    }

    private init() {
        let d = UserDefaults.standard
        allowClipboardFallback = d.object(forKey: "text.allowClipboard") as? Bool ?? true
        showFallbackHint = d.object(forKey: "text.showHint") as? Bool ?? true
        hasAccessibilityPermission = AXIsProcessTrusted()
    }

    func refreshPermission() {
        hasAccessibilityPermission = AXIsProcessTrusted()
    }

    /// 请求辅助功能权限（会打开系统设置）
    func requestPermission() {
        // kAXTrustedCheckOptionPrompt 是全局常量，在并发上下文中直接传递不可变值
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let opts: CFDictionary = [promptKey: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        // 打开系统设置的辅助功能页面
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    enum FetchError: LocalizedError {
        case noPermission
        case noSelection
        case clipboardFailed

        var errorDescription: String? {
            switch self {
            case .noPermission:
                return "未获得辅助功能权限。请在「系统设置 → 隐私与安全性 → 辅助功能」中启用 GerbeeTranslate。"
            case .noSelection:
                return "当前没有选中可读取的文字。"
            case .clipboardFailed:
                return "没有复制到选中文字，请先选择要翻译的内容。"
            }
        }
    }

    /// 获取当前选中文字。
    /// - Parameter frontmost: 截图前记录的前台应用（用于排除自身窗口）
    func fetchSelection(frontmost: AppContextDetector.Snapshot?) async throws -> SelectedTextResult {
        refreshPermission()
        guard hasAccessibilityPermission else { throw FetchError.noPermission }
        try Task.checkCancellation()
        guard let sourcePID = frontmost?.pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier,
              sourcePID > 0 else { throw FetchError.noSelection }
        func sourceIsActive() -> Bool {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == sourcePID
        }
        guard sourceIsActive() else { throw FetchError.noSelection }

        // 1) Accessibility API（首选）
        if let result = fetchViaAccessibility() {
            guard sourceIsActive() else { throw FetchError.noSelection }
            AppPaths.log("text mode: got \(result.text.count) chars via Accessibility API")
            return result
        }

        // 2) Cmd+C 备用方案
        guard allowClipboardFallback else { throw FetchError.noSelection }
        let copied = await Self.copySelection(on: .general, sourceIsActive: sourceIsActive,
                                              sendCopy: sendCopyKeystroke)
        try Task.checkCancellation()
        guard let text = copied, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw FetchError.clipboardFailed
        }
        AppPaths.log("text mode: got \(text.count) chars via clipboard fallback")
        return SelectedTextResult(text: text, contextText: nil, controlName: nil,
                                  windowTitle: nil, method: .clipboard, selectionRect: nil)
    }

    // MARK: - Accessibility API

    private func fetchViaAccessibility() -> SelectedTextResult? {
        let systemWide = AXUIElementCreateSystemWide()

        // 获取当前焦点 UI 元素
        var focusedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard err == .success, let focused = focusedRef else {
            // 回退：直接对前台应用查询
            return fetchFromFrontmostApp()
        }
        let element = focused as! AXUIElement
        return extract(from: element)
    }

    /// 直接从前台应用获取（当系统级焦点元素不可用时）
    private func fetchFromFrontmostApp() -> SelectedTextResult? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard err == .success, let focused = focusedRef else { return nil }
        return extract(from: focused as! AXUIElement)
    }

    /// 从 UI 元素提取选中文字与上下文
    private func extract(from element: AXUIElement) -> SelectedTextResult? {
        // 选中文字
        var selectedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedRef)
        guard err == .success, let text = selectedRef as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        var result = SelectedTextResult(text: text, contextText: nil, controlName: nil,
                                        windowTitle: nil, method: .accessibility,
                                        selectionRect: nil)

        // 控件名称（帮助理解语境）
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXRoleDescriptionAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
               let s = ref as? String, !s.isEmpty {
                result.controlName = s
                break
            }
        }

        // 选中范围 + 附近文本
        var rangeRef: CFTypeRef?
        var selectedRange: AXValue?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() {
            let value = rangeRef as! AXValue
            var range = CFRange()
            if AXValueGetValue(value, .cfRange, &range), range.location >= 0, range.length > 0,
               range.length <= Int.max - range.location {
                selectedRange = value
                var valueRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
                   let full = valueRef as? String {
                    result.contextText = Self.surroundingText(in: full, selection: range)
                }
            }
        }

        // 若没有完整文本值，尝试父级控件的静态文本作为上下文
        if result.contextText == nil {
            result.contextText = nearbyText(from: element, excluding: text)
        }

        // 窗口标题
        result.windowTitle = windowTitle(from: element)

        // 选区位置（用于浮窗定位）
        result.selectionRect = selectionScreenRect(from: element, range: selectedRange)

        return result
    }

    static func surroundingText(in full: String, selection: CFRange) -> String? {
        // AX 选区基于 UTF-16。控件的文字可能在两次查询间变化，先检查边界再切片。
        let count = full.utf16.count
        guard selection.location >= 0, selection.location <= count,
              selection.length > 0, selection.length <= count - selection.location,
              selection.length < count,
              let range = Range(NSRange(location: selection.location, length: selection.length), in: full),
              range.lowerBound.samePosition(in: full) != nil, range.upperBound.samePosition(in: full) != nil
        else { return nil }
        let before = full[..<range.lowerBound].suffix(200)
        let after = full[range.upperBound...].prefix(200)
        return "\(before) … \(after)".trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 向上查找父级，收集附近文本作为上下文
    private func nearbyText(from element: AXUIElement, excluding text: String) -> String? {
        var current = element
        var collected: [String] = []
        for _ in 0..<4 {
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = parentRef else { break }
            current = parent as! AXUIElement

            // 收集同级静态文本
            var childrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else { continue }
            for child in children.prefix(24) {
                for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                    var ref: CFTypeRef?
                    if AXUIElementCopyAttributeValue(child, attr as CFString, &ref) == .success,
                       let s = ref as? String {
                        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty, t != text, t.count <= 400, !collected.contains(t) {
                            collected.append(t)
                        }
                        break
                    }
                }
            }
            if collected.count >= 6 { break }
        }
        guard !collected.isEmpty else { return nil }
        return collected.prefix(8).joined(separator: " | ")
    }

    private func windowTitle(from element: AXUIElement) -> String? {
        var current = element
        for _ in 0..<8 {
            var windowRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(current, kAXWindowAttribute as CFString, &windowRef) == .success,
               let window = windowRef {
                var titleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &titleRef) == .success,
                   let title = titleRef as? String, !title.isEmpty {
                    return title
                }
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = parentRef else { break }
            current = parent as! AXUIElement
        }
        return nil
    }

    /// 获取选中文字在屏幕上的位置
    private func selectionScreenRect(from element: AXUIElement, range: AXValue?) -> CGRect? {
        // 使用参数化属性获取选区边界
        var boundsRef: CFTypeRef?
        if let range,
           AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                      range, &boundsRef) == .success,
           let v = boundsRef, CFGetTypeID(v) == AXValueGetTypeID() {
            var rect = CGRect.zero
            if AXValueGetValue(v as! AXValue, .cgRect, &rect), !rect.isEmpty, !rect.isInfinite {
                return rect
            }
        }
        // 回退：使用元素自身位置
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pv = posRef, let sv = sizeRef,
              CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &point),
              AXValueGetValue(sv as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    // MARK: - Cmd+C 备用方案

    private static var pendingCopy: Task<String?, Never>?

    static func copySelection(on pasteboard: NSPasteboard, sourceIsActive: @escaping @MainActor () -> Bool,
                              sendCopy: () -> Bool) async -> String? {
        // 连按快捷键时，上一轮必须先恢复剪贴板，新一轮才能备份并发送 Cmd+C。
        while let previous = pendingCopy {
            _ = await previous.value
            if pendingCopy == previous { pendingCopy = nil }
        }
        guard !Task.isCancelled, sourceIsActive() else { return nil }
        let originalCount = pasteboard.changeCount
        guard let items = pasteboard.pasteboardItems else { return nil }
        // 原始项目会在剪贴板更换所有者后失效，必须逐项保留数据和类型。
        var saved: [NSPasteboardItem] = []
        for item in items {
            let backup = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), backup.setData(data, forType: type) else { return nil }
            }
            saved.append(backup)
        }
        guard !Task.isCancelled, sourceIsActive(), pasteboard.changeCount == originalCount,
              sendCopy() else { return nil }

        // Cmd+C 已发出，即使翻译取消也要等本次复制结束并恢复原剪贴板。
        let operation = Task { @MainActor () -> String? in
            let expectedCount = originalCount &+ 1
            let deadline = ContinuousClock.now + .milliseconds(720)
            while pasteboard.changeCount == originalCount, ContinuousClock.now < deadline {
                guard sourceIsActive() else { return nil }
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard sourceIsActive(), pasteboard.changeCount == expectedCount else { return nil }
            var text = pasteboard.string(forType: .string)
            if text == nil {
                // 部分应用在声明剪贴板所有权之后才写入内容。
                try? await Task.sleep(for: .milliseconds(120))
                guard sourceIsActive(), pasteboard.changeCount == expectedCount else { return nil }
                text = pasteboard.string(forType: .string)
            }
            // 遇到第二次复制时保留较新的内容，不读取或覆盖它。
            guard sourceIsActive(), pasteboard.changeCount == expectedCount else { return nil }
            pasteboard.clearContents()
            if !saved.isEmpty, !pasteboard.writeObjects(saved) {
                AppPaths.log("text mode: could not restore clipboard")
            }
            return text
        }
        pendingCopy = operation
        let copied = await operation.value
        if pendingCopy == operation { pendingCopy = nil }
        return Task.isCancelled ? nil : copied
    }

    /// 发送 Cmd+C 按键事件
    private func sendCopyKeystroke() -> Bool {
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0x08, keyDown: true),  // C
              let up = CGEvent(keyboardEventSource: src, virtualKey: 0x08, keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}
