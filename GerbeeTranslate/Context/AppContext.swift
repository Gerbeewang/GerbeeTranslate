import Foundation
import AppKit
import CoreGraphics

/// 应用领域配置（用户可增删改）
struct AppProfile: Codable, Identifiable, Hashable {
    var id: String
    var appName: String
    /// Bundle Identifier 匹配规则：支持精确匹配、前缀匹配（*）与关键字匹配
    var bundleIDPatterns: [String]
    var domain: String
    var customPrompt: String
    /// 专业术语词典：英文 → 建议译法
    var glossary: [String: String]
    var isBuiltIn: Bool
    var enabled: Bool

    /// 判断某个 Bundle ID 是否匹配本配置
    func matches(bundleID: String) -> Bool {
        let target = bundleID.lowercased()
        for pattern in bundleIDPatterns {
            let p = pattern.lowercased()
            if p.hasSuffix("*") {
                if target.hasPrefix(String(p.dropLast())) { return true }
            } else if p == target {
                return true
            } else if target.contains(p) {
                return true
            }
        }
        return false
    }
}

/// 应用配置库
@MainActor
final class AppProfileStore: ObservableObject {
    static let shared = AppProfileStore()

    @Published var profiles: [AppProfile] = []
    /// 全局自定义术语（不属于任何特定应用）
    @Published var globalGlossary: [String: String] = [:]

    private init() {
        load()
    }

    func profile(forBundleID bundleID: String) -> AppProfile? {
        profiles.first { $0.enabled && $0.matches(bundleID: bundleID) }
    }

    func load() {
        let url = AppPaths.appProfilesFile
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(StoredData.self, from: data) {
            profiles = decoded.profiles
            globalGlossary = decoded.globalGlossary
        } else {
            profiles = Self.builtIn
            globalGlossary = [:]
            save()
        }
    }

    func save() {
        AppPaths.ensureDirectories()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = StoredData(profiles: profiles, globalGlossary: globalGlossary)
        if let d = try? enc.encode(data) { try? d.write(to: AppPaths.appProfilesFile) }
    }

    func add(_ profile: AppProfile) {
        profiles.append(profile)
        save()
    }

