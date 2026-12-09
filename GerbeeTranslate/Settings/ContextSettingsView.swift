import SwiftUI

/// 智能上下文设置
struct ContextSettingsView: View {
    @ObservedObject private var detector = AppContextDetector.shared
    @ObservedObject private var store = AppProfileStore.shared
    @State private var editing: AppProfile?
    @State private var newGlossaryKey = ""
    @State private var newGlossaryValue = ""

    var body: some View {
        Form {
            Section("智能识别") {
                Toggle("自动识别当前应用", isOn: $detector.detectApp)
                Toggle("自动识别专业领域", isOn: $detector.detectDomain)
                Toggle("使用应用专属词典", isOn: $detector.useGlossary)
                Toggle("使用窗口标题辅助理解", isOn: $detector.useWindowTitle)
                Text("截图或翻译选中文字前，软件会先记录当前前台应用，再显示自己的界面，因此不会把 GerbeeTranslate 误认为原始应用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("当截图区域横跨多个应用窗口时，按交集面积选择覆盖最大的窗口作为主要上下文；无法确定应用时使用通用翻译模式。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("最近识别结果") {
                if let ctx = detector.lastContext {
                    if ctx.bundleID.isEmpty {
                        Text("未识别到应用（通用翻译模式）")
                            .foregroundStyle(.secondary)
                    } else {
                        LabeledContent("应用") { Text(ctx.appName) }
                        LabeledContent("Bundle ID") {
                            Text(ctx.bundleID)
                                .font(.system(size: 11, design: .monospaced))
                        }
                        LabeledContent("专业领域") {
                            Text(ctx.domain ?? "通用")
                        }
                        if let title = ctx.windowTitle {
                            LabeledContent("窗口标题") { Text(title).lineLimit(1) }
                        }
                        LabeledContent("覆盖面积") {
                            Text(String(format: "%.0f%%", ctx.coverage * 100))
                        }
                        if ctx.allWindows.count > 1 {
                            LabeledContent("涉及窗口") {
                                VStack(alignment: .trailing, spacing: 2) {
                                    ForEach(ctx.allWindows.prefix(4), id: \.bundleID) { w in
                                        Text("\(w.appName) \(String(format: "%.0f%%", w.coverage * 100))")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    Text("尚无识别记录。截图或翻译选中文字后，这里会显示识别到的应用与领域。")
                        .foregroundStyle(.secondary)
                }
            }

            Section("截图时的上下文模式") {
                Picker("默认模式", selection: Binding(
                    get: { ToolbarPreferences.shared.contextOverride },
                    set: { ToolbarPreferences.shared.contextOverride = $0 }
                )) {
                    Text("自动识别").tag("")
                    Text("通用翻译").tag("__generic__")
                    ForEach(store.profiles.filter(\.enabled)) { p in
                        Text(p.appName).tag(p.id)
                    }
                }
                Text("默认自动识别，不增加多余操作。也可以在截图工具栏中临时选择。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("应用配置管理") {
                ForEach(store.profiles) { profile in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(profile.appName)
                                    .font(.system(size: 13, weight: .medium))
                                if profile.isBuiltIn {
                                    Text("预设")
                                        .font(.system(size: 10))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.15))
                                        .cornerRadius(4)
                                }
                            }
                            Text(profile.domain)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text(profile.bundleIDPatterns.joined(separator: " · "))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                            if !profile.glossary.isEmpty {
                                Text("术语：\(profile.glossary.count) 条")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { profile.enabled },
                            set: { newValue in
                                var p = profile
                                p.enabled = newValue
                                store.update(p)
                            }
                        ))
                        .labelsHidden()
                        Button("编辑") {
                            editing = profile
                        }
                        .controlSize(.small)
                        Button(role: .destructive) {
                            store.delete(profile)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 3)
                }
                HStack {
                    Button("添加应用配置…") {
                        editing = AppProfile(id: UUID().uuidString, appName: "", bundleIDPatterns: [],
                                             domain: "", customPrompt: "", glossary: [:],
                                             isBuiltIn: false, enabled: true)
                    }
                    Spacer()
                    Button("恢复预设") { store.resetToDefaults() }
                }
            }

            Section("全局专业术语词典") {
                if store.globalGlossary.isEmpty {
                    Text("还没有全局术语。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.globalGlossary.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                        HStack {
                            Text(key).font(.system(size: 12, design: .monospaced))
                            Image(systemName: "arrow.right").font(.system(size: 9))
                            Text(value).font(.system(size: 12))
                            Spacer()
                            Button(role: .destructive) {
                                store.globalGlossary.removeValue(forKey: key)
                                store.save()
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                        }
                    }
                }
                HStack {
                    TextField("英文/原文", text: $newGlossaryKey)
                        .font(.system(size: 12, design: .monospaced))
                    Image(systemName: "arrow.right").font(.system(size: 9))
                    TextField("建议译法", text: $newGlossaryValue)
                    Button("添加") {
                        let k = newGlossaryKey.trimmingCharacters(in: .whitespaces)
                        let v = newGlossaryValue.trimmingCharacters(in: .whitespaces)
                        guard !k.isEmpty, !v.isEmpty else { return }
                        store.globalGlossary[k] = v
                        store.save()
                        newGlossaryKey = ""
                        newGlossaryValue = ""
                    }
                    .controlSize(.small)
                }
                Text("术语词典用于辅助模型理解，不是机械替换。模型会结合上下文判断是否采用词典中的译法。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("隐私") {
                Toggle("API 模式下发送应用上下文", isOn: $detector.sendContextToAPI)
                Text("本地模型模式下，所有上下文处理都在你的 Mac 本地完成。API 模式下，默认只发送 OCR 文字、应用名称、专业领域、你允许的窗口标题和必要的术语词典，不会上传原始截图。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .sheet(item: $editing) { profile in
            AppProfileEditor(profile: profile) { updated in
                if store.profiles.contains(where: { $0.id == updated.id }) {
                    store.update(updated)
                } else {
                    store.add(updated)
                }
                editing = nil
            } onCancel: {
                editing = nil
            }
            .frame(minWidth: 640, idealWidth: 640, minHeight: 740, idealHeight: 740)
        }
    }
}

/// 应用配置编辑器
struct AppProfileEditor: View {
    @State var profile: AppProfile
    let onSave: (AppProfile) -> Void
    let onCancel: () -> Void

    @State private var bundleIDText: String = ""
    @State private var glossaryEntries: [(String, String)] = []
    @State private var newKey = ""
    @State private var newValue = ""
    @State private var errorText: String?
    @State private var pickingApp = false
    @State private var installedApps: [(String, String)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(profile.isBuiltIn ? "编辑预设应用" : "编辑应用配置")
                .font(.headline)
                .padding()

            Divider()

            Form {
                Section("应用信息") {
                    TextField("应用名称", text: $profile.appName)
                    HStack {
                        TextField("Bundle Identifier（多个用逗号分隔，支持 * 前缀匹配）", text: $bundleIDText)
                            .font(.system(size: 11, design: .monospaced))
                        Button("从已安装应用选择…") {
                            loadInstalledApps()
                            pickingApp = true
                        }
                        .controlSize(.small)
                    }
                    if pickingApp {
                        Picker("选择应用", selection: Binding(
                            get: { "" },
                            set: { bid in
                                guard !bid.isEmpty else { return }
                                if let app = installedApps.first(where: { $0.1 == bid }) {
                                    profile.appName = app.0
                                    if bundleIDText.isEmpty {
                                        bundleIDText = bid
                                    } else if !bundleIDText.contains(bid) {
                                        bundleIDText += ", " + bid
                                    }
                                }
                                pickingApp = false
                            }
                        )) {
                            Text("请选择…").tag("")
                            ForEach(installedApps, id: \.1) { app in
                                Text("\(app.0) (\(app.1))").tag(app.1)
                            }
                        }
                    }
                    Text("Bundle ID 从系统动态读取，不假设固定值。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("专业领域") {
                    TextField("领域描述", text: $profile.domain)
                    Text("示例：Professional Video Editing / 视频剪辑、后期制作")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("自定义翻译提示词") {
                    TextEditor(text: $profile.customPrompt)
                        .font(.system(size: 11))
                        .frame(minHeight: 100)
                    Text("会追加到发送给模型的系统提示词中，用于指导该领域的术语选择。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("专业术语词典") {
                    ForEach(glossaryEntries.indices, id: \.self) { i in
                        HStack {
                            Text(glossaryEntries[i].0)
                                .font(.system(size: 12, design: .monospaced))
                            Image(systemName: "arrow.right").font(.system(size: 9))
                            Text(glossaryEntries[i].1).font(.system(size: 12))
                            Spacer()
                            Button(role: .destructive) {
                                glossaryEntries.remove(at: i)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                        }
                    }
                    HStack {
                        TextField("原文", text: $newKey)
                            .font(.system(size: 12, design: .monospaced))
                        Image(systemName: "arrow.right").font(.system(size: 9))
                        TextField("建议译法", text: $newValue)
                        Button("添加") {
                            let k = newKey.trimmingCharacters(in: .whitespaces)
                            let v = newValue.trimmingCharacters(in: .whitespaces)
                            guard !k.isEmpty, !v.isEmpty else { return }
                            glossaryEntries.append((k, v))
                            newKey = ""
                            newValue = ""
                        }
                        .controlSize(.small)
                    }
                    Text("术语用于辅助模型，不是机械替换。例如 Light 在不同上下文可能是「灯光」「浅色」或保留英文。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let err = errorText {
                    Section { Text(err).foregroundStyle(.red).font(.system(size: 11)) }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    let name = profile.appName.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else {
                        errorText = "请填写应用名称"
                        return
                    }
                    let patterns = bundleIDText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    guard !patterns.isEmpty else {
                        errorText = "请至少填写一个 Bundle Identifier"
                        return
                    }
                    profile.appName = name
                    profile.bundleIDPatterns = patterns
                    var g: [String: String] = [:]
                    for (k, v) in glossaryEntries { g[k] = v }
                    profile.glossary = g
                    onSave(profile)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding()
        }
        // 尺寸由调用方（sheet 容器）给定
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            bundleIDText = profile.bundleIDPatterns.joined(separator: ", ")
            glossaryEntries = profile.glossary.sorted(by: { $0.key < $1.key }).map { ($0.key, $0.value) }
        }
    }

    /// 动态读取已安装应用的名称与 Bundle ID
    private func loadInstalledApps() {
        var result: [(String, String)] = []
        for dir in ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"] {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                let plist = "\(dir)/\(item)/Contents/Info.plist"
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: plist)),
                      let obj = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      let bid = obj["CFBundleIdentifier"] as? String else { continue }
                let name = (obj["CFBundleDisplayName"] as? String)
                    ?? (obj["CFBundleName"] as? String)
                    ?? String(item.dropLast(4))
                result.append((name, bid))
            }
        }
        installedApps = result.sorted { $0.0 < $1.0 }
    }
}
