import SwiftUI

/// 外观设置
struct AppearanceSettingsView: View {
    @ObservedObject private var store = AppearanceStore.shared
    @State private var previewText = "译文预览 Translation Preview"
    @State private var customColorEnabled = false
    @State private var color = Color.black

    var body: some View {
        Form {
            Section("翻译字体") {
                Picker("字体", selection: $store.style.fontName) {
                    ForEach(AppearanceStore.availableFonts, id: \.self) { f in
                        Text(f).tag(f)
                    }
                }
                LabeledContent("字体缩放") {
                    HStack {
                        Slider(value: $store.style.fontScale, in: 0.6...1.6, step: 0.05)
                        Text(String(format: "%.0f%%", store.style.fontScale * 100))
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 50, alignment: .trailing)
                    }
                }
                LabeledContent("最大字号") {
                    HStack {
                        Slider(value: $store.style.maxFontSize, in: 14...60, step: 1)
                        Text("\(Int(store.style.maxFontSize))")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                LabeledContent("最小字号") {
                    HStack {
                        Slider(value: $store.style.minFontSize, in: 6...20, step: 1)
                        Text("\(Int(store.style.minFontSize))")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                Text("译文会根据原文区域大小自动换行并调整字号，尽量保持原文的对齐方式和段落结构。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("文字颜色") {
                Toggle("自定义文字颜色", isOn: $customColorEnabled)
                    .onChange(of: customColorEnabled) { _, newValue in
                        store.style.customTextColor = newValue ? NSColor(color) : nil
                    }
                if customColorEnabled {
                    ColorPicker("颜色", selection: $color)
                        .onChange(of: color) { _, newValue in
                            store.style.customTextColor = NSColor(newValue)
                        }
                }
                Text("未启用时自动根据背景明暗选择黑色或白色文字。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("翻译区域") {
                LabeledContent("背景衬底不透明度") {
                    HStack {
                        Slider(value: $store.style.backdropOpacity, in: 0.3...1.0, step: 0.05)
                        Text(String(format: "%.0f%%", store.style.backdropOpacity * 100))
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 50, alignment: .trailing)
                    }
                }
                Text("译文比原文长时，会在溢出区域加一层柔和的半透明背景，避免压住下方内容看不清。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("悬浮窗口行为") {
                Toggle("翻译窗口始终置顶", isOn: $store.alwaysOnTop)
                LabeledContent("自动关闭时间") {
                    HStack {
                        Slider(value: $store.style.autoCloseSeconds, in: 0...120, step: 5)
                        Text(store.style.autoCloseSeconds == 0 ? "不自动关闭" : "\(Int(store.style.autoCloseSeconds)) 秒")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 90, alignment: .trailing)
                    }
                }
                Text("截图译文默认无边框覆盖在原文位置，鼠标可直接操作下方软件。按住 Option 显示操作，也可从菜单「查看截图译文…」查看并复制译文。按 Esc 或选择菜单「清除截图译文」关闭覆盖。滚动或切换窗口时，覆盖会自动移除。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("预览") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(previewText)
                        .font(.custom(store.style.fontName, size: 16 * store.style.fontScale))
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.gray.opacity(0.15))
                        .cornerRadius(6)
                    Text("字体：\(store.style.fontName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("重置") {
                Button("恢复默认外观") {
                    store.style = OverlayStyle()
                    customColorEnabled = false
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            if let c = store.style.customTextColor {
                customColorEnabled = true
                color = Color(c)
            }
        }
    }
}