    func update(_ profile: AppProfile) {
        if let i = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[i] = profile
            save()
        }
    }

    func delete(_ profile: AppProfile) {
        profiles.removeAll { $0.id == profile.id }
        save()
    }

    func resetToDefaults() {
        profiles = Self.builtIn
        save()
    }

    private struct StoredData: Codable {
        var profiles: [AppProfile]
        var globalGlossary: [String: String]
    }

    // MARK: - 预设应用配置

    /// 首批预设应用。
    /// 注意：Bundle ID 通过「动态读取 + 模式匹配」确定，不写死单一值——
    /// 例如本机的 Final Cut Pro 是 Creator Studio 版，其 Bundle ID 与 App Store 版不同。
    static let builtIn: [AppProfile] = [
        AppProfile(
            id: "finalcut",
            appName: "Final Cut Pro",
            bundleIDPatterns: ["com.apple.FinalCut", "com.apple.FinalCutPro", "finalcut", "FinalCut"],
            domain: "Professional Video Editing / 视频剪辑、后期制作",
            customPrompt: "当前软件是 Final Cut Pro（专业视频剪辑软件）。界面术语请采用 Apple 官方中文译法，例如 Timeline=时间线、Clip=片段、Inspector=检查器、Viewer=检视器、Library=资源库、Event=事件、Skimmer=浏览定位器、Magnetic Timeline=磁性时间线、Compound Clip=复合片段、Proxy=代理媒体、Keyframe=关键帧、Color Correction=色彩校正、Exposure=曝光。保留时间码、帧率、文件名与快捷键。",
            glossary: [
                "Timeline": "时间线", "Clip": "片段", "Compound Clip": "复合片段",
                "Magnetic Timeline": "磁性时间线", "Skimmer": "浏览定位器",
                "Inspector": "检查器", "Viewer": "检视器", "Library": "资源库",
                "Event": "事件", "Project": "项目", "Proxy": "代理媒体",
                "Render": "渲染", "Keyframe": "关键帧", "Color Correction": "色彩校正",
                "Exposure": "曝光", "Light Leak": "漏光", "Light Source": "光源",
            ],
            isBuiltIn: true, enabled: true
        ),
        AppProfile(
            id: "pixelmator",
            appName: "Pixelmator Pro",
            bundleIDPatterns: ["com.pixelmatorteam.PixelmatorPro", "com.pixelmatorteam", "pixelmator", "Pixelmator"],
            domain: "Image Editing, Layers, Design / 图像处理、图层、设计",
            customPrompt: "当前软件是 Pixelmator Pro（图像处理与设计软件）。图层、蒙版、混合模式等术语请采用图像处理领域的通用译法：Layer=图层、Mask=蒙版、Blend Mode=混合模式、Adjustment=调整、Selection=选区、Clone=仿制、Retouch=修饰、Feather=羽化、Opacity=不透明度、Layer Style=图层样式。",
            glossary: [
                "Layer": "图层", "Mask": "蒙版", "Blend Mode": "混合模式",
                "Adjustment": "调整", "Selection": "选区", "Feather": "羽化",
                "Opacity": "不透明度", "Layer Style": "图层样式", "Clone": "仿制",
                "Retouch": "修饰", "Curves": "曲线", "Levels": "色阶",
            ],
            isBuiltIn: true, enabled: true
        ),
        AppProfile(
            id: "safari",
            appName: "Safari",
            bundleIDPatterns: ["com.apple.Safari"],
            domain: "Web, Internet / 网页、互联网",
            customPrompt: "当前软件是 Safari 浏览器，文字来自网页内容。请按互联网与网页语境翻译，保留 URL、域名、HTML 术语与品牌名称。",
            glossary: [:],
            isBuiltIn: true, enabled: true
        ),
        AppProfile(
            id: "chrome",
            appName: "Google Chrome",
            bundleIDPatterns: ["com.google.Chrome", "com.google.Chrome.canary", "com.google.Chrome.beta"],
            domain: "Web, Internet / 网页、互联网",
            customPrompt: "当前软件是 Google Chrome 浏览器，文字来自网页内容。请按互联网与网页语境翻译，保留 URL、域名与品牌名称。",
            glossary: [:],
            isBuiltIn: true, enabled: true
        ),
        AppProfile(
            id: "excel",
            appName: "Microsoft Excel",
            bundleIDPatterns: ["com.microsoft.Excel"],
            domain: "Spreadsheet, Data Analysis / 电子表格、数据分析",
            customPrompt: "当前软件是 Microsoft Excel（电子表格软件）。请采用电子表格领域译法：Cell=单元格、Formula=公式、Worksheet=工作表、Workbook=工作簿、Range=区域、PivotTable=数据透视表、Filter=筛选、Sort=排序。公式、函数名与单元格引用（如 A1、$B$2）必须保持原样。",
            glossary: [
                "Cell": "单元格", "Formula": "公式", "Worksheet": "工作表",
                "Workbook": "工作簿", "Range": "区域", "PivotTable": "数据透视表",
                "Filter": "筛选", "Sort": "排序", "Chart": "图表",
            ],
            isBuiltIn: true, enabled: true
        ),
        AppProfile(
            id: "xcode",
            appName: "Xcode",
            bundleIDPatterns: ["com.apple.dt.Xcode"],
            domain: "Software Development, Programming / 软件开发、编程",
            customPrompt: "当前软件是 Xcode（软件开发工具）。代码、标识符、API 名称、文件名与快捷键必须保持原样不翻译。界面术语采用开发者社区通用译法：Build=构建、Scheme=方案、Target=目标、Framework=框架、Breakpoint=断点、Debugger=调试器、Console=控制台。",
            glossary: [
                "Build": "构建", "Scheme": "方案", "Target": "目标",
                "Framework": "框架", "Breakpoint": "断点", "Debugger": "调试器",
                "Console": "控制台", "Workspace": "工作区", "Refactor": "重构",
            ],
            isBuiltIn: true, enabled: true
        ),
        AppProfile(
            id: "blender",
            appName: "Blender",
            bundleIDPatterns: ["org.blenderfoundation.blender", "blender"],
            domain: "3D Modeling, Rendering / 三维建模、渲染",
            customPrompt: "当前软件是 Blender（三维建模与渲染软件）。请采用三维领域译法：Mesh=网格、Modifier=修改器、Shader=着色器、Rendering=渲染、UV Mapping=UV 贴图、Armature=骨架、Sculpt=雕刻、Geometry Nodes=几何节点、Viewport=视图。",
            glossary: [
                "Mesh": "网格", "Modifier": "修改器", "Shader": "着色器",
                "Rendering": "渲染", "Armature": "骨架", "Sculpt": "雕刻",
                "Viewport": "视图", "Material": "材质", "Texture": "纹理",
            ],
            isBuiltIn: true, enabled: true
        ),
        AppProfile(
            id: "photoshop",
            appName: "Adobe Photoshop",
            bundleIDPatterns: ["com.adobe.Photoshop", "com.adobe.PhotoshopBeta"],
            domain: "Image Editing, Photography / 图像处理、摄影",
            customPrompt: "当前软件是 Adobe Photoshop。请采用图像处理领域译法：Layer=图层、Mask=蒙版、Blend Mode=混合模式、Smart Object=智能对象、Adjustment Layer=调整图层、Filter=滤镜、Brush=画笔、Layer Mask=图层蒙版。",
            glossary: [
                "Layer": "图层", "Mask": "蒙版", "Blend Mode": "混合模式",
                "Smart Object": "智能对象", "Adjustment Layer": "调整图层",
                "Filter": "滤镜", "Brush": "画笔", "Layer Mask": "图层蒙版",
            ],
            isBuiltIn: true, enabled: true
        ),
        AppProfile(
            id: "affinity",
            appName: "Affinity",
            bundleIDPatterns: ["com.seriflabs.affinity", "com.seriflabs", "affinity"],
            domain: "Graphic Design, Publishing / 平面设计、出版",
            customPrompt: "当前软件是 Affinity 系列设计软件。请采用平面设计与出版领域译法：Layer=图层、Artboard=画板、Spread=跨页、Bleed=出血、Master Page=母版页、Vector=矢量、Rasterize=栅格化。",
            glossary: [
                "Layer": "图层", "Artboard": "画板", "Spread": "跨页",
                "Bleed": "出血", "Master Page": "母版页", "Vector": "矢量",
                "Rasterize": "栅格化", "Fill": "填充", "Stroke": "描边",
            ],
            isBuiltIn: true, enabled: true
        ),
    ]
}

