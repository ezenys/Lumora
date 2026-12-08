import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class LiveTelemetryModel {
    var inputFPS = 0.0
    var contentFPS = 0.0
    var presentedFPS = 0.0
    var generatedFPS = 0.0
    var pressure = PipelinePressure.warmingUp
    var recentReplacements = 0
    var presentationLatencyP50: Double?
    var presentationLatencyP95: Double?
    var audioSyncErrorMilliseconds: Double?
    var activeEffectiveMultiplier = 1
    var fgHeld = false
    var passthroughFrames = 0
    var contentInterval = 0.0

    var overloaded: Bool { pressure.isWarning }

    func performanceMessage(active: Bool) -> AppText {
        guard active else { return PipelinePressure.normal.message }
        if pressure == .normal, recentReplacements > 0 {
            return AppText(
                "采集有过短暂波动，现已恢复稳定。",
                "Capture briefly skipped frames and has stabilized.")
        }
        return pressure.message
    }

    func reset() {
        inputFPS = 0
        contentFPS = 0
        presentedFPS = 0
        generatedFPS = 0
        pressure = .warmingUp
        recentReplacements = 0
        presentationLatencyP50 = nil
        presentationLatencyP95 = nil
        audioSyncErrorMilliseconds = nil
        activeEffectiveMultiplier = 1
        fgHeld = false
        passthroughFrames = 0
        contentInterval = 0
    }
}

@MainActor
@Observable
final class WorkspaceModel {
    var draft = SessionDraft() {
        didSet {
            savePreferences()
            scheduleHotApplyIfPossible()
        }
    }
    private static let inspectorVisibleKey = "com.eliosxie.PlayGlide.inspectorVisible"
    private static let fullscreenHUDVisibleKey = "com.eliosxie.PlayGlide.fullscreenHUDVisible"

    /// Lumora: settings panel floating over the picture in fullscreen / expanded preview (⌘,).
    var fullscreenInspectorVisible = false

    var inspectorVisible = true {
        didSet {
            guard !loadingPreferences, let defaults else { return }
            defaults.set(inspectorVisible, forKey: Self.inspectorVisibleKey)
        }
    }
    var audioControls = AudioPlaybackControls() {
        didSet {
            mailbox.setAudioControls(audioControls)
            savePreferences()
        }
    }
    private(set) var devices: [CaptureDeviceDescriptor] = []
    private(set) var audioDevices: [CaptureAudioDeviceDescriptor] = []
    private(set) var audioOutputDevices: [AudioOutputDeviceDescriptor] = []
    private(set) var state: SessionState = .idle
    private(set) var statistics = PipelineStatistics()
    private(set) var hasOutput = false
    private(set) var inputSize: VideoSize?
    private(set) var outputSize: VideoSize?
    private(set) var outputFrameDuration: Double = 0
    private(set) var detectedHDR10 = false
    private var activeSignalWarning: AppText?
    private(set) var audioStatus = AppText("未启用", "Disabled")
    private(set) var activeModeFGHeld = false
    private(set) var activeModeEffectiveMultiplier = 1
    private(set) var activeModePassthrough = false
    private(set) var activeModeHighRefreshPassthrough = false
    let telemetry = LiveTelemetryModel()
    var inputFPS: Double { telemetry.inputFPS }
    var contentFPS: Double { telemetry.contentFPS }
    var presentedFPS: Double { telemetry.presentedFPS }
    var generatedFPS: Double { telemetry.generatedFPS }
    var pressure: PipelinePressure { telemetry.pressure }
    private(set) var applied: SessionDraft?
    var errorMessage: AppText?
    var originalComparison = false {
        didSet { mailbox.compareOriginal(originalComparison) }
    }
    var immersive = false {
        didSet {
            if immersive {
                if !oldValue {
                    fullscreenChromeHovering = false
                    if fullscreenControlsVisible { fullscreenControlsVisible = false }
                    scheduleFullscreenIdleHide()
                }
            } else {
                hideFullscreenControls()
                refreshStatistics()
            }
            syncSystemHDRMode()
        }
    }
    private(set) var fullscreenControlsVisible = false
    private(set) var fullscreenChromeHovering = false
    private(set) var waitingForInput = false
    private(set) var waitingForPresentation = false
    private(set) var displayEDRHeadroom: Double = 1.0
    private(set) var updateStatus: UpdateCheckStatus = .idle
    private(set) var dismissedUpdateTag: String?
    private var automaticUpdateCheckInFlight = false
    var fetchLatestReleaseForTesting: (@Sendable (AppVersionInfo) async -> UpdateCheckStatus)?
    let appVersion: AppVersionInfo
    var previewExpanded = false {
        didSet { if !previewExpanded { refreshStatistics() } }
    }
    private(set) var windowTitle = AppText("尚未选择窗口", "No window selected")
    private(set) var choosingWindow = false
    var diagnosticsPresented = false {
        didSet {
            if diagnosticsPresented {
                refreshStatistics()
                cancelFullscreenIdleHide(restoreCursor: true)
            } else if immersive {
                scheduleFullscreenIdleHide()
            }
        }
    }
    /// Opt-in minimal fullscreen performance badge (`⌥⌘S`), disabled by default to preserve
    /// zero-compositing 1-refresh Direct-to-Display scanout.
    var fullscreenHUDVisible = false {
        didSet {
            if !loadingPreferences, let defaults {
                defaults.set(fullscreenHUDVisible, forKey: Self.fullscreenHUDVisibleKey)
            }
            if fullscreenHUDVisible { refreshStatistics() }
        }
    }
    /// Auto-hide the macOS cursor after fullscreen inactivity (`PLAYGLIDE_AUTO_HIDE_CURSOR=0` disables).
    nonisolated static let autoHideCursorByEnvironment =
        ProcessInfo.processInfo.environment["PLAYGLIDE_AUTO_HIDE_CURSOR"] != "0"
    @ObservationIgnored private(set) var cursorHidden = false
    @ObservationIgnored private(set) var systemHDRSyncCount = 0
    let mailbox = FrameMailbox()
    private let catalog = CaptureCatalog()
    private let defaults: UserDefaults?
    private let autoHideCursor: Bool
    private let fullscreenControlIdleTimeout: Duration
    private let fullscreenChromeHoverIdleTimeout: Duration
    private let isApplicationActive: @MainActor () -> Bool
    private let applyCursorHidden: @MainActor (Bool) -> Void
    @ObservationIgnored private var loadingPreferences = false
    @ObservationIgnored private var applyingDiscoveredDevices = false
    @ObservationIgnored private var preferredCaptureDeviceID = ""
    @ObservationIgnored private var preferredFormatByDeviceID: [String: String] = [:]
    @ObservationIgnored private var sessionStartedAt: Double = 0
    @ObservationIgnored nonisolated(unsafe) private var audioOutputObserver: (any NSObjectProtocol)?
    @ObservationIgnored nonisolated(unsafe) private var idleAudioOutputObserver: CoreAudioOutputObserver?
    @ObservationIgnored private var session: PipelineSession?
    @ObservationIgnored nonisolated(unsafe) private var runTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var pollTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var hideControlsTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var hotApplyTask: Task<Void, Never>?
    @ObservationIgnored private var hudPollTick = 0
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var userStopGeneration: UInt64 = 0
    @ObservationIgnored private var applyRequestGeneration: UInt64 = 0
    @ObservationIgnored var reconfigureSessionForTesting: ((SessionDraft) async -> Bool)?
    @ObservationIgnored private var pressureMonitor = PipelinePressureMonitor()
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var rateWindow = FrameRateWindow()
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    private let windowPicker = WindowSharingPicker()
    @ObservationIgnored private var windowSource: WindowCaptureSource?
    @ObservationIgnored private var previewDisplayID: Int?

