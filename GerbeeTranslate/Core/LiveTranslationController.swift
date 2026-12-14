import AppKit
import CryptoKit
import SwiftUI

/// Coordinates capture and inference separately so a slow model cannot queue up old frames.
@MainActor
final class LiveTranslationController: ObservableObject {
    static let shared = LiveTranslationController()

    @Published private(set) var isActive = false
    @Published private(set) var isPaused = false
    @Published private(set) var status = ""
    @Published private(set) var followUp: TranslationFollowUpSession?
    @Published var target: Language? {
        didSet { if target != oldValue { updatePresentation(reset: true) } }
    }
    @Published var model: ModelSelection = .local(modelID: nil) {
        didSet {
            if model != oldValue {
                updateModelHold()
                updatePresentation(reset: true)
            }
        }
    }

    private struct Frame {
        let image: CGImage
        let digest: SHA256.Digest?
        let lines: [OCRLine]
    }

    private struct CacheKey: Hashable {
        let original: String
        let target: Language
        let model: ModelSelection
    }

    private var selection: SelectionResult?
    private var context: AppContext?
    private var sourcePID: pid_t = 0
    private var sourceIsFrontmost = true
    private var isSelecting = false
    private var captureTask: Task<Void, Never>?
    private var inferenceTask: Task<Void, Never>?
    private var sessionID = UUID()
    private var presentationID = UUID()
    private var captureChange = 0
    private var recentScroll: (time: ContinuousClock.Instant, delta: CGFloat)?
    private var latest: Frame?
    private var departedContext: [String] = []
    @Published private var isFrameCurrent = false
    private var resolvedTarget: Language?
    private var cache: [CacheKey: String] = [:]
    private var cacheOrder: [CacheKey] = []
    private var primaryIDs: [String: Int] = [:]
    private var nextBlockID = 0
    private var retryAfter: ContinuousClock.Instant?
    private var ocrHold: UUID?
    private var llmHold: UUID?
    private var observers: [NSObjectProtocol] = []
    private var displayObserver: NSObjectProtocol?
    private var scrollMonitor: Any?
    private var localKeyMonitor: Any?
    private let overlay = LiveTranslationOverlay()

    private init() {}

    static var interval: Double {
        let saved = UserDefaults.standard.double(forKey: "live.interval")
        return [0.5, 1.0, 2.0, 3.0].contains(saved) ? saved : 1.0
    }

    /// This shortcut also stops an existing session; there is never more than one region.
    func toggle() async {
        if isActive || isSelecting { stop(); return }
        TranslationFlowController.shared.cancelCurrent()
        guard ScreenCapture.hasPermission() else {
            ScreenCapture.requestPermission()
            TextTranslationWindowController.shared.showError(
                ScreenCapture.CaptureError.noPermission.localizedDescription, near: nil)
            return
        }
        let source = AppContextDetector.shared.captureFrontmostApp()
        OverlayWindowController.shared.close(reason: "live-selection")
        TextTranslationWindowController.shared.close()
        let requestID = UUID()
        sessionID = requestID
        isSelecting = true
        let picked = await withCheckedContinuation { (continuation: CheckedContinuation<SelectionResult?, Never>) in
            SelectionOverlayController.shared.begin(frontmost: source) { continuation.resume(returning: $0) }
        }
        guard requestID == sessionID else { return }
        isSelecting = false
        guard let picked else { return }
        start(picked, source: source)
    }

    private func start(_ selection: SelectionResult, source: AppContextDetector.Snapshot) {
        self.selection = selection
        context = resolveContext(selection: selection, source: source)
        sourcePID = source.isSelf ? context?.pid ?? 0 : source.pid
        guard sourcePID > 0 else {
            self.selection = nil
            context = nil
            TextTranslationWindowController.shared.showError("请先切换到要翻译的应用，再框选实时翻译区域。", near: nil)
            return
        }
        sourceIsFrontmost = true
        let prefs = ToolbarPreferences.shared
        target = prefs.userPickedLanguage ? prefs.targetLanguage : nil
        model = .current()
        status = "正在采集…"
        isPaused = false
        isActive = true
        overlay.show(selection: selection, controller: self)
        installObservers()
        ocrHold = OCRService.shared.helper.acquireIdleHold()
        updateModelHold()
        let id = sessionID
        AppPaths.log("[实时 \(trace)] 开始 rect=\(selection.rect) scale=\(selection.scale) interval=\(Self.interval) sourcePID=\(sourcePID)")
        captureTask = Task { [weak self] in
            guard let self else { return }
            do {
                let region = try await ScreenCapture.LiveRegion(selection: selection, sourcePID: self.sourcePID)
                guard self.isCurrent(id) else { return }
                AppPaths.log("[实时 \(self.trace)] 截图区域固定，只采集所选源窗口")
                await self.monitor(region, session: id)
            } catch {
                guard self.isCurrent(id) else { return }
                let message = error.localizedDescription
                self.stop()
                TextTranslationWindowController.shared.showError(message, near: nil)
            }
        }
    }