/// 智能应用识别器
@MainActor
final class AppContextDetector: ObservableObject {
    static let shared = AppContextDetector()

    // 设置开关
    @Published var detectApp: Bool {
        didSet { UserDefaults.standard.set(detectApp, forKey: "ctx.detectApp") }
    }
    @Published var detectDomain: Bool {
        didSet { UserDefaults.standard.set(detectDomain, forKey: "ctx.detectDomain") }
    }
    @Published var useGlossary: Bool {
        didSet { UserDefaults.standard.set(useGlossary, forKey: "ctx.useGlossary") }
    }
    @Published var useWindowTitle: Bool {
        didSet { UserDefaults.standard.set(useWindowTitle, forKey: "ctx.useWindowTitle") }
    }
    /// API 模式下是否发送应用上下文
    @Published var sendContextToAPI: Bool {
        didSet { UserDefaults.standard.set(sendContextToAPI, forKey: "ctx.sendToAPI") }
    }
    /// 截图时用户临时指定的模式：nil = 自动识别
    @Published var overrideProfileID: String? {
        didSet { UserDefaults.standard.set(overrideProfileID, forKey: "ctx.override") }
    }
    /// 最近一次识别到的上下文（供界面展示）
    @Published var lastContext: AppContext?

    /// 我方自己的 Bundle ID，用于排除自身窗口
    let selfBundleID = Bundle.main.bundleIdentifier ?? "com.gerbee.GerbeeTranslate"

    private init() {
        let d = UserDefaults.standard
        detectApp = d.object(forKey: "ctx.detectApp") as? Bool ?? true
        detectDomain = d.object(forKey: "ctx.detectDomain") as? Bool ?? true
        useGlossary = d.object(forKey: "ctx.useGlossary") as? Bool ?? true
        useWindowTitle = d.object(forKey: "ctx.useWindowTitle") as? Bool ?? true
        sendContextToAPI = d.object(forKey: "ctx.sendToAPI") as? Bool ?? true
        overrideProfileID = d.string(forKey: "ctx.override")
    }

    /// 截图前调用：记录前台应用信息。
    /// 必须在显示我方截图界面之前调用，否则会把 GerbeeTranslate 自己识别为当前应用。
    func captureFrontmostApp() -> Snapshot {
        let app = NSWorkspace.shared.frontmostApplication
        let snapshot = Snapshot(
            appName: app?.localizedName ?? "",
            bundleID: app?.bundleIdentifier ?? "",
            pid: app?.processIdentifier ?? 0,
            isSelf: app?.bundleIdentifier == selfBundleID
        )
        AppPaths.log("frontmost before capture: \(snapshot.appName) [\(snapshot.bundleID)] pid=\(snapshot.pid)")
        return snapshot
    }

    struct Snapshot {
        var appName: String
        var bundleID: String
        var pid: Int32
        var isSelf: Bool
    }

