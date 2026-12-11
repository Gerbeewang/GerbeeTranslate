import AppKit
import SwiftUI

@MainActor
final class CoffeeSupportWindowController {
    static let shared = CoffeeSupportWindowController()

    private var panel: NSPanel?

    private init() {}

    func show() {
        if panel == nil {
            let window = CoffeeSupportPanel(contentRect: NSRect(x: 0, y: 0, width: 628, height: 510),
                                            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "请作者喝杯咖啡"
            window.contentMinSize = NSSize(width: 350, height: 370)
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllApplications, .fullScreenAuxiliary, .transient]
            window.contentView = NSHostingView(rootView: CoffeeSupportView(close: { [weak window] in window?.close() }))
            panel = window
        }

        guard let panel else { return }
        if !panel.isVisible || !panel.isOnActiveSpace {
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            if let visible = screen?.visibleFrame {
                let width = min(panel.frame.width, visible.width - 24)
                let height = min(panel.frame.height, visible.height - 24)
                panel.setFrame(NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2,
                                      width: width, height: height), display: false)
            } else {
                panel.center()
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        let hasWeChat = NSImage(named: "CoffeeWeChatPay") != nil
        let hasAlipay = NSImage(named: "CoffeeAlipay") != nil
        AppPaths.log("coffee support window opened wechatAsset=\(hasWeChat) alipayAsset=\(hasAlipay)")
    }
}

private final class CoffeeSupportPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct CoffeeSupportView: View {
    var close: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 16) {
                    if close == nil {
                        Text("请作者喝杯咖啡")
                            .font(.title2.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 20) { codes }
                        VStack(spacing: 20) { codes }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity)
            }
            Divider()
            HStack {
                Text("请使用对应的 App 扫码")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if let close {
                    Button("关闭", action: close).keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder private var codes: some View {
        code("微信支付", asset: "CoffeeWeChatPay")
        code("支付宝", asset: "CoffeeAlipay")
    }

    private func code(_ label: String, asset: NSImage.Name) -> some View {
        VStack(spacing: 8) {
            Text(label).font(.headline)
            Group {
                if let original = NSImage(named: asset) {
                    Image(nsImage: original)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .accessibilityLabel("\(label)收款码")
                } else {
                    Text("收款码暂不可用").foregroundStyle(.black)
                }
            }
            .frame(width: 264, height: 396)
            .padding(6)
            .background(.white, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
