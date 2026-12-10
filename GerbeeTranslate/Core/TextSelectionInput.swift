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
                return "当前没有选中可读取的文字。如果要翻译图片或视频中的文字，请使用截图 OCR 模式（Option + A）。"
            case .clipboardFailed:
                return "无法通过复制获取选中文字。该应用可能不支持文本选择，请使用截图 OCR 模式（Option + A）。"
            }
        }
    }

    /// 获取当前选中文字。
    /// - Parameter frontmost: 截图前记录的前台应用（用于排除自身窗口）
    func fetchSelection(frontmost: AppContextDetector.Snapshot?) async throws -> SelectedTextResult {
        refreshPermission()

        // 1) Accessibility API（首选）
        if hasAccessibilityPermission {
            if let r = fetchViaAccessibility(), !r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                AppPaths.log("text mode: got \(r.text.count) chars via Accessibility API")
                return r
            }
        }

        // 2) Cmd+C 备用方案
        if allowClipboardFallback && hasAccessibilityPermission {
            if let r = await fetchViaClipboard(), !r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                AppPaths.log("text mode: got \(r.text.count) chars via clipboard fallback")
                return r
            }
        }

        // 3) 都失败
        if !hasAccessibilityPermission { throw FetchError.noPermission }
        throw allowClipboardFallback ? FetchError.clipboardFailed : FetchError.noSelection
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
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let axValue = rangeRef {
            var range = CFRange(location: 0, length: 0)
            if AXValueGetValue(axValue as! AXValue, AXValueType(rawValue: kAXValueCFRangeType)!, &range) {
                // 尝试获取整个文本值，截取选中文字前后各一段作为上下文
                var valueRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
                   let full = valueRef as? String, full.count > text.count {
                    let ns = full as NSString
                    let loc = range.location
                    let len = range.length
                    guard loc + len <= ns.length else { return result }
                    let before = NSRange(location: max(0, loc - 200), length: min(loc, 200))
                    let after = NSRange(location: loc + len,
                                        length: min(ns.length - (loc + len), 200))
                    let ctx = (ns.substring(with: before) + " … " + ns.substring(with: after))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !ctx.isEmpty { result.contextText = ctx }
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
        result.selectionRect = selectionScreenRect(from: element)

        return result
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
    private func selectionScreenRect(from element: AXUIElement) -> CGRect? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeValue = rangeRef else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &range) else { return nil }

        // 使用参数化属性获取选区边界
        var boundsRef: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(
            element, "AXSelectedTextMarkerRangeBounds" as CFString, rangeValue, &boundsRef)
        if err == .success, let v = boundsRef {
            var rect = CGRect.zero
            if AXValueGetValue(v as! AXValue, AXValueType(rawValue: kAXValueCGRectType)!, &rect) {
                return rect
            }
        }
        // 回退：使用元素自身位置
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pv = posRef, let sv = sizeRef else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, AXValueType(rawValue: kAXValueCGPointType)!, &point),
              AXValueGetValue(sv as! AXValue, AXValueType(rawValue: kAXValueCGSizeType)!, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    // MARK: - Cmd+C 备用方案

    /// 模拟 Cmd+C 获取选中文字，并尽可能恢复原剪贴板
    private func fetchViaClipboard() async -> SelectedTextResult? {
        let pb = NSPasteboard.general
        // 1) 记录当前剪贴板内容
        let changeCount = pb.changeCount
        var saved: [NSPasteboard.PasteboardType: Data] = [:]
        for type in pb.types ?? [] {
            if let data = pb.data(forType: type) {
                saved[type] = data
            }
        }
        let savedString = pb.string(forType: .string)

        // 2) 发送 Cmd+C
        guard sendCopyKeystroke() else { return nil }

        // 3) 等待剪贴板变化（最多 0.6 秒）
        var copied: String?
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 40_000_000)
            if pb.changeCount != changeCount {
                copied = pb.string(forType: .string)
                break
            }
        }
        // 再等一小会儿，确保内容写入完成
        if copied == nil {
            try? await Task.sleep(nanoseconds: 120_000_000)
            copied = pb.string(forType: .string)
        }

        guard let text = copied, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // 剪贴板未变化 → 没有可复制的选中文字
            restoreClipboard(saved, string: savedString)
            return nil
        }

        // 4) 恢复原剪贴板
        restoreClipboard(saved, string: savedString)

        return SelectedTextResult(text: text, contextText: nil, controlName: nil,
                                  windowTitle: nil, method: .clipboard, selectionRect: nil)
    }

    private func restoreClipboard(_ saved: [NSPasteboard.PasteboardType: Data], string: String?) {
        let pb = NSPasteboard.general
        guard !saved.isEmpty || string != nil else { return }
        pb.clearContents()
        // 优先恢复完整的多类型内容（图片、富文本等）
        if !saved.isEmpty {
            for (type, data) in saved {
                pb.setData(data, forType: type)
            }
        } else if let s = string {
            pb.setString(s, forType: .string)
        }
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
