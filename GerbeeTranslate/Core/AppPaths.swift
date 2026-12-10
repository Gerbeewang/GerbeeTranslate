import Foundation

/// 应用内所有目录的唯一事实来源。
/// 模型与应用程序分离：删除 .app 不会影响 ~/Library/Application Support/GerbeeTranslate 下的模型文件。
enum AppPaths {
    private static let logLock = NSLock()
    static let appSupport: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("GerbeeTranslate", isDirectory: true)
    }()

    static var ocrModels: URL { appSupport.appendingPathComponent("OCRModels", isDirectory: true) }
    static var llmModels: URL { appSupport.appendingPathComponent("LLMModels", isDirectory: true) }
    static var config: URL { appSupport.appendingPathComponent("Config", isDirectory: true) }
    static var cache: URL { appSupport.appendingPathComponent("Cache", isDirectory: true) }
    static var logs: URL { appSupport.appendingPathComponent("Logs", isDirectory: true) }
    static var coreMLCache: URL { cache.appendingPathComponent("coreml", isDirectory: true) }
    static var downloadCache: URL { cache.appendingPathComponent("downloads", isDirectory: true) }
    static var ocrTemp: URL { cache.appendingPathComponent("ocr", isDirectory: true) }

    static var ocrRegistry: URL { config.appendingPathComponent("ocr_models.json") }
    static var llmRegistry: URL { config.appendingPathComponent("llm_models.json") }
    static var settingsFile: URL { config.appendingPathComponent("settings.json") }
    static var appProfilesFile: URL { config.appendingPathComponent("app_profiles.json") }

    /// 打包在 .app 内的 Helper 可执行文件目录。
    /// 构建脚本把 Helper 放在 Contents/Helpers/；这里按候选顺序查找，
    /// 找不到时回退到开发期的 build/helpers。
    static var helperDirectory: URL {
        let fm = FileManager.default
        var candidates: [URL] = []
        // 1) Contents/Helpers/（build_all.sh 的打包位置）
        candidates.append(Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers", isDirectory: true))
        // 2) Contents/Resources/Helpers/
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("Helpers", isDirectory: true))
        }
        // 3) Contents/MacOS/helpers/（开发期回退）
        if let exe = Bundle.main.executableURL {
            candidates.append(exe.deletingLastPathComponent()
                .appendingPathComponent("helpers", isDirectory: true))
        }
        for dir in candidates where fm.fileExists(atPath: dir.path) {
            return dir
        }
        // 4) 源码目录下的 build/helpers（直接从 Xcode 运行时）
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("build/helpers", isDirectory: true)
    }

    static func helper(_ name: String) -> URL {
        helperDirectory.appendingPathComponent(name)
    }

    /// 创建全部目录（幂等）
    static func ensureDirectories() {
        let fm = FileManager.default
        for dir in [appSupport, ocrModels, llmModels, config, cache, logs,
                    coreMLCache, downloadCache, ocrTemp] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    static func log(_ message: String) {
        logLock.withLock {
            let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
            let url = logs.appendingPathComponent("gerbee.log")
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