    private var trace: String { String(sessionID.uuidString.prefix(8)) }

    private func isCurrent(_ id: UUID) -> Bool {
        isActive && sessionID == id && !Task.isCancelled
    }

    private var canMonitor: Bool { isActive && !isPaused && sourceIsFrontmost }

    private func monitor(_ region: ScreenCapture.LiveRegion, session id: UUID) async {
        let clock = ContinuousClock()
        var due = clock.now
        var failures = 0
        while isCurrent(id) {
            if !canMonitor {
                try? await clock.sleep(for: .milliseconds(125))
                due = clock.now
                continue
            }
            try? await clock.sleep(until: due)
            guard isCurrent(id) else { return }
            guard canMonitor else { continue }
            let change = captureChange
            let start = clock.now
            do {
                try await readFrame(region, session: id, change: change)
                failures = 0
                let nextTick = start.advanced(by: .seconds(Self.interval))
                // Keep a 1 s start-to-start cadence and skip ticks if OCR runs long.
                due = nextTick > clock.now ? nextTick : clock.now.advanced(by: .milliseconds(50))
            } catch {
                guard isCurrent(id) else { return }
                guard canMonitor, change == captureChange else { continue }
                failures += 1
                isFrameCurrent = false
                overlay.clearCanvas()
                status = error.localizedDescription
                AppPaths.log("[实时 \(trace)] 采集或 OCR 失败 error=\(error)")
                if failures >= 3 {
                    failures = 0
                    pause()
                    status = "采集失败：\(error.localizedDescription)"
                }
                due = clock.now.advanced(by: .seconds(Self.interval))
            }
        }
    }

    private func canUseFrame(_ region: ScreenCapture.LiveRegion, session id: UUID, change: Int) -> Bool {
        guard isCurrent(id), canMonitor, change == captureChange else { return false }
        guard region.sourceIsVisible else {
            isFrameCurrent = false
            overlay.clearCanvas()
            status = "返回所选窗口后继续"
            return false
        }
        return true
    }

    private func readFrame(_ region: ScreenCapture.LiveRegion, session id: UUID, change: Int) async throws {
        guard canUseFrame(region, session: id, change: change) else { return }
        let image = try await region.capture()
        guard canUseFrame(region, session: id, change: change) else { return }
        let digest = image.dataProvider?.data.map { SHA256.hash(data: $0 as Data) }
        if let digest, let latest, latest.digest == digest,
           image.width == latest.image.width, image.height == latest.image.height {
            if !isFrameCurrent { isFrameCurrent = true; present(latest) }
            scheduleInference()
            return
        }
        let result = try await OCRService.shared.recognize(image)
        guard canUseFrame(region, session: id, change: change) else { return }
        let lines = assignStableIDs(to: result.lines)
        let previousLines = latest?.lines
        if let previousLines, previousLines.map(\.id) != lines.map(\.id), !lines.isEmpty {
            departedContext = boundaryContext(previous: previousLines, current: lines)
        }
        latest = Frame(image: image, digest: digest, lines: lines)
        isFrameCurrent = true
        updatePresentation()
        if lines != previousLines {
            let cached = cachedTranslations(for: lines).count
            AppPaths.log("[实时 \(trace)] OCR lines=\(lines.count) cached=\(cached) pixels=\(image.width)x\(image.height) backend=\(result.backend)")
        }
    }

