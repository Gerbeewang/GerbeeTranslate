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

        let filter = SCContentFilter(display: display, excludingWindows: [])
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