    init(
        defaults: UserDefaults? = nil,
        appVersion: AppVersionInfo = .current,
        autoHideCursor: Bool = WorkspaceModel.autoHideCursorByEnvironment,
        fullscreenControlIdleTimeout: Duration = .milliseconds(2500),
        fullscreenChromeHoverIdleTimeout: Duration? = nil,
        isApplicationActive: @escaping @MainActor () -> Bool = {
            let application: NSApplication? = NSApp
            return application?.isActive == true
        },
        applyCursorHidden: @escaping @MainActor (Bool) -> Void = {
            NSCursor.setHiddenUntilMouseMoves($0)
        }
    ) {
        self.defaults = defaults
        self.appVersion = appVersion
        self.autoHideCursor = autoHideCursor
        self.fullscreenControlIdleTimeout = fullscreenControlIdleTimeout
        self.fullscreenChromeHoverIdleTimeout =
            fullscreenChromeHoverIdleTimeout
            ?? (fullscreenControlIdleTimeout == .milliseconds(2500)
                ? .milliseconds(5000) : fullscreenControlIdleTimeout * 5)
        self.isApplicationActive = isApplicationActive
        self.applyCursorHidden = applyCursorHidden
        if let defaults {
            loadingPreferences = true
            if let saved = SessionPreferences.load(from: defaults) {
                saved.apply(to: &draft)
                // Lumora is capture-card only.
                if draft.source == .window { draft.source = .captureCard }
                audioControls = saved.audioControls
                preferredCaptureDeviceID = saved.deviceID
                preferredFormatByDeviceID = saved.preferredFormatByDeviceID
                if !saved.deviceID.isEmpty, !saved.formatID.isEmpty {
                    preferredFormatByDeviceID[saved.deviceID] = saved.formatID
                }
            }
            if defaults.object(forKey: Self.inspectorVisibleKey) != nil {
                inspectorVisible = defaults.bool(forKey: Self.inspectorVisibleKey)
            }
            if defaults.object(forKey: Self.fullscreenHUDVisibleKey) != nil {
                fullscreenHUDVisible = defaults.bool(forKey: Self.fullscreenHUDVisibleKey)
            }
            dismissedUpdateTag = defaults.string(forKey: ReleaseUpdateChecker.dismissedTagKey)
            loadingPreferences = false
        }
        mailbox.setAudioControls(audioControls)
        audioOutputObserver = NotificationCenter.default.addObserver(
            forName: .playGlideAudioOutputDevicesDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshAudioOutputDevices()
            }
        }
        if defaults === UserDefaults.standard {
            let observer = CoreAudioOutputObserver { _ in }
            observer.start(observingDeviceID: nil)
            idleAudioOutputObserver = observer
        }
    }

    deinit {
        pollTask?.cancel()
        hideControlsTask?.cancel()
        hotApplyTask?.cancel()
        idleAudioOutputObserver?.stop()
        if let audioOutputObserver {
            NotificationCenter.default.removeObserver(audioOutputObserver)
        }
    }

    private func savePreferences() {
        guard !loadingPreferences else { return }
        if !applyingDiscoveredDevices, !draft.deviceID.isEmpty {
            preferredCaptureDeviceID = draft.deviceID
            if !draft.formatID.isEmpty {
                preferredFormatByDeviceID[draft.deviceID] = draft.formatID
            }
        }
        guard let defaults else { return }
        SessionPreferences.save(
            draft: draft, audioControls: audioControls,
            preferredDeviceID: preferredCaptureDeviceID,
            preferredFormatByDeviceID: preferredFormatByDeviceID,
            to: defaults)
    }

    private func scheduleHotApplyIfPossible() {
        guard !loadingPreferences, active, !stopRequested, canHotApplyConfiguration else { return }
        hotApplyTask?.cancel()
        hotApplyTask = Task { [weak self] in
            await self?.applyConfiguration()
        }
    }

    private var selectedDevice: CaptureDeviceDescriptor? { devices.first { $0.id == draft.deviceID } }
    var formats: [CaptureFormatDescriptor] { selectedDevice?.formats ?? [] }
    var active: Bool { state != .idle }
    var previewOnly: Bool { immersive || previewExpanded }
    var selectedFormat: CaptureFormatDescriptor? { formats.first(where: { $0.id == draft.formatID }) }
    var availableUpscalingTargets: [OutputPreset] {
        guard draft.source == .captureCard else { return OutputPreset.allCases }
        guard let size = selectedFormat?.size else { return [] }
        return OutputPreset.allCases.filter { $0.canUpscale(from: size) }
    }
    var signalWarning: AppText? { active ? activeSignalWarning : nil }
    var hasBlockingSignalWarning: Bool {
        guard let warning = signalWarning else { return false }
        return warning != CaptureSampleGate.sdrInHDRWarning
    }
    var matchedAudioDeviceName: String? {
        guard !draft.audioDeviceID.isEmpty else { return nil }
        return audioDevices.first(where: { $0.id == draft.audioDeviceID })?.name
    }
    var selectedAudioOutputName: AppText {
        let requested = audioControls.normalizedOutputDeviceID
        guard !requested.isEmpty else { return AppText("跟随系统输出", "System Output") }
        if let device = audioOutputDevices.first(where: { $0.id == requested }) {
            return AppText(verbatim: device.name)
        }
        return AppText("已断开（自动回退系统默认）", "Disconnected (uses system output)")
    }
    var canStart: Bool {
        guard !active, !choosingWindow, draft.isAvailableInBuild else { return false }
        switch draft.source {
        case .testPattern: return true
        case .captureCard: return selectedFormat != nil
        case .window: return windowSource != nil && draft.windowSelectionID == windowSource?.id
        }
    }

    func chooseWindow() {
        guard !choosingWindow else { return }
        if active, draft.source != .window { return }
        errorMessage = nil
        choosingWindow = true
        windowPicker.onSelection = { [weak self] source in
            guard let self else { return }
            let wasActive = self.active
            self.windowSource = source
            self.draft.windowSelectionID = source.id
            self.windowTitle =
                source.title.isEmpty ? AppText("已选择窗口", "Window selected") : AppText(verbatim: source.title)
            self.choosingWindow = false
            if self.draft.source == .window {
                if wasActive {
                    Task { await self.restart() }
                } else {
                    self.start()
                }
            }
        }
        windowPicker.onDismiss = { [weak self] message in
            self?.choosingWindow = false
            if let message { self?.errorMessage = message }
        }
        windowPicker.present()
    }

    func invalidateWindowSelection() {
        windowSource = nil
        draft.windowSelectionID = nil
        windowTitle = AppText("尚未选择窗口", "No window selected")
    }

    var isColorModeMismatchWarning: Bool {
        signalWarning == CaptureSampleGate.hdrWarning || signalWarning == CaptureSampleGate.sdrInHDRWarning
    }

    var permissionErrorPane: PrivacySettingsPane? {
        guard let message = errorMessage else { return nil }
        return PrivacySettingsPane.match(errorMessage: message)
    }

    func openPrivacySettings(for pane: PrivacySettingsPane) {
        NSWorkspace.shared.open(pane.settingsURL)
    }

    func switchColorModeToAutomatic() {
        guard draft.colorMode != .automatic else { return }
        draft.colorMode = .automatic
        if active {
            Task { await applyConfiguration() }
        }
    }

    var visibleAvailableUpdate: AvailableReleaseUpdate? {
        guard let update = updateStatus.availableUpdate else { return nil }
        return dismissedUpdateTag == update.tagName ? nil : update
    }

    func checkForUpdatesIfDue(now: Date = Date()) async {
        guard !automaticUpdateCheckInFlight, updateStatus != .checking, updateStatus.availableUpdate == nil else {
            return
        }
        guard fetchLatestReleaseForTesting != nil || defaults === UserDefaults.standard else { return }
        let lastChecked = defaults?.object(forKey: ReleaseUpdateChecker.lastCheckKey) as? Date
        guard ReleaseUpdateChecker.shouldRunAutomaticCheck(lastCheckedAt: lastChecked, now: now) else { return }
        automaticUpdateCheckInFlight = true
        defer { automaticUpdateCheckInFlight = false }
        let fetcher = fetchLatestReleaseForTesting ?? { await ReleaseUpdateChecker.fetchLatestRelease(current: $0) }
        let result = await fetcher(appVersion)
        switch result {
        case .available:
            defaults?.set(now, forKey: ReleaseUpdateChecker.lastCheckKey)
            updateStatus = result
        case .upToDate:
            defaults?.set(now, forKey: ReleaseUpdateChecker.lastCheckKey)
        case .failed, .idle, .checking:
            // Do not stamp lastCheckKey on transient network failure so the next activation/launch retries.
            break
        }
    }

    func checkForUpdatesManually(now: Date = Date()) async {
        guard updateStatus != .checking else { return }
        updateStatus = .checking
        dismissedUpdateTag = nil
        defaults?.removeObject(forKey: ReleaseUpdateChecker.dismissedTagKey)
        let fetcher = fetchLatestReleaseForTesting ?? { await ReleaseUpdateChecker.fetchLatestRelease(current: $0) }
        let result = await fetcher(appVersion)
        if case .available = result {
            defaults?.set(now, forKey: ReleaseUpdateChecker.lastCheckKey)
        } else if case .upToDate = result {
            defaults?.set(now, forKey: ReleaseUpdateChecker.lastCheckKey)
        }
        updateStatus = result
    }

    func dismissAvailableUpdate() {
        guard let tag = updateStatus.availableUpdate?.tagName else { return }
        dismissedUpdateTag = tag
        defaults?.set(tag, forKey: ReleaseUpdateChecker.dismissedTagKey)
    }

    func openUpdateDownloadPage() {
        let pageURL = updateStatus.availableUpdate?.releaseURL ?? ReleaseUpdateChecker.releasesPageURL
        guard let downloadURL = updateStatus.availableUpdate?.downloadURL else {
            NSWorkspace.shared.open(pageURL)
            return
        }
        updateStatus = .checking
        Task { @MainActor [self] in
            do {
                try await LumoraUpdateInstaller.install(from: downloadURL)
            } catch {
                print("Lumora: update install failed: \(error)")
                self.updateStatus = .failed(
                    AppText("更新安装失败", "Update failed: \(error.localizedDescription)"))
                NSWorkspace.shared.open(pageURL)
            }
        }
    }
    var overloaded: Bool { telemetry.overloaded }
    var performanceMessage: AppText { telemetry.performanceMessage(active: active) }
    var configurationChanged: Bool { applied.map { $0.hasRelevantChanges(comparedTo: draft) } == true }
    var canHotApplyConfiguration: Bool {
        active && !stopRequested && draft.isAvailableInBuild && applied.map { $0.canHotReconfigure(to: draft) } == true
    }
    func activeModeTag(in language: AppLanguage) -> String {
        Self.formatActiveModeTag(
            settings: applied ?? draft, fgHeld: activeModeFGHeld,
            activeEffectiveMultiplier: activeModeEffectiveMultiplier,
            hasPassthroughFrames: activeModePassthrough,
            isHighRefreshPassthrough: activeModeHighRefreshPassthrough,
            language: language)
    }

    static func formatActiveModeTag(
        settings: SessionDraft, statistics: PipelineStatistics, language: AppLanguage
    ) -> String {
        formatActiveModeTag(
            settings: settings, fgHeld: statistics.fgHeld,
            activeEffectiveMultiplier: statistics.activeEffectiveMultiplier,
            hasPassthroughFrames: statistics.passthroughFrames > 0,
            isHighRefreshPassthrough: statistics.contentInterval > 0 && statistics.contentInterval < 1.0 / 90.0,
            language: language)
    }

    static func formatActiveModeTag(
        settings: SessionDraft, fgHeld: Bool, activeEffectiveMultiplier: Int,
        hasPassthroughFrames: Bool, isHighRefreshPassthrough: Bool, language: AppLanguage
    ) -> String {
        if settings.interpolation == .off {
            return language.text("原画直通", "Passthrough")
        }
        if fgHeld {
            return language.text("负载直通", "Auto Passthrough")
        }
        if activeEffectiveMultiplier == 1, hasPassthroughFrames {
            if isHighRefreshPassthrough {
                return language.text("原生 120 fps", "Native 120 fps")
            }
            return language.text("原生 60 fps", "Native 60 fps")
        }
        switch settings.interpolation {
        case .off:
            return language.text("原画直通", "Passthrough")
        case .double:
            return "2× \(settings.hybridQuality.maxLowHeight.map { "\($0)p" } ?? "1080p")"
        case .triple:
            return language.text("3× 高刷", "3× 120 Hz")
        case .quadruple:
            return "4×"
        }
    }

    func fullscreenHUDSummary(in language: AppLanguage) -> String {
        Self.formatFullscreenHUDSummary(
            presentedFPS: telemetry.presentedFPS, settings: applied ?? draft,
            fgHeld: telemetry.fgHeld, activeEffectiveMultiplier: telemetry.activeEffectiveMultiplier,
            passthroughFrames: telemetry.passthroughFrames, contentInterval: telemetry.contentInterval,
            latencyP50: telemetry.presentationLatencyP50,
            audioSyncErrorMilliseconds: telemetry.audioSyncErrorMilliseconds, language: language)
    }

    static func formatFullscreenHUDSummary(
        presentedFPS: Double, settings: SessionDraft, statistics: PipelineStatistics, language: AppLanguage
    ) -> String {
        formatFullscreenHUDSummary(
            presentedFPS: presentedFPS, settings: settings, fgHeld: statistics.fgHeld,
            activeEffectiveMultiplier: statistics.activeEffectiveMultiplier,
            passthroughFrames: statistics.passthroughFrames, contentInterval: statistics.contentInterval,
            latencyP50: statistics.presentationLatency.p50,
            audioSyncErrorMilliseconds: statistics.audioSyncErrorMilliseconds, language: language)
    }

    static func formatFullscreenHUDSummary(
        presentedFPS: Double, settings: SessionDraft, fgHeld: Bool, activeEffectiveMultiplier: Int,
        passthroughFrames: Int, contentInterval: Double, latencyP50: Double?,
        audioSyncErrorMilliseconds: Double?, language: AppLanguage
    ) -> String {
        let mode: String
        if settings.interpolation == .off {
            mode = language.text("直通", "Passthrough")
        } else if fgHeld {
            mode = language.text("过载直出", "Passthrough Under Load")
        } else if activeEffectiveMultiplier == 1, passthroughFrames > 0 {
            if contentInterval > 0, contentInterval < 1.0 / 90.0 {
                mode = language.text("1× 原生 120fps", "1× Native 120 fps")
            } else {
                mode = language.text("1× 原生直通", "1× Native Passthrough")
            }
        } else if settings.interpolation == .double {
            if settings.backend == .automatic && settings.source != .window {
                mode = "2× \(settings.hybridQuality.maxLowHeight.map { "\($0)p" } ?? "1080p")"
            } else {
                mode = "2×"
            }
        } else {
            mode = "\(settings.interpolation.rawValue)×"
        }
        var parts = [
            String(format: "%.1f fps", presentedFPS),
            mode,
            latencyP50.map { String(format: "p50 %.1f ms", $0) } ?? "p50 —",
        ]
        if settings.source == .captureCard, settings.audioEnabled,
            let sync = audioSyncErrorMilliseconds
        {
            parts.append(String(format: language.text("音频 %+.1f ms", "Audio %+.1f ms"), sync))
        }
        return parts.joined(separator: " · ")
    }

    func diagnosticSummary(in language: AppLanguage) -> String {
        func values(_ latency: PresentationLatency) -> String {
            guard let percentiles = latency.percentiles() else { return "—" }
            return String(format: "%.1f / %.1f ms", percentiles.p50, percentiles.p95)
        }
        func discardP95(_ key: KeyPath<GeneratedDiscardTiming, Double>) -> String {
            let samples = statistics.generatedDiscardTimings.map { $0[keyPath: key] }.sorted()
            guard !samples.isEmpty else { return "—" }
            return String(format: "%.2f ms", samples[Int(Double(samples.count - 1) * 0.95)])
        }
        let presentedPercentiles = statistics.presentedIntervals.percentiles()
        let intervalSummary =
            statistics.longestPresentedInterval > 0
            ? String(
                format: "%.2f / %.2f / %.2f ms", presentedPercentiles?.p95 ?? 0, presentedPercentiles?.p99 ?? 0,
                statistics.longestPresentedInterval * 1000)
            : "—"
        let flow = statistics.opticalFlowLatencies
        let flowSummary: String
        if !flow.hybridVTReady.isEmpty {
            let lowCacheSummary =
                "\(flow.hybridLowCacheHits) / \(flow.hybridLowCacheMisses)"
            flowSummary = """
                \(language.text("混合插帧阶段耗时 p50 / p95", "Hybrid Interpolation Timing p50 / p95"))
                \(language.text("缩小参考图：", "Reference downscaling: "))\(values(flow.downscale))
                \(language.text("缩小细分（GPU等待 / GPU执行 / CPU）：", "Downscale detail (GPU wait / GPU exec / CPU): "))\(values(flow.hybridLowGPUShrinkWait)) · \(values(flow.hybridLowGPUShrinkExecution)) · \(values(flow.hybridLowCPUShrink))
                \(language.text("缩小缓存命中 / 重建：", "Downscale cache hits / misses: "))\(lowCacheSummary)
                \(language.text("VT 中点就绪：", "VT midpoint ready: "))\(values(flow.hybridVTReady))
                \(language.text("后向运动估计（并发）：", "Backward ME (concurrent): "))\(values(flow.hybridMotionBackward))
                \(language.text("前向运动估计（并发）：", "Forward ME (concurrent): "))\(values(flow.hybridMotionForward))
                \(language.text("等待运动场增量：", "Additional wait for ME: "))\(values(flow.hybridMotionWait))
                \(language.text("合成 / 配方准备：", "Composition / recipe setup: "))\(values(flow.reconstruction))

                """
        } else if !flow.downscale.isEmpty {
            flowSummary = """
                \(language.text("光流阶段耗时 p50 / p95", "Optical Flow Timing p50 / p95"))
                \(language.text("输入格式转换（执行时）：", "Input conversion (when used): "))\(values(flow.conversion))
                \(language.text("缩小参考图：", "Reference downscaling: "))\(values(flow.downscale))
                \(language.text("前向光流：", "Forward optical flow: "))\(values(flow.forward))
                \(language.text("后向光流：", "Backward optical flow: "))\(values(flow.backward))
                \(language.text("原尺寸重建：", "Native-resolution reconstruction: "))\(values(flow.reconstruction))

                """
        } else {
            flowSummary = ""
        }
        return """
            \(language.text("原始帧延迟 p50 / p95", "Original Frame Latency p50 / p95"))
            \(language.text("采集回调 → 实际呈现：", "Capture callback → presentation: "))\(values(statistics.presentationLatency))
            \(language.text("采集回调 → 图像就绪：", "Capture callback → image ready: "))\(values(statistics.inputReadyLatency))
            \(language.text("图像就绪 → 渲染提交：", "Image ready → render submission: "))\(values(statistics.queueSubmitLatency))
            \(language.text("渲染提交 → 实际呈现：", "Render submission → presentation: "))\(values(statistics.submittedPresentationLatency))
            \(language.text("CPU渲染编码：", "CPU render encoding: "))\(values(statistics.renderEncodingLatency))
            \(language.text("预览完整重建 / 缓存刷新：", "Full preview renders / cache hits: "))\(statistics.previewFullRenders) / \(statistics.previewCacheHits)
            \(language.text("提交 → GPU完成回调：", "Submission → GPU completion callback: "))\(values(statistics.commandCompletionLatency))

            \(flowSummary)\(language.text("自适应补帧调度", "Adaptive Interpolation Scheduling"))
            \(language.text("当前目标 / 所需相位：", "Current target / required phase: "))\(String(format: "%.2f / %.2f ms", statistics.targetPairDelayMilliseconds, statistics.requiredPairDelayMilliseconds))
            \(language.text("就绪学习样本 / 回调时钟抖动：", "Readiness samples / capture clock jitter: "))\(statistics.phaseSamples) / \(String(format: "%.2f ms", statistics.captureJitterMilliseconds))
            \(language.text("生成 / 原始帧就绪超期次数：", "Missed readiness deadlines (generated / original): "))\(statistics.generatedDeadlineMisses) / \(statistics.realDeadlineMisses)
            \(language.text("生成帧就绪迟到 p50 / p95：", "Generated-frame readiness lateness p50 / p95: "))\(values(statistics.generatedReadyLateness))
            \(language.text("原始帧就绪迟到 p50 / p95：", "Original-frame readiness lateness p50 / p95: "))\(values(statistics.realReadyLateness))
            \(language.text("超过期限 → 提交 p50 / p95：", "Deadline → late submission p50 / p95: "))\(values(statistics.deadlineSubmitLateness))
            \(language.text("丢弃生成 / 被更新原帧替代 / 容量丢弃：", "Expired generated / superseded originals / capacity drops: "))\(statistics.generatedExpired) / \(statistics.realSuperseded) / \(statistics.capacityDropped)
            \(language.text("生成丢弃细分（超时 / 原帧抢占 / 直出清理）：", "Generated drops (timeout / preemption / passthrough flush): "))\(statistics.generatedTimedOut) / \(statistics.generatedPreempted) / \(statistics.generatedFlushed)
            \(language.text("输入替换伴随内容节奏变化次数：", "Input replacements with cadence disruption: "))\(statistics.ingressCadenceDisruptions)
            \(language.text("游戏单帧卡顿（保留计时）：", "Source hitches (timing preserved): "))\(statistics.contentHitches)
            \(language.text("丢弃生成时序（最近\(statistics.generatedDiscardTimings.count)条）p95", "Generated-frame discard timing (last \(statistics.generatedDiscardTimings.count)) p95"))
            \(language.text("就绪迟到 / 排队等待 / 丢弃时迟到：", "Readiness lateness / queue wait / discard lateness: "))\(discardP95(\.readyLateMilliseconds)) / \(discardP95(\.queuedMilliseconds)) / \(discardP95(\.discardLateMilliseconds))
            \(language.text("过载直出：", "Passthrough under load: "))\(statistics.fgHeld ? language.text("是", "Yes") : language.text("否", "No")) · \(language.text("跳过对 / 探测对 / 状态切换：", "Skipped pairs / probe pairs / transitions: "))\(statistics.fgBypassedPairs) / \(statistics.fgProbePairs) / \(statistics.fgHoldTransitions)
            \(language.text("动态 60fps 原生直通帧数：", "Native 60 fps passthrough frames: "))\(statistics.passthroughFrames)

            \(language.text("后端：", "Engine: "))\(statistics.backend.localized(in: language))
            \(language.text("呈现策略：", "Presentation mode: "))\((applied ?? draft).presentationMode.title.localized(in: language))
            \(language.text("能耗偏好：", "Power preference: "))\((applied ?? draft).powerPreference.title.localized(in: language))
            \(language.text("快速转镜防撕裂：", "Fast-pan guard: "))\(FastPanGuardPolicy.isEnabled(for: applied ?? draft) ? language.text("开启", "On") : language.text("关闭", "Off")) · \(language.text("护航暂留帧：", "Protected frames: "))\(statistics.fastPanGuardFrames) · \(language.text("自适应 720p 帧：", "Adaptive 720p frames: "))\(statistics.adaptiveFlowScaleFrames)
            \(language.text("输出尺寸：", "Output size: "))\(statistics.outputSize?.description ?? "—")
            \(language.text("采集 / 内容 / 生成 / 呈现：", "Capture / content / generated / presented: "))\(String(format: "%.1f / %.1f / %.1f / %.1f fps", inputFPS, contentFPS, generatedFPS, presentedFPS))
            \(language.text("处理 p50 / p95：", "Processing p50 / p95: "))\(String(format: "%.1f / %.1f ms", statistics.p50, statistics.p95))
            \(language.text("采集入口直拷 / 转换：", "Capture ingest copies / conversions: "))\(statistics.captureIngestCopies) / \(statistics.captureIngestConversions) · \(language.text("耗时 p50 / p95：", "Time p50 / p95: "))\(values(statistics.captureIngestLatency))
            \(language.text("采集表面：", "Capture surface: "))\(statistics.captureSurface.localized(in: language))
            \(language.text("启动阶段（授权 / 会话启动 / 启动超时）：", "Startup (auth / session start / stalled): "))\(statistics.videoAuthSeconds.map { String(format: "%.1f ms", $0 * 1000) } ?? "—") / \(statistics.captureSessionStartSeconds.map { String(format: "%.1f ms", $0 * 1000) } ?? "—") / \(statistics.startupSessionStalled ? language.text("是", "Yes") : language.text("否", "No"))
            \(language.text("原始视频回调 / 缓冲覆盖：", "Raw video callbacks / stream overwrites: "))\(statistics.rawVideoCallbacks) / \(statistics.inputOverwrites)
            \(language.text("采集丢弃分类（didDrop / 入口过滤）：", "Capture drop breakdown (didDrop / gate): "))\(Self.formatReasonCounts(statistics.ingressDropReasons)) · \(Self.formatReasonCounts(statistics.gateDropReasons))
            \(language.text("HDMI 重握手 / HDR 跳过 / 会话恢复（含冷启黑屏恢复）：", "HDMI renegotiations / HDR skips / session recoveries (cold-black): "))\(statistics.formatRehandshakes) / \(statistics.hdrFramesSkipped) / \(statistics.captureRecoveries) (\(statistics.coldBlackRecoveries))
            \(language.text("信号提醒：", "Signal warning: "))\(statistics.signalWarning?.localized(in: language) ?? language.text("无", "None"))
            \(language.text("去重检测 p50 / p95：", "Duplicate detection p50 / p95: "))\(values(statistics.detectionLatency))
            \(language.text("像素确认 p50 / p95：", "Pixel confirmation p50 / p95: "))\(values(statistics.confirmationLatency))
            \(language.text("队列 / 输入丢弃 / 显示跳过 / 历史重置：", "Queue depth / input drops / skipped presentations / history resets: "))\(statistics.queueDepth) / \(statistics.ingressDropped) / \(statistics.presentationDropped) / \(statistics.historyResets)
            \(language.text("已测延迟样本：", "Latency samples: "))\(statistics.presentationLatency.count)
            \(language.text("显示回调 / GPU忙 / 无到期帧：", "Display callbacks / GPU busy / no frame due: "))\(statistics.displayUpdates) / \(statistics.gpuBusyUpdates) / \(statistics.noDueUpdates)
            \(language.text("提交 / 实际呈现 / 未确认呈现：", "Submitted / presented / unconfirmed: "))\(statistics.submitted) / \(statistics.presented) / \(max(0, statistics.submitted - statistics.presented))
            \(language.text("首次呈现无效 / 重绘补记：", "Unconfirmed first presentations / recovered redraws: "))\(statistics.unpresented) / \(statistics.redrawRecovered)
            \(language.text("实际呈现中点：", "Presented interpolated frames: "))\(statistics.presentedGenerated)
            \(language.text("新画面间隔 p95 / p99 / 最长：", "New-frame interval p95 / p99 / max: "))\(intervalSummary)
            \(language.text("窗口区域：", "Window geometry: "))\(statistics.windowGeometry.localized(in: language))
            \(language.text("窗口原生 / 请求尺寸：", "Native / requested window size: "))\(statistics.nativeWindowSize?.description ?? "—") / \(statistics.requestedWindowSize?.description ?? "—")
            \(language.text("预览实际像素 / 动态更新次数：", "Preview pixels / resolution updates: "))\(mailbox.previewPixelSize?.description ?? "—") / \(statistics.windowResolutionUpdates)
            \(language.text("尺寸更新错误：", "Resolution update error: "))\(statistics.windowResolutionError?.localized(in: language) ?? language.text("无", "None"))
            \(language.text("窗口回调 → 自有图像就绪：", "Window callback → owned image ready: "))\(values(statistics.windowPreparationLatency))
            \(language.text("窗口回调 → 首次定时采样：", "Window callback → first scheduled sample: "))\(values(statistics.windowSampleLatency))
            \(language.text("定时采样选中的窗口表面：", "Window surfaces selected by scheduled sampling: "))\(statistics.windowSampledSurfaces)

            \(language.text("采集卡音频：", "Capture-card audio: "))\(statistics.audioStatus.localized(in: language))
            \(language.text("音频格式：", "Audio format: "))\(statistics.audioFormat.localized(in: language))
            \(language.text("音频接收 / 入播放队列 / 缓冲淘汰 / 对齐成功：", "Audio received / enqueued / evicted / resynced: "))\(statistics.audioReceived) / \(statistics.audioEnqueued) / \(statistics.audioDropped) / \(statistics.audioResyncs)
            \(language.text("最近对齐等待 / 对齐失败：", "Last sync wait / sync failures: "))\(statistics.audioAlignmentWaitMilliseconds.map { String(format: "%.2f ms", $0) } ?? "—") / \(statistics.audioAlignmentFailures)
            \(language.text("音频时钟相对视频偏差：", "Audio clock offset relative to video: "))\(statistics.audioSyncErrorMilliseconds.map { String(format: "%+.2f ms", $0) } ?? "—")
            \(language.text("音频播放速率：", "Audio playback rate: "))\(String(format: "%.5f", statistics.audioRate))
            \(language.text("音频输出设备：", "Audio output device: "))\(selectedAudioOutputName.localized(in: language))
            \(language.text("音频输出：", "Audio output: "))\(audioControls.muted ? language.text("已静音", "Muted") : "\(Int((audioControls.clampedVolume * 100).rounded()))%") · \(language.text("手动偏移", "Manual offset")) \(String(format: "%+.0f ms", audioControls.clampedOffsetMilliseconds))

            \(language.text("生成中点不混入原始帧延迟。各段分位数不必相加等于总分位数。", "Original-frame latency covers source frames only. Percentiles for individual stages may sum to a different total."))
            \(language.text("目标相位是B到达后的调度预算；迟到统计包含零值，不是端到端延迟。", "The target phase is the scheduling budget after frame B arrives. Lateness statistics include frames that were on time."))
            \(language.text("不含交给App前的采集卡/浏览器缓冲和显示面板响应。", "The latency clock starts when the app receives the frame and ends at presentation."))
            \(language.text("音频偏差来自系统播放时钟，不是扬声器出声与屏幕出光的实测误差。", "Audio offset is measured using the system playback clock."))
            """
    }

    func refreshDevices() async {
        let result = await catalog.devices()
        let discoveredAudio = await catalog.audioDevices()
        let discoveredOutputs = await catalog.audioOutputDevices()
        applyDiscoveredDevices(video: result, audio: discoveredAudio, audioOutputs: discoveredOutputs)
    }

    func refreshAudioOutputDevices() async {
        audioOutputDevices = await catalog.audioOutputDevices()
    }

    func applyDiscoveredDevices(
        video result: [CaptureDeviceDescriptor], audio discoveredAudio: [CaptureAudioDeviceDescriptor],
        audioOutputs discoveredOutputs: [AudioOutputDeviceDescriptor] = []
    ) {
        applyingDiscoveredDevices = true
        defer { applyingDiscoveredDevices = false }
        audioDevices = discoveredAudio
        audioOutputDevices = discoveredOutputs
        devices = result
        if !preferredCaptureDeviceID.isEmpty,
            let preferredDevice = result.first(where: { $0.id == preferredCaptureDeviceID })
        {
            if draft.deviceID != preferredDevice.id {
                draft.deviceID = preferredDevice.id
            }
            if let savedFormat = preferredFormatByDeviceID[preferredDevice.id],
                preferredDevice.formats.contains(where: { $0.id == savedFormat })
            {
                draft.formatID = savedFormat
            } else if selectedFormat == nil {
                draft.formatID = preferredDevice.preferredFormat?.id ?? ""
            }
        } else if !result.contains(where: { $0.id == draft.deviceID }) {
            draft.deviceID = result.first?.id ?? ""
            if let device = selectedDevice,
                let savedFormat = preferredFormatByDeviceID[device.id],
                device.formats.contains(where: { $0.id == savedFormat })
            {
                draft.formatID = savedFormat
            } else {
                draft.formatID = selectedDevice?.preferredFormat?.id ?? ""
            }
        } else if selectedFormat == nil {
            if let device = selectedDevice,
                let savedFormat = preferredFormatByDeviceID[device.id],
                device.formats.contains(where: { $0.id == savedFormat })
            {
                draft.formatID = savedFormat
            } else {
                draft.formatID = selectedDevice?.preferredFormat?.id ?? ""
            }
        }
        autoMatchCompanionAudioIfNeeded()
    }

    func deviceChanged() {
        if let device = selectedDevice,
            let savedFormat = preferredFormatByDeviceID[device.id],
            device.formats.contains(where: { $0.id == savedFormat })
        {
            draft.formatID = savedFormat
        } else if selectedFormat == nil {
            draft.formatID = selectedDevice?.preferredFormat?.id ?? ""
        }
        if let device = selectedDevice,
            let matched = CaptureAudioDeviceDescriptor.recommendedMatch(for: device, in: audioDevices)
        {
            draft.audioDeviceID = matched.id
        } else {
            draft.audioDeviceID = ""
        }
    }

    func audioEnabledChanged() {
        guard draft.audioEnabled else { return }
        autoMatchCompanionAudioIfNeeded()
    }

    func toggleAudioMute() {
        audioControls.muted.toggle()
    }

    func resetAudioOffset() {
        audioControls.offsetMilliseconds = 0
    }

    func updateUpscalingTarget() {
        let targets = availableUpscalingTargets
        guard !targets.contains(draft.outputPreset) else { return }
        if let target = targets.first {
            draft.outputPreset = target
        } else if selectedFormat != nil, draft.upscaling != .off {
            draft.upscaling = .off
        }
    }

    private func autoMatchCompanionAudioIfNeeded() {
        guard let device = selectedDevice else { return }
        let selectionConnected =
            !draft.audioDeviceID.isEmpty && audioDevices.contains(where: { $0.id == draft.audioDeviceID })
        guard !selectionConnected else { return }
        if let matched = CaptureAudioDeviceDescriptor.recommendedMatch(for: device, in: audioDevices) {
            draft.audioDeviceID = matched.id
        } else if !draft.audioDeviceID.isEmpty {
            // Keep disconnected ID visible only if user explicitly enabled audio and no companion replaced it.
            if !draft.audioEnabled { draft.audioDeviceID = "" }
        }
    }

    func start() {
        guard canStart else { return }
        updateUpscalingTarget()
        errorMessage = nil
        stopRequested = false
        originalComparison = false
        waitingForInput = false
        waitingForPresentation = false
        sessionStartedAt = mediaHostTime()
        state = .starting
        endActivity()
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical],
            reason: AppLanguage.selected.text("实时视频采集、补帧和显示", "Live video capture, interpolation, and display"))
        let token = UUID()
        generation = token
        mailbox.begin(token)
        statistics = PipelineStatistics()
        resetStructuralMetrics()
        telemetry.reset()
        pressureMonitor = PipelinePressureMonitor()
        rateWindow = FrameRateWindow()
        hudPollTick = 0
        _ = rateWindow.record(time: mediaHostTime(), input: 0, content: 0, generated: 0, presented: 0)
        applied = draft
        syncSystemHDRMode()
        do {
            let pipeline = try PipelineSession(
                settings: draft, format: selectedFormat, generation: token, mailbox: mailbox, windowSource: windowSource
            )
            session = pipeline
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled, let self else { break }
                    self.poll(token)
                }
            }
            runTask = Task { [weak self] in
                do {
                    try await pipeline.run()
                } catch is CancellationError {
                    // Stop is completed only after producers and processor resources are drained.
                } catch {
                    if let self, !self.stopRequested {
                        self.errorMessage = AppText(error: error)
                        if self.applied?.source == .window {
                            self.invalidateWindowSelection()
                        }
                    }
                }
                guard let self, self.generation == token else { return }
                self.mailbox.finish(token)
                let statistics = self.mailbox.snapshot()
                self.statistics = statistics
                self.applyStructuralMetrics(
                    hasOutput: statistics.lastOutputTime > 0, inputSize: statistics.inputSize,
                    outputSize: statistics.outputSize, outputFrameDuration: statistics.outputFrameDuration,
                    detectedHDR10: statistics.detectedHDR10, signalWarning: statistics.signalWarning,
                    audioStatus: statistics.audioStatus, fgHeld: statistics.fgHeld,
                    activeEffectiveMultiplier: statistics.activeEffectiveMultiplier,
                    hasPassthroughFrames: statistics.passthroughFrames > 0,
                    isHighRefreshPassthrough: statistics.contentInterval > 0
                        && statistics.contentInterval < 1.0 / 90.0)
                let trace = self.mailbox.frameTrace(token)
                let snapshots = self.mailbox.frameTraceSnapshots(token)
                let firstMissedSnapshot = self.mailbox.firstMissedSlotTraceSnapshot(token)
                let normalWindowSnapshot = self.mailbox.normalWindowTraceSnapshot(token)
                let startedAt = self.sessionStartedAt
                if let run = self.mailbox.takeFinishedPresentationRun(token) {
                    let settings = self.applied
                    Task.detached(priority: .utility) {
                        if let log = run.log(generation: token, settings: settings, statistics: statistics) {
                            print(log)
                        }
                    }
                }
                if !trace.isEmpty {
                    Task.detached(priority: .utility) {
                        let counts = statistics.historyResetReasons.map { "\($0.key.rawValue)=\($0.value)" }.sorted()
                            .joined(separator: " ")
                        print("PLAYGLIDE_HISTORY_RESETS \(token) \(counts)")
                        let didDropCounts = WorkspaceModel.formatReasonCounts(statistics.ingressDropReasons)
                        let gateDropCounts = WorkspaceModel.formatReasonCounts(statistics.gateDropReasons)
                        let authMs = statistics.videoAuthSeconds.map { String(format: "%.2f", $0 * 1000) } ?? "-"
                        let startMs =
                            statistics.captureSessionStartSeconds.map { String(format: "%.2f", $0 * 1000) } ?? "-"
                        let firstCallbackMs =
                            statistics.firstRawVideoCallbackAt.map {
                                String(format: "%.2f", max(0, $0 - startedAt) * 1000)
                            } ?? "-"
                        let firstPresentedMs =
                            statistics.firstPresentedAt.map {
                                String(format: "%.2f", max(0, $0 - startedAt) * 1000)
                            } ?? "-"
                        let firstAudioMs =
                            statistics.firstAudioAnchorAt.map {
                                String(format: "%.2f", max(0, $0 - startedAt) * 1000)
                            } ?? "-"
                        print(
                            "PLAYGLIDE_CAPTURE_LIFECYCLE \(token) rawCallbacks=\(statistics.rawVideoCallbacks)"
                                + " received=\(statistics.received) inputOverwrites=\(statistics.inputOverwrites)"
                                + " didDrop=\(didDropCounts) gateDrop=\(gateDropCounts)"
                                + " authMs=\(authMs) sessionStartMs=\(startMs)"
                                + " startupStalled=\(statistics.startupSessionStalled)"
                                + " coldBlackRecoveries=\(statistics.coldBlackRecoveries)"
                                + " firstCallbackMs=\(firstCallbackMs) firstPresentedMs=\(firstPresentedMs)"
                                + " firstAudioAnchorMs=\(firstAudioMs)")
                        let encoded = statistics.previewFullRenders + statistics.previewCacheHits
                        let originalP95 = statistics.presentationLatency.p95.map { String(format: "%.2f", $0) } ?? "-"
                        let intervalP99 = statistics.presentedIntervals.p99.map { String(format: "%.2f", $0) } ?? "-"
                        print(
                            "PLAYGLIDE_PREVIEW \(token) callbacks=\(statistics.displayUpdates) encoded=\(encoded)"
                                + " presentedOriginals=\(statistics.presented - statistics.presentedGenerated)"
                                + " presentedMidpoints=\(statistics.presentedGenerated)"
                                + " recentOriginalP95Ms=\(originalP95) recentIntervalP99Ms=\(intervalP99)")
                        let rows = trace.map(\.csv).joined(separator: "\n")
                        print("PLAYGLIDE_FRAME_TRACE \(token)\n\(FrameTraceEvent.csvHeader)\n\(rows)")
                        for snapshot in snapshots { print(snapshot.log(generation: token)) }
                        if let firstMissedSnapshot { print(firstMissedSnapshot.log(generation: token)) }
                        if let normalWindowSnapshot { print(normalWindowSnapshot.log(generation: token)) }
                    }
                }
                self.pollTask?.cancel()
                self.pollTask = nil
                self.session = nil
                self.runTask = nil
                self.applied = nil
                self.endActivity()
                self.waitingForInput = false
                self.waitingForPresentation = false
                self.state = .idle
                self.syncSystemHDRMode()
                self.telemetry.reset()
            }
        } catch {
            mailbox.finish(token)
            applied = nil
            endActivity()
            waitingForInput = false
            waitingForPresentation = false
            state = .idle
            syncSystemHDRMode()
            errorMessage = AppText(error: error)
        }
    }
    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }
    var effectiveHDR10Active: Bool {
        let activeSettings = applied ?? draft
        guard active, !stopRequested, activeSettings.source == .captureCard else { return false }
        switch activeSettings.colorMode {
        case .sdrRec709: return false
        case .hdr10PQ: return true
        case .automatic: return detectedHDR10
        }
    }
    func setPreviewDisplayID(_ displayID: Int?) {
        guard previewDisplayID != displayID else { return }
        previewDisplayID = displayID
        syncSystemHDRMode()
    }
    func setDisplayEDRHeadroom(_ headroom: Double) {
        let clamped = headroom.isFinite && headroom >= 1.0 ? headroom : 1.0
        if abs(displayEDRHeadroom - clamped) > 0.01 {
            displayEDRHeadroom = clamped
        }
    }
    func refreshDisplayEDRHeadroom() {
        guard defaults === UserDefaults.standard else { return }
        let screen =
            previewDisplayID.flatMap { id in
                NSScreen.screens.first {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue == id
                }
            } ?? NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen
        guard let screen else { return }
        let headroom = max(
            Double(screen.maximumExtendedDynamicRangeColorComponentValue),
            Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue))
        setDisplayEDRHeadroom(headroom)
    }
    var displaySupportsActiveEDR: Bool {
        displayEDRHeadroom > 1.01
    }
    func syncSystemHDRMode() {
        systemHDRSyncCount += 1
        guard defaults === UserDefaults.standard else { return }
        SystemDisplayHDRController.shared.update(
            hdrSessionActive: effectiveHDR10Active,
            policy: draft.systemHDRPolicy,
            immersive: immersive,
            displayID: previewDisplayID
        )
        refreshDisplayEDRHeadroom()
    }
    func stop() {
        // Increment stop intent unconditionally (even when already stopping during a restart) so
        // suspended applyConfiguration()/restart() tasks never resurrect a user-stopped session (SE-0306).
        userStopGeneration &+= 1
        applyRequestGeneration &+= 1
        stopInternal()
    }
    private func stopInternal() {
        hotApplyTask?.cancel()
        hotApplyTask = nil
        guard active, !stopRequested else { return }
        stopRequested = true
        state = .stopping
        syncSystemHDRMode()
        runTask?.cancel()
        let session = session
        Task { await session?.stop() }
    }
    func stopAndWait() async {
        stop()
        let running = runTask
        await running?.value
    }
    func applyConfiguration() async {
        guard active, !stopRequested else { return }
        updateUpscalingTarget()
        guard configurationChanged else { return }
        let targetDraft = draft
        let targetSession = session
        let targetToken = generation
        let stopEpoch = userStopGeneration
        applyRequestGeneration &+= 1
        let requestID = applyRequestGeneration
        if canHotApplyConfiguration, let targetSession {
            if let inputSize = statistics.inputSize {
                do {
                    _ = try ProcessingPlan.make(size: inputSize, settings: targetDraft)
                } catch {
                    errorMessage = AppText(error: error)
                    return
                }
            }
            let reconfigured: Bool
            if let override = reconfigureSessionForTesting {
                reconfigured = await override(targetDraft)
            } else {
                reconfigured = await targetSession.reconfigure(to: targetDraft)
            }
            // Re-verify all actor invariants on BOTH success and fallback branches after `await` (SE-0306).
            guard active, !stopRequested, userStopGeneration == stopEpoch,
                generation == targetToken, session === targetSession
            else { return }
            if reconfigured {
                errorMessage = nil
                applied = targetDraft
                syncSystemHDRMode()
                refreshStatistics()
                if configurationChanged {
                    scheduleHotApplyIfPossible()
                }
                return
            }
            guard applyRequestGeneration == requestID else { return }
        }
        guard active, !stopRequested, userStopGeneration == stopEpoch, generation == targetToken else { return }
        await restartIfUnstopped(expectedStopEpoch: stopEpoch)
    }
    func selectQuickProfile(interpolation: InterpolationStrategy, hybridQuality: HybridQuality? = nil) {
        var next = draft
        next.interpolation = interpolation
        if let hybridQuality {
            next.backend = .automatic
            next.hybridQuality = hybridQuality
        }
        draft = next
    }
    func restart() async {
        let stopEpoch = userStopGeneration
        await restartIfUnstopped(expectedStopEpoch: stopEpoch)
    }
    private func restartIfUnstopped(expectedStopEpoch: UInt64) async {
        stopInternal()
        let running = runTask
        await running?.value
        guard userStopGeneration == expectedStopEpoch, !Task.isCancelled, !active else { return }
        start()
    }
    private func refreshStatistics() {
        guard active else { return }
        poll(generation, forcePublish: true)
    }

    private func resetStructuralMetrics() {
        if hasOutput { hasOutput = false }
        if inputSize != nil { inputSize = nil }
        if outputSize != nil { outputSize = nil }
        if outputFrameDuration != 0 { outputFrameDuration = 0 }
        if detectedHDR10 { detectedHDR10 = false }
        if activeSignalWarning != nil { activeSignalWarning = nil }
        let disabledAudio = AppText("未启用", "Disabled")
        if audioStatus != disabledAudio { audioStatus = disabledAudio }
        if activeModeFGHeld { activeModeFGHeld = false }
        if activeModeEffectiveMultiplier != 1 { activeModeEffectiveMultiplier = 1 }
        if activeModePassthrough { activeModePassthrough = false }
        if activeModeHighRefreshPassthrough { activeModeHighRefreshPassthrough = false }
    }

    private func applyStructuralMetrics(
        hasOutput nextHasOutput: Bool, inputSize nextInputSize: VideoSize?, outputSize nextOutputSize: VideoSize?,
        outputFrameDuration nextOutputFrameDuration: Double, detectedHDR10 nextDetectedHDR10: Bool,
        signalWarning nextSignalWarning: AppText?, audioStatus nextAudioStatus: AppText,
        fgHeld nextFGHeld: Bool, activeEffectiveMultiplier nextMultiplier: Int,
        hasPassthroughFrames nextPassthrough: Bool, isHighRefreshPassthrough nextHighRefreshPassthrough: Bool
    ) {
        if hasOutput != nextHasOutput { hasOutput = nextHasOutput }
        if inputSize != nextInputSize { inputSize = nextInputSize }
        if outputSize != nextOutputSize { outputSize = nextOutputSize }
        if abs(outputFrameDuration - nextOutputFrameDuration) > 0.00005 {
            outputFrameDuration = nextOutputFrameDuration
        }
        if detectedHDR10 != nextDetectedHDR10 { detectedHDR10 = nextDetectedHDR10 }
        if activeSignalWarning != nextSignalWarning { activeSignalWarning = nextSignalWarning }
        if audioStatus != nextAudioStatus { audioStatus = nextAudioStatus }
        if activeModeFGHeld != nextFGHeld { activeModeFGHeld = nextFGHeld }
        if activeModeEffectiveMultiplier != nextMultiplier { activeModeEffectiveMultiplier = nextMultiplier }
        if activeModePassthrough != nextPassthrough { activeModePassthrough = nextPassthrough }
        if activeModeHighRefreshPassthrough != nextHighRefreshPassthrough {
            activeModeHighRefreshPassthrough = nextHighRefreshPassthrough
        }
    }

    private func poll(_ token: UUID, forcePublish: Bool = false) {
        guard generation == token else { return }
        let now = mediaHostTime()
        let activeSource = (applied ?? draft).source
        let previous = PreviewPollState(
            starting: state == .starting, active: active, stopping: stopRequested, waitingForInput: waitingForInput,
            inputSize: inputSize, outputFrameDuration: outputFrameDuration,
            signalWarning: activeSignalWarning, detectedHDR10: detectedHDR10,
            source: activeSource, sessionStartedAt: sessionStartedAt,
            waitingForPresentation: waitingForPresentation)
        let wantsHUDRefresh: Bool
        if immersive && fullscreenHUDVisible {
            hudPollTick &+= 1
            wantsHUDRefresh = !hudPollTick.isMultiple(of: 2)
        } else {
            wantsHUDRefresh = false
        }
        if FrameMailbox.liveTelemetrySummaryEnabled && !diagnosticsPresented {
            let summary: LiveTelemetrySummary
            if !forcePublish && previewOnly && !wantsHUDRefresh {
                guard let changed = mailbox.previewLiveSummary(token, previous: previous, now: now) else { return }
                summary = changed
            } else {
                guard
                    let fetched = mailbox.liveSummary(
                        token, includeLatencyPercentiles: !previewOnly || wantsHUDRefresh)
                else { return }
                summary = fetched
            }
            let becameRunning = state == .starting && summary.lastOutputTime > 0
            let isWaiting = previous.isWaiting(lastInputTime: summary.lastInputTime, now: now)
            let isPresentationStalled = previous.isPresentationStalled(
                firstOutputAt: summary.firstOutputAt, lastOutputTime: summary.lastOutputTime,
                presented: summary.presented, now: now)
            let rates = rateWindow.record(
                time: now, input: summary.received, content: summary.content,
                generated: summary.generated, presented: summary.presented)
            let nextPressure = pressureMonitor.update(
                now: now, interval: summary.contentInterval,
                processingCount: summary.processingSampleCount, processingMean: summary.processingRecentMean,
                processed: summary.content, ingress: summary.ingressDropped,
                cadence: summary.ingressCadenceDisruptions, expired: summary.generatedExpired,
                held: summary.fgHeld)
            telemetry.inputFPS = rates.input
            telemetry.contentFPS = rates.content
            telemetry.presentedFPS = rates.presented
            telemetry.generatedFPS = rates.generated
            telemetry.pressure = nextPressure
            telemetry.recentReplacements = pressureMonitor.recentReplacements
            telemetry.presentationLatencyP50 = summary.presentationLatencyP50
            telemetry.presentationLatencyP95 = summary.presentationLatencyP95
            telemetry.audioSyncErrorMilliseconds = summary.audioSyncErrorMilliseconds
            telemetry.activeEffectiveMultiplier = summary.activeEffectiveMultiplier
            telemetry.fgHeld = summary.fgHeld
            telemetry.passthroughFrames = summary.passthroughFrames
            telemetry.contentInterval = summary.contentInterval
            applyStructuralMetrics(
                hasOutput: summary.lastOutputTime > 0, inputSize: summary.inputSize, outputSize: summary.outputSize,
                outputFrameDuration: summary.outputFrameDuration, detectedHDR10: summary.detectedHDR10,
                signalWarning: summary.signalWarning, audioStatus: summary.audioStatus, fgHeld: summary.fgHeld,
                activeEffectiveMultiplier: summary.activeEffectiveMultiplier,
                hasPassthroughFrames: summary.passthroughFrames > 0,
                isHighRefreshPassthrough: summary.contentInterval > 0 && summary.contentInterval < 1.0 / 90.0)
            if previous.detectedHDR10 != summary.detectedHDR10 { syncSystemHDRMode() }
            if waitingForInput != isWaiting { waitingForInput = isWaiting }
            if waitingForPresentation != isPresentationStalled { waitingForPresentation = isPresentationStalled }
            if becameRunning { state = .running }
            if let error = summary.error, !stopRequested {
                errorMessage = error
                stop()
            }
            return
        }
        let next: PipelineStatistics
        // Keep idle fullscreen polls from retaining all of the statistics arrays.
        if !forcePublish && previewOnly && !diagnosticsPresented && !wantsHUDRefresh {
            guard let changed = mailbox.previewSnapshot(token, previous: previous, now: now) else { return }
            next = changed
        } else {
            next = mailbox.snapshot()
        }
        let becameRunning = state == .starting && next.lastOutputTime > 0
        let isWaiting = previous.isWaiting(lastInputTime: next.lastInputTime, now: now)
        let isPresentationStalled = previous.isPresentationStalled(
            firstOutputAt: next.firstOutputAt, lastOutputTime: next.lastOutputTime,
            presented: next.presented, now: now)
        let rates = rateWindow.record(
            time: now, input: next.received, content: next.content,
            generated: next.generated, presented: next.presented)
        let nextPressure = pressureMonitor.update(
            now: now, interval: next.contentInterval, processing: next.processingSamples,
            processed: next.content, ingress: next.ingressDropped, cadence: next.ingressCadenceDisruptions,
            expired: next.generatedExpired, held: next.fgHeld)
        let latencyPercentiles = next.presentationLatency.percentiles()
        telemetry.inputFPS = rates.input
        telemetry.contentFPS = rates.content
        telemetry.presentedFPS = rates.presented
        telemetry.generatedFPS = rates.generated
        telemetry.pressure = nextPressure
        telemetry.recentReplacements = pressureMonitor.recentReplacements
        telemetry.presentationLatencyP50 = latencyPercentiles?.p50
        telemetry.presentationLatencyP95 = latencyPercentiles?.p95
        telemetry.audioSyncErrorMilliseconds = next.audioSyncErrorMilliseconds
        telemetry.activeEffectiveMultiplier = next.activeEffectiveMultiplier
        telemetry.fgHeld = next.fgHeld
        telemetry.passthroughFrames = next.passthroughFrames
        telemetry.contentInterval = next.contentInterval
        statistics = next
        applyStructuralMetrics(
            hasOutput: next.lastOutputTime > 0, inputSize: next.inputSize, outputSize: next.outputSize,
            outputFrameDuration: next.outputFrameDuration, detectedHDR10: next.detectedHDR10,
            signalWarning: next.signalWarning, audioStatus: next.audioStatus, fgHeld: next.fgHeld,
            activeEffectiveMultiplier: next.activeEffectiveMultiplier,
            hasPassthroughFrames: next.passthroughFrames > 0,
            isHighRefreshPassthrough: next.contentInterval > 0 && next.contentInterval < 1.0 / 90.0)
        if previous.detectedHDR10 != next.detectedHDR10 { syncSystemHDRMode() }
        if waitingForInput != isWaiting { waitingForInput = isWaiting }
        if waitingForPresentation != isPresentationStalled { waitingForPresentation = isPresentationStalled }
        if becameRunning { state = .running }
        if let error = next.error, !stopRequested {
            errorMessage = error
            stop()
        }
    }
    func revealFullscreenControls(pointerNearTopChrome: Bool = true) {
        guard immersive, isApplicationActive() else { return }
        if !pointerNearTopChrome, fullscreenChromeHovering {
            fullscreenChromeHovering = false
        }
        setCursorHidden(false)
        if !fullscreenControlsVisible { fullscreenControlsVisible = true }
        scheduleFullscreenIdleHide()
    }
    func noteFullscreenPointerMicroMove() {
        guard immersive, isApplicationActive() else { return }
        setCursorHidden(false)
        scheduleFullscreenIdleHide()
    }
    func setFullscreenChromeHovering(_ hovering: Bool) {
        let effective = hovering && immersive && fullscreenControlsVisible
        guard fullscreenChromeHovering != effective else { return }
        fullscreenChromeHovering = effective
        if effective {
            setCursorHidden(false)
            scheduleFullscreenIdleHide()
        } else if immersive {
            scheduleFullscreenIdleHide()
        }
    }
    func hideFullscreenControls() {
        fullscreenChromeHovering = false
        cancelFullscreenIdleHide(restoreCursor: true)
        if fullscreenControlsVisible { fullscreenControlsVisible = false }
    }
    func handleApplicationResignedActive() {
        fullscreenChromeHovering = false
        cancelFullscreenIdleHide(restoreCursor: true)
        if fullscreenControlsVisible { fullscreenControlsVisible = false }
    }
    func handleApplicationBecameActive() {
        guard immersive, !diagnosticsPresented else { return }
        scheduleFullscreenIdleHide()
    }
    private func scheduleFullscreenIdleHide() {
        hideControlsTask?.cancel()
        guard immersive else {
            hideControlsTask = nil
            return
        }
        let timeout = fullscreenChromeHovering ? fullscreenChromeHoverIdleTimeout : fullscreenControlIdleTimeout
        hideControlsTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.hideFullscreenControlsForIdle()
        }
    }
    private func cancelFullscreenIdleHide(restoreCursor: Bool) {
        hideControlsTask?.cancel()
        hideControlsTask = nil
        if restoreCursor { setCursorHidden(false) }
    }
    private func hideFullscreenControlsForIdle() {
        hideControlsTask = nil
        fullscreenChromeHovering = false
        if fullscreenControlsVisible { fullscreenControlsVisible = false }
        setCursorHidden(true)
    }
    private func setCursorHidden(_ hidden: Bool) {
        if hidden {
            guard autoHideCursor, immersive, !diagnosticsPresented, !fullscreenChromeHovering,
                isApplicationActive()
            else { return }
            cursorHidden = true
            applyCursorHidden(true)
        } else if cursorHidden {
            cursorHidden = false
            applyCursorHidden(false)
        }
    }
    func togglePreviewExpansion() {
        guard !immersive else { return }
        previewExpanded.toggle()
    }
    func toggleFullscreenHUD() {
        fullscreenHUDVisible.toggle()
    }

    nonisolated static func formatReasonCounts<Key: RawRepresentable>(
        _ counts: [Key: Int]
    ) -> String where Key.RawValue == String {
        guard !counts.isEmpty else { return "none" }
        return counts.map { "\($0.key.rawValue)=\($0.value)" }.sorted().joined(separator: ",")
    }

    func toggleFullScreen() {
        let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible })
        window?.toggleFullScreen(nil)
    }
}