    private func scheduleInference() {
        guard canMonitor, isFrameCurrent, let frame = latest else { return }
        guard !frame.lines.isEmpty else {
            status = "等待区域出现文字"
            return
        }
        guard let language = resolvedTarget, inferenceTask == nil,
              retryAfter.map({ $0 <= .now }) ?? true else { return }
        let chosenModel = model
        let replyID = presentationID
        let id = sessionID
        var scheduledKeys = Set<CacheKey>()
        var batch: [OCRLine] = []
        var characters = 0
        for line in frame.lines {
            let key = cacheKey(for: line, language: language, model: chosenModel)
            guard !key.original.isEmpty, cache[key] == nil, scheduledKeys.insert(key).inserted else { continue }
            if !batch.isEmpty && (batch.count >= 8 || characters + line.text.count > 900) { break }
            batch.append(line)
            characters += line.text.count
        }
        guard !batch.isEmpty else {
            status = "正在监测 · \(formatInterval) 秒"
            return
        }
        let nearby = referenceLines(for: batch, in: frame.lines, target: language, model: chosenModel)
        status = "翻译 \(batch.count) 个新文字块…"
        AppPaths.log("[实时 \(trace)] 翻译请求 new=\(batch.count) references=\(nearby.count) ids=\(batch.map(\.id)) target=\(language.rawValue) engine=\(chosenModel.engine.rawValue)")
        inferenceTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.sessionID == id, self.presentationID == replyID {
                    self.inferenceTask = nil
                    self.scheduleInference()
                }
            }
            do {
                let response = try await TranslationDispatcher.shared.translateScreenshot(
                    lines: batch, target: language, engine: chosenModel.engine,
                    apiConfigID: chosenModel.apiConfigID, context: self.context, sequence: 0,
                    referenceLines: nearby, localModelID: chosenModel.localModelID)
                guard self.isCurrent(id), self.presentationID == replyID else { return }
                for line in batch {
                    guard let translated = response.translations[line.id], !translated.isEmpty else { continue }
                    self.store(translated, for: self.cacheKey(for: line, language: language, model: chosenModel))
                }
                self.retryAfter = nil
                AppPaths.log("[实时 \(self.trace)] 翻译返回 added=\(response.translations.count) cache=\(self.cache.count)")
                if self.canMonitor, self.isFrameCurrent, let current = self.latest { self.present(current) }
            } catch {
                guard self.isCurrent(id), self.presentationID == replyID, self.canMonitor,
                      self.isFrameCurrent, self.latest?.lines.isEmpty == false else { return }
                self.retryAfter = .now.advanced(by: .seconds(5))
                self.status = error.localizedDescription
                AppPaths.log("[实时 \(self.trace)] 翻译失败 error=\(error)")
            }
        }
    }

    private var formatInterval: String { Self.interval.formatted(.number.precision(.fractionLength(0...1))) }

    private func referenceLines(for batch: [OCRLine], in lines: [OCRLine],
                                target: Language, model: ModelSelection) -> [String] {
        let selected = Set(batch.map(\.id))
        var positions = Set<Int>()
        for (index, line) in lines.enumerated() where selected.contains(line.id) {
            let from = max(0, index - 2)
            let through = min(lines.count - 1, index + 2)
            for position in from...through {
                let other = lines[position]
                if !selected.contains(other.id), cache[cacheKey(for: other, language: target, model: model)] != nil {
                    positions.insert(position)
                }
            }
        }
        let currentKeys = Set(lines.map { Self.normalized($0.text) })
        let departed = departedContext.filter { !currentKeys.contains(Self.normalized($0)) }
        var remaining = 800
        return (departed + positions.sorted().map { lines[$0].text }).prefix(8).compactMap { source in
            guard remaining > 0 else { return nil }
            let text = String(source.prefix(min(remaining, 240)))
            remaining -= text.count
            return text
        }
    }

    /// After scrolling, retain a small boundary from the preceding viewport. It
    /// can finish a sentence split by the edge, but is never a translation item.
    private func boundaryContext(previous: [OCRLine], current: [OCRLine]) -> [String] {
        guard let recentScroll, recentScroll.time.duration(to: .now) < .seconds(4),
              let language = resolvedTarget else { return [] }
        let previousByID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        let shifts = current.compactMap { line in
            previousByID[line.id].map { line.boundingBox.midY - $0.boundingBox.midY }
        }.sorted()
        let movingUp = shifts.isEmpty ? recentScroll.delta < 0 : shifts[shifts.count / 2] < 0
        let currentIDs = Set(current.map(\.id))
        // Nearby edge rows are useful only when their original text was already translated.
        let departed = previous.filter { line in
            !currentIDs.contains(line.id) && cache[cacheKey(for: line, language: language, model: model)] != nil
        }
        return (movingUp ? Array(departed.suffix(2)) : Array(departed.prefix(2))).map(\.text)
    }

    private func present(_ frame: Frame) {
        guard let language = resolvedTarget else { overlay.clearCanvas(); return }
        let translations = cachedTranslations(for: frame.lines)
        let translated = frame.lines.filter { translations[$0.id] != nil }
        if let followUp {
            followUp.update(lines: frame.lines, translations: translations)
        } else if !translated.isEmpty {
            let session = TranslationFollowUpSession(lines: frame.lines, translations: translations,
                                                     target: language, context: context, selection: model)
            session.onInteraction = { [weak self] in self?.pause() }
            session.onTranslationChanged = { [weak self] id, translation in
                guard let self, let latest = self.latest,
                      let line = latest.lines.first(where: { $0.id == id }) else { return }
                self.store(translation, for: self.cacheKey(for: line, language: language, model: self.model))
                if self.isFrameCurrent { self.present(latest) }
            }
            followUp = session
        }
        guard !translated.isEmpty else { overlay.clearCanvas(); return }
        var style = AppearanceStore.shared.style
        style.isRTL = language.isRTL
        let regions = translated.flatMap { $0.sourceRegions ?? [$0.boundingBox] }
        guard let base = OverlayRenderer.inpaint(image: frame.image, regions: regions),
              let result = OverlayRenderer.composite(base: base, lines: translated,
                                                     translations: translations, style: style) else {
            overlay.clearCanvas()
            return
        }
        overlay.draw(result.image, originalSize: CGSize(width: frame.image.width, height: frame.image.height))
    }

    private func cachedTranslations(for lines: [OCRLine]) -> [Int: String] {
        guard let language = resolvedTarget else { return [:] }
        return Dictionary(uniqueKeysWithValues: lines.compactMap { line in
            cache[cacheKey(for: line, language: language, model: model)].map { (line.id, $0) }
        })
    }

    private func cacheKey(for line: OCRLine, language: Language, model: ModelSelection) -> CacheKey {
        CacheKey(original: Self.normalized(line.text), target: language, model: model)
    }

    private func store(_ translation: String, for key: CacheKey) {
        if cache.updateValue(translation, forKey: key) == nil { cacheOrder.append(key) }
        if cacheOrder.count > 1_500 { cache.removeValue(forKey: cacheOrder.removeFirst()) }
    }

    /// Normalize glyph and whitespace variants, but preserve case, numbers, and word edits.
    nonisolated static func normalized(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .folding(options: [.widthInsensitive], locale: nil)
            .replacingOccurrences(of: "[‘’]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: "[“”]", with: "\"", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func assignStableIDs(to lines: [OCRLine]) -> [OCRLine] {
        // A block moving after a scroll retains its identity. Repeated identical
        // words can have multiple positions and reuse one cached translation.
        let previous = Dictionary(grouping: latest?.lines ?? [], by: { Self.normalized($0.text) })
        var used = Set<Int>()
        return lines.map { input in
            let key = Self.normalized(input.text)
            var line = input
            let prior = previous[key]?.filter { !used.contains($0.id) }.min { a, b in
                hypot(a.boundingBox.midX - input.boundingBox.midX, a.boundingBox.midY - input.boundingBox.midY) <
                    hypot(b.boundingBox.midX - input.boundingBox.midX, b.boundingBox.midY - input.boundingBox.midY)
            }
            if let prior {
                line.id = prior.id
            } else if let stable = primaryIDs[key], !used.contains(stable) {
                line.id = stable
            } else {
                nextBlockID += 1
                line.id = nextBlockID
                if primaryIDs.count < 2_000, primaryIDs[key] == nil { primaryIDs[key] = line.id }
            }
            used.insert(line.id)
            return line
        }
    }

    func pause() {
        guard isActive, !isPaused else { return }
        isPaused = true
        captureChange += 1
        status = "已暂停"
        AppPaths.log("[实时 \(trace)] 暂停")
    }

    func resume() {
        guard isActive, isPaused else { return }
        overlay.dismissResults()
        // 暂停期间源窗口可能收到新的内容，恢复前先等下一帧。
        isFrameCurrent = false
        overlay.clearCanvas()
        isPaused = false
        status = sourceIsFrontmost ? "正在采集…" : "返回原应用后继续"
        AppPaths.log("[实时 \(trace)] 继续")
    }

    var canShowResults: Bool { isFrameCurrent && followUp?.translations.isEmpty == false }

    func showResults() {
        guard canShowResults, let followUp else { return }
        pause()
        overlay.showResults(followUp)
    }

    func clearCache() {
        cache.removeAll(keepingCapacity: true)
        cacheOrder.removeAll(keepingCapacity: true)
        updatePresentation(reset: true)
        AppPaths.log("[实时 \(trace)] 清空翻译缓存")
    }

    private func updatePresentation(reset: Bool = false) {
        guard isActive else { return }
        let language = target ?? latest.flatMap { frame in
            // 短暂无字时保留上一帧的语言，避免打断正在进行的翻译或追问。
            frame.lines.isEmpty ? resolvedTarget : Language.defaultTarget(forSourceText: frame.lines.map(\.text).joined(separator: " "))
        }
        if reset || language != resolvedTarget {
            presentationID = UUID()
            inferenceTask?.cancel()
            inferenceTask = nil
            resolvedTarget = language
            retryAfter = nil
            departedContext = []
            overlay.dismissResults()
            followUp?.end()
            followUp = nil
            overlay.clearCanvas()
        }
        if isFrameCurrent, let latest { present(latest) }
        scheduleInference()
    }

    private func updateModelHold() {
        guard isActive else { return }
        if model.engine == .local {
            if llmHold == nil { llmHold = LocalLLMService.shared.helper.acquireIdleHold() }
        } else if let token = llmHold {
            LocalLLMService.shared.helper.releaseIdleHold(token)
            llmHold = nil
        }
    }

    func stop() {
        guard isActive || isSelecting else { return }
        let hadSession = isActive
        let stoppedTrace = trace
        let cached = cache.count
        sessionID = UUID()
        if isSelecting {
            isSelecting = false
            SelectionOverlayController.shared.cancel()
        }
        isActive = false
        isPaused = false
        captureTask?.cancel()
        captureTask = nil
        inferenceTask?.cancel()
        inferenceTask = nil
        removeObservers()
        followUp?.end()
        followUp = nil
        overlay.close()
        if let ocrHold { OCRService.shared.helper.releaseIdleHold(ocrHold) }
        if let llmHold { LocalLLMService.shared.helper.releaseIdleHold(llmHold) }
        ocrHold = nil
        llmHold = nil
        selection = nil
        sourcePID = 0
        latest = nil
        recentScroll = nil
        departedContext = []
        isFrameCurrent = false
        resolvedTarget = nil
        context = nil
        cache = [:]
        cacheOrder = []
        primaryIDs = [:]
        nextBlockID = 0
        retryAfter = nil
        status = ""
        if hadSession { AppPaths.log("[实时 \(stoppedTrace)] 停止 monitorReleased=true runtimeHoldsReleased=true cacheEntries=\(cached)") }
    }

    private func resolveContext(selection: SelectionResult, source: AppContextDetector.Snapshot) -> AppContext? {
        let detector = AppContextDetector.shared
        guard detector.detectApp else { return nil }
        let override = ToolbarPreferences.shared.resolvedOverride()
        switch override.mode {
        case .generic, .manual: return detector.manualContext(profileID: override.profileID)
        case .auto: return detector.resolveContext(selection: selection.rect, frontmost: source)
        }
    }

    private func installObservers() {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                             object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated { if let pid { self?.appActivated(pid) } }
        })
        observers.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                             object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        })
        displayObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel, .leftMouseDragged, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.isActive, self.sourceIsFrontmost else { return }
                if event.type == .keyDown, event.keyCode == 53 { self.stop(); return }
                if event.type == .keyDown || self.overlay.containsMouseLocation {
                    if event.type == .scrollWheel, event.scrollingDeltaY != 0 {
                        self.recentScroll = (.now, event.scrollingDeltaY)
                    }
                    self.captureChange += 1
                    self.isFrameCurrent = false
                    self.overlay.clearCanvas()
                }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consume = MainActor.assumeIsolated {
                guard event.keyCode == 53, self?.overlay.isControlWindow(event.window) == true else { return false }
                self?.stop()
                return true
            }
            return consume ? nil : event
        }
    }

    private func removeObservers() {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        displayObserver = nil
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        localKeyMonitor = nil
    }

    private func appActivated(_ pid: pid_t) {
        guard pid != ProcessInfo.processInfo.processIdentifier, sourcePID != 0 else { return }
        let isSource = pid == sourcePID
        guard isSource != sourceIsFrontmost else { return }
        sourceIsFrontmost = isSource
        captureChange += 1
        isFrameCurrent = false
        recentScroll = nil
        departedContext = []
        overlay.clearCanvas()
        if !isPaused { status = isSource ? "正在采集…" : "返回原应用后继续" }
    }
}
