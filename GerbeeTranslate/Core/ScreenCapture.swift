import Foundation
import AppKit
import ScreenCaptureKit

/// 屏幕捕获：使用 ScreenCaptureKit 获取截图（需要屏幕录制权限）。
enum ScreenCapture {

    enum CaptureError: LocalizedError {
        case noPermission
        case noDisplay
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .noPermission:
                return "未获得屏幕录制权限。请在「系统设置 → 隐私与安全性 → 屏幕录制」中启用 GerbeeTranslate。"
            case .noDisplay: return "找不到显示器"
            case .failed(let m): return "截图失败：\(m)"
            }
        }
    }

    /// 截取屏幕上的指定区域（全局坐标，左上原点）
    static func capture(rect: CGRect) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else { throw CaptureError.noDisplay }

        // 找到包含该区域最多的显示器
        var best: SCDisplay?
        var bestArea: CGFloat = 0
        for d in content.displays {
            let frame = CGRect(x: d.frame.origin.x, y: d.frame.origin.y,
                               width: CGFloat(d.width), height: CGFloat(d.height))
            let inter = frame.intersection(rect)
            let area = inter.isNull ? 0 : inter.width * inter.height
            if area > bestArea { bestArea = area; best = d }
        }
        guard let display = best else { throw CaptureError.noDisplay }

        let filter = filterExcludingSelf(for: display, content: content)
        let config = SCStreamConfiguration()
        // 截取区域（显示器局部坐标）
        let displayFrame = CGRect(x: display.frame.origin.x, y: display.frame.origin.y,
                                  width: CGFloat(display.width), height: CGFloat(display.height))
        let local = CGRect(x: rect.minX - displayFrame.minX, y: rect.minY - displayFrame.minY,
                           width: rect.width, height: rect.height)
        config.sourceRect = local
        let scale = displayScale(for: display)
        config.width = max(1, Int(local.width * scale))
        config.height = max(1, Int(local.height * scale))
        config.scalesToFit = false
        config.showsCursor = false
        config.captureResolution = .best

        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return image
        } catch {
            throw CaptureError.failed(error.localizedDescription)
        }
    }

    /// 截取整个屏幕（用于框选界面的背景）
    static func captureDisplay(_ display: SCDisplay) async throws -> CGImage {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let scale = displayScale(for: display)
        config.width = max(1, Int(CGFloat(display.width) * scale))
        config.height = max(1, Int(CGFloat(display.height) * scale))
        config.showsCursor = false
        config.captureResolution = .best
        do {
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw CaptureError.failed(error.localizedDescription)
        }
    }

    /// A fixed display region restricted to the window the user originally selected.
    /// New windows, notifications and our own overlay panels cannot enter its frames.
    @MainActor
    struct LiveRegion {
        private let filter: SCContentFilter
        private let configuration: SCStreamConfiguration
        private let sourceWindowID: CGWindowID
        private let sourceOwner: pid_t
        private let rect: CGRect

        init(selection: SelectionResult, sourcePID: pid_t) async throws {
            let region = selection.rect
            guard let windowID = Self.topWindow(containing: region, owner: sourcePID) else {
                throw CaptureError.failed("请在当前应用的同一个窗口内完整框选需要翻译的区域。")
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let displayID = selection.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw CaptureError.noDisplay
            }
            guard let window = content.windows.first(where: {
                $0.windowID == windowID && $0.owningApplication?.processID == sourcePID
            }) else {
                throw CaptureError.failed("找不到所选窗口，请保持该窗口可见并重新框选。")
            }
            sourceWindowID = windowID
            sourceOwner = sourcePID
            rect = region
            // Use a display filter rather than desktopIndependentWindow. Its
            // sourceRect stays in display coordinates when the window moves.
            filter = SCContentFilter(display: display, including: [window])
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = region.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            configuration.width = max(1, Int((selection.rect.width * selection.scale).rounded()))
            configuration.height = max(1, Int((selection.rect.height * selection.scale).rounded()))
            configuration.scalesToFit = false
            configuration.showsCursor = false
            configuration.captureResolution = .best
            self.configuration = configuration
        }

        func capture() async throws -> CGImage {
            try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }

        var sourceIsVisible: Bool { Self.topWindow(containing: rect, owner: sourceOwner) == sourceWindowID }

        /// Core Graphics returns on-screen windows in front-to-back order. Skip
        /// this process and look only at regular app windows, as the context detector does.
        private static func topWindow(containing rect: CGRect, owner: pid_t) -> CGWindowID? {
            guard owner != ProcessInfo.processInfo.processIdentifier,
                  let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                           kCGNullWindowID) as? [[String: Any]] else { return nil }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            for info in windows {
                guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                      info[kCGWindowLayer as String] as? Int == 0,
                      let bounds = info[kCGWindowBounds as String] as? [String: Any],
                      let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                      frame.width > 40, frame.height > 40,
                      frame.intersects(rect) else { continue }
                // A different window covering any of the region would make the
                // in-place overlay appear over content belonging to that window.
                guard pid == owner, frame.contains(rect.insetBy(dx: 1, dy: 1)) else { return nil }
                return info[kCGWindowNumber as String] as? CGWindowID
            }
            return nil
        }
    }

    private static func currentApplication(in content: SCShareableContent) -> SCRunningApplication? {
        let pid = ProcessInfo.processInfo.processIdentifier
        return content.applications.first(where: { $0.processID == pid })
            ?? content.windows.lazy.compactMap(\.owningApplication).first(where: { $0.processID == pid })
    }

    private static func filterExcludingSelf(for display: SCDisplay, content: SCShareableContent) -> SCContentFilter {
        if let app = currentApplication(in: content) {
            return SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: [])
        }
        // With no shareable window for this process there is nothing to exclude.
        return SCContentFilter(display: display, excludingWindows: [])
    }

    static func displayScale(for display: SCDisplay) -> CGFloat {
        // 通过 CGDirectDisplay 找到对应的 NSScreen 获取缩放因子
        let displayID = display.displayID
        for screen in NSScreen.screens {
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
               id == displayID {
                return screen.backingScaleFactor
            }
        }
        return 2.0
    }

    /// 检查是否有屏幕录制权限
    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// 请求屏幕录制权限（会弹出系统对话框）
    @discardableResult
    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// 打开系统设置的屏幕录制权限页
    static func openPermissionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