enum PrivacySettingsPane: String, Equatable, Sendable {
    case camera
    case microphone
    case screenRecording

    var settingsURL: URL {
        switch self {
        case .camera:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!
        case .microphone:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        case .screenRecording:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        }
    }

    static func match(errorMessage: AppText) -> Self? {
        let english = errorMessage.english.lowercased()
        let chinese = errorMessage.chinese
        if english.contains("privacy & security → camera") || chinese.contains("相机权限") {
            return .camera
        }
        if english.contains("privacy & security → microphone") || chinese.contains("音频权限")
            || chinese.contains("麦克风")
        {
            return .microphone
        }
        if english.contains("screen capture") || english.contains("screen recording")
            || chinese.contains("窗口采集") || chinese.contains("屏幕录制")
        {
            return .screenRecording
        }
        return nil
    }
}

enum SessionState: String {
    case idle, starting, running, stopping
    var title: AppText {
        switch self {
        case .idle: AppText("未运行", "Idle")
        case .starting: AppText("准备输入与处理器…", "Preparing Capture…")
        case .running: AppText("运行中", "Running")
        case .stopping: AppText("正在停止…", "Stopping…")
        }
    }
}


/// Lumora: downloads the zipped app from the public releases repository, swaps the installed bundle once the
/// app has quit, and relaunches the new version.
enum LumoraUpdateInstaller {
    struct InstallError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    @MainActor
    static func install(from url: URL) async throws {
        let (downloaded, response) = try await URLSession.shared.download(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw InstallError(message: "HTTP \(http.statusCode)")
        }
        let fileManager = FileManager.default
        let work = fileManager.temporaryDirectory.appendingPathComponent("LumoraUpdate-\(UUID().uuidString)")
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        let zip = work.appendingPathComponent("update.zip")
        try fileManager.moveItem(at: downloaded, to: zip)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, work.appendingPathComponent("unpacked").path])
        let unpacked = work.appendingPathComponent("unpacked")
        guard
            let newApp = try fileManager.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension == "app" })
        else { throw InstallError(message: "в архиве нет приложения") }
        let target = Bundle.main.bundleURL
        guard target.pathExtension == "app" else { throw InstallError(message: "неизвестный путь установки") }
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
            while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done
            /bin/rm -rf "\(target.path)"
            /usr/bin/ditto "\(newApp.path)" "\(target.path)"
            /usr/bin/xattr -dr com.apple.quarantine "\(target.path)" 2>/dev/null
            /usr/bin/open "\(target.path)"
            /bin/rm -rf "\(work.path)"
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try process.run()
        NSApp.terminate(nil)
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw InstallError(message: "\(tool) завершился с кодом \(process.terminationStatus)")
        }
    }
}