    /// Context for text entry without a screen rectangle. Use the saved PID before showing our window.
    func context(for frontmost: Snapshot) -> AppContext? {
        guard detectApp else { return nil }
        let override = ToolbarPreferences.shared.resolvedOverride()
        if override.mode != .auto { return manualContext(profileID: override.profileID) }
        guard !frontmost.isSelf, !frontmost.bundleID.isEmpty else { return nil }
        let profile = AppProfileStore.shared.profile(forBundleID: frontmost.bundleID)
        let window = listWindows().first { $0.pid == frontmost.pid }
        let context = AppContext(appName: frontmost.appName, bundleID: frontmost.bundleID,
                                 pid: frontmost.pid, windowTitle: useWindowTitle ? window?.title : nil,
                                 windowBounds: window?.bounds, profileID: profile?.id,
                                 domain: detectDomain ? profile?.domain : nil, coverage: 1, allWindows: [])
        lastContext = context
        return context
    }

    /// 截图完成后：结合截图区域判定主要上下文
    func resolveContext(selection: CGRect, frontmost: Snapshot) -> AppContext {
        let windows = listWindows()
        let area = max(1, selection.width * selection.height)

        var infos: [AppContext.WindowInfo] = []
        for w in windows {
            // 排除自身窗口
            if w.bundleID == selfBundleID { continue }
            let inter = w.bounds.intersection(selection)
            guard !inter.isNull, inter.width > 1, inter.height > 1 else { continue }
            let coverage = (inter.width * inter.height) / area
            guard coverage > 0.02 else { continue }
            infos.append(AppContext.WindowInfo(
                appName: w.appName, bundleID: w.bundleID, pid: w.pid,
                title: w.title, bounds: w.bounds, intersection: inter, coverage: coverage
            ))
        }
        infos.sort { $0.coverage > $1.coverage }

        // 优先：覆盖面积最大的有效窗口
        guard let top = infos.first else {
            // 无法确定应用 → 通用翻译模式
            let ctx = AppContext(appName: "", bundleID: "", pid: 0, windowTitle: nil,
                                 windowBounds: nil, profileID: nil, domain: nil,
                                 coverage: 0, allWindows: [])
            lastContext = ctx
            return ctx
        }

        let profile: AppProfile?
        if detectApp {
            profile = AppProfileStore.shared.profile(forBundleID: top.bundleID)
        } else {
            profile = nil
        }

        let ctx = AppContext(
            appName: top.appName,
            bundleID: top.bundleID,
            pid: top.pid,
            windowTitle: useWindowTitle ? top.title : nil,
            windowBounds: top.bounds,
            profileID: profile?.id,
            domain: (detectDomain && profile != nil) ? profile?.domain : nil,
            coverage: top.coverage,
            allWindows: infos
        )
        lastContext = ctx
        AppPaths.log("context: \(top.appName) [\(top.bundleID)] coverage=\(String(format: "%.0f%%", top.coverage * 100)) domain=\(ctx.domain ?? "generic")")
        return ctx
    }

    /// 用户手动指定应用配置时的上下文
    func manualContext(profileID: String?) -> AppContext {
        guard let id = profileID, let p = AppProfileStore.shared.profiles.first(where: { $0.id == id }) else {
            let ctx = AppContext(appName: "", bundleID: "", pid: 0, windowTitle: nil,
                                 windowBounds: nil, profileID: nil, domain: nil,
                                 coverage: 0, allWindows: [])
            lastContext = ctx
            return ctx
        }
        let ctx = AppContext(appName: p.appName, bundleID: p.bundleIDPatterns.first ?? "",
                             pid: 0, windowTitle: nil, windowBounds: nil,
                             profileID: p.id, domain: detectDomain ? p.domain : nil,
                             coverage: 1, allWindows: [])
        lastContext = ctx
        return ctx
    }

    // MARK: - 窗口枚举

    struct WindowRecord {
        var appName: String
        var bundleID: String
        var pid: Int32
        var title: String?
        var bounds: CGRect
    }

    /// 使用 CGWindowListCopyWindowInfo 获取当前所有窗口
    private func listWindows() -> [WindowRecord] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        // 建立 pid → 应用信息映射
        var pidMap: [Int32: (String, String)] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guard let bid = app.bundleIdentifier else { continue }
            pidMap[app.processIdentifier] = (app.localizedName ?? bid, bid)
        }

        var records: [WindowRecord] = []
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32 else { continue }
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any] else { continue }
            guard let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            guard rect.width > 40, rect.height > 40 else { continue }
            let appInfo = pidMap[pid]
            let appName = (info[kCGWindowOwnerName as String] as? String) ?? appInfo?.0 ?? "Unknown"
            let bundleID = appInfo?.1 ?? ""
            // 窗口标题需要屏幕录制权限才能读取；无权限时为 nil
            let title = info[kCGWindowName as String] as? String
            records.append(WindowRecord(appName: appName, bundleID: bundleID, pid: pid,
                                        title: title, bounds: rect))
        }
        return records
    }
}