/// Lumora: one user-facing choice that maps onto PlayGlide's interpolation settings.
enum LumoraFrameGeneration: Int, CaseIterable, Identifiable, Sendable {
    case off, clean, balanced1008, balanced864, fast, quality
    var id: Self { self }
    var title: String {
        switch self {
        case .off: return "Выкл"
        case .clean: return "Нейросеть Apple · чистая (1080p)"
        case .balanced1008: return "Нейросеть Apple · сбалансированная (1008p)"
        case .balanced864: return "Нейросеть Apple · сбалансированная (864p)"
        case .fast: return "Нейросеть Apple · быстрая (720p)"
        case .quality: return "Нейросеть Apple · макс. качество (выше задержка)"
        }
    }
    var shortTitle: String {
        switch self {
        case .off: return "Выкл"
        case .clean: return "1080p"
        case .balanced1008: return "1008p"
        case .balanced864: return "864p"
        case .fast: return "720p"
        case .quality: return "Качество"
        }
    }
    var hybridQuality: HybridQuality? {
        switch self {
        case .clean: return .hd1080
        case .balanced1008: return .mid1008
        case .balanced864: return .mid864
        case .fast: return .fast720
        case .off, .quality: return nil
        }
    }
}

extension WorkspaceModel {
    var lumoraFrameGeneration: LumoraFrameGeneration {
        get {
            if draft.interpolation == .off { return .off }
            if draft.backend == .frameRateConversion { return .quality }
            switch draft.hybridQuality {
            case .fast720: return .fast
            case .mid1008: return .balanced1008
            case .mid864: return .balanced864
            case .hd1080: return .clean
            }
        }
        set {
            var next = draft
            switch newValue {
            case .off:
                next.interpolation = .off
            case .clean, .balanced1008, .balanced864, .fast:
                next.interpolation = .double
                next.backend = .automatic
                next.hybridQuality = newValue.hybridQuality ?? .hd1080
            case .quality:
                next.interpolation = .double
                next.backend = .frameRateConversion
            }
            draft = next
        }
    }

    func toggleSettingsPanel() {
        if previewOnly {
            fullscreenInspectorVisible.toggle()
        } else {
            inspectorVisible.toggle()
        }
    }
}
