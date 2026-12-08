import AVFoundation
import AppKit
import SwiftUI

struct WorkspaceView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var model: WorkspaceModel
    let language: AppLanguage
    @Binding var languageSelection: AppLanguage
    @Binding var usesLightAppearance: Bool
    @State private var hostWindow: NSWindow?

    private var studioBackground: Color {
        colorScheme == .light
            ? Color(red: 0.93, green: 0.95, blue: 0.97)
            : Color(red: 0.055, green: 0.06, blue: 0.075)
    }

    private var inspectorBackground: Color {
        colorScheme == .light
            ? Color(red: 0.98, green: 0.985, blue: 0.99)
            : Color(red: 0.082, green: 0.088, blue: 0.106)
    }

    private var appearanceActionTitle: String {
        usesLightAppearance
            ? language.text("切换到深色外观", "Switch to Dark Appearance")
            : language.text("切换到浅色外观", "Switch to Light Appearance")
    }

    var body: some View {
        ZStack {
            if model.immersive {
                Color.black.ignoresSafeArea(.container)
            } else {
                workspace
                    .opacity(model.previewOnly ? 0 : 1)
                    .allowsHitTesting(!model.previewOnly)
                    .accessibilityHidden(model.previewOnly)
            }
        }
        .tint(colorScheme.workspaceAccent)
        .background(studioBackground.ignoresSafeArea())
        .background(
            WindowHostAccessor { window in
                if hostWindow !== window { hostWindow = window }
            }
        )
        .overlayPreferenceValue(PreviewBoundsKey.self) { anchor in
            GeometryReader { geometry in
                let bounds =
                    model.previewOnly
                    ? CGRect(origin: .zero, size: geometry.size)
                    : anchor.map { geometry[$0] } ?? .zero
                // Keep one Metal surface alive while only its bounds change.
                // Collapsing the inspector or expanding the preview must not restart capture.
                PreviewPanel(model: model, language: language)
                    .frame(width: bounds.width, height: bounds.height)
                    .position(x: bounds.midX, y: bounds.midY)
                    .opacity(model.previewOnly || anchor != nil ? 1 : 0)
                    .allowsHitTesting(model.previewOnly || anchor != nil)
                    .accessibilityHidden(!model.previewOnly && anchor == nil)
            }
            .ignoresSafeArea(.container, edges: model.immersive ? .all : [])
        }
        .overlay(alignment: .trailing) {
            if model.previewOnly && model.fullscreenInspectorVisible {
                SessionInspector(model: model, language: language)
                    .frame(width: 316)
                    .frame(maxHeight: .infinity)
                    .background(.regularMaterial)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1)
                    }
                    .ignoresSafeArea(.container, edges: model.immersive ? .all : [])
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.fullscreenInspectorVisible)
        .toolbarVisibility(model.immersive ? .hidden : .visible, for: .windowToolbar)
        .onExitCommand {
            if model.immersive {
                model.toggleFullScreen()
            } else if model.previewExpanded {
                model.previewExpanded = false
            }
        }
        .task { await model.refreshDevices() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            Task { await model.refreshDevices() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            Task { await model.refreshDevices() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            guard hostWindow == nil || (note.object as? NSWindow) === hostWindow else { return }
            model.immersive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { note in
            guard hostWindow == nil || (note.object as? NSWindow) === hostWindow else { return }
            model.hideFullscreenControls()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            guard hostWindow == nil || (note.object as? NSWindow) === hostWindow else { return }
            model.immersive = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            model.handleApplicationResignedActive()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.handleApplicationBecameActive()
        }
        .onDisappear { model.stop() }
        .sheet(isPresented: $model.diagnosticsPresented) {
            if BuildFeatures.developerUI {
                PerformanceDiagnosticsView(model: model, language: language)
            }
        }
    }

    private var workspace: some View {
        HStack(spacing: 0) {
            videoStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.inspectorVisible {
                Rectangle()
                    .fill(Color.primary.opacity(0.07))
                    .frame(width: 1)
                SessionInspector(model: model, language: language)
                    .frame(width: 316)
                    .background(inspectorBackground, ignoresSafeAreaEdges: .bottom)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.inspectorVisible)
        .toolbarBackground(studioBackground, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                if !model.previewOnly {
                    Text("Lumora")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 4)
                }
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .navigation) {
                if !model.previewOnly {
                    toolbarStatusPill
                }
            }
            ToolbarSpacer(.flexible)
            ToolbarItemGroup(placement: .primaryAction) {
                if !model.previewOnly {
                    Button {
                        model.originalComparison.toggle()
                    } label: {
                        Image(systemName: "rectangle.split.2x1")
                            .foregroundStyle(model.originalComparison ? colorScheme.workspaceAccent : Color.primary)
                    }
                    .disabled(!model.active || !model.hasOutput)
                    .accessibilityLabel(
                        language.text(
                            "分屏对照原画与处理后画面",
                            "Compare Original and Processed"
                        )
                    )
                    .help(
                        language.text(
                            "左右分屏对照原画与处理后画面",
                            "Split view comparing original on the left and processed video on the right"
                        ))

                    Button {
                        model.toggleFullScreen()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .keyboardShortcut("f", modifiers: [.command, .control])
                    .accessibilityLabel(language.text("全屏预览", "Enter Fullscreen"))
                    .help(language.text("全屏预览（⌃⌘F）", "Enter Fullscreen (⌃⌘F)"))
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if !model.previewOnly {
                    Menu {
                        ForEach(AppLanguage.allCases, id: \.self) { option in
                            Button {
                                languageSelection = option
                            } label: {
                                if languageSelection == option {
                                    Label(option.optionName, systemImage: "checkmark")
                                } else {
                                    Text(option.optionName)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "globe")
                            Text(languageSelection.compactLabel)
                                .font(.caption.weight(.medium))
                        }
                    }
                    .menuIndicator(.hidden)
                    .accessibilityLabel(language.text("切换界面语言", "Switch Interface Language"))
                    .help(language.text("切换界面语言", "Switch Interface Language"))
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if !model.previewOnly {
                    Button(appearanceActionTitle, systemImage: usesLightAppearance ? "moon.fill" : "sun.max.fill") {
                        usesLightAppearance.toggle()
                    }
                    .labelStyle(.iconOnly)
                    .help(appearanceActionTitle)

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            model.inspectorVisible.toggle()
                        }
                    } label: {
                        Image(systemName: "sidebar.right")
                            .foregroundStyle(model.inspectorVisible ? colorScheme.workspaceAccent : Color.primary)
                    }
                    .accessibilityLabel(
                        model.inspectorVisible
                            ? language.text("收起设置栏", "Hide Inspector")
                            : language.text("展开设置栏", "Show Inspector")
                    )
                    .help(
                        model.inspectorVisible
                            ? language.text("收起设置栏（⌥⌘I）", "Hide Inspector (⌥⌘I)")
                            : language.text("展开设置栏（⌥⌘I）", "Show Inspector (⌥⌘I)")
                    )
                }
            }
        }
    }

    private var toolbarStatusPill: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)
                .shadow(color: statusDotColor.opacity(model.state == .running ? 0.7 : 0), radius: 4)
            Text(toolbarStatusText)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(model.state == .running ? .primary : .secondary)
        }
        .padding(.horizontal, 6)
    }

    private var statusDotColor: Color {
        if model.errorMessage != nil || model.signalWarning != nil { return .orange }
        switch model.state {
        case .running:
            return (model.waitingForInput || model.waitingForPresentation) ? .orange : colorScheme.workspaceAccent
        case .starting, .stopping: return .yellow
        case .idle: return Color.primary.opacity(0.35)
        }
    }

    private var toolbarStatusText: String {
        switch model.state {
        case .idle:
            return language.text("待机", "Ready")
        case .starting:
            return language.text("连接中…", "Connecting…")
        case .stopping:
            return language.text("停止中…", "Stopping…")
        case .running:
            if model.waitingForInput {
                return language.text("等待信号", "Waiting for Signal")
            }
            if model.waitingForPresentation {
                return language.text("等待呈现", "Waiting for Display")
            }
            return activeModeTag
        }
    }

    private var activeModeTag: String {
        model.activeModeTag(in: language)
    }

    private var videoStage: some View {
        VStack(spacing: 10) {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(minHeight: 320)
                .anchorPreference(key: PreviewBoundsKey.self, value: .bounds) { $0 }

            if model.active && model.hasOutput {
                liveBottomStrip
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }

    private var liveBottomStrip: some View {
        HStack(spacing: 8) {
            if let size = model.outputSize {
                stripChip(size.description)
            }
            if model.effectiveHDR10Active {
                if model.displaySupportsActiveEDR {
                    stripChip("HDR10", tint: colorScheme.workspaceAccent)
                } else {
                    stripChip(language.text("HDR10 → SDR", "HDR10 → SDR"), tint: colorScheme.workspaceWarning)
                        .help(
                            language.text(
                                "显示器当前未开启系统 HDR，已自动映射为 SDR 显示",
                                "Display HDR is off; HDR10 input is tone-mapped to SDR."))
                }
            }
            if model.applied?.upscaling == .metalFXSpatial {
                stripChip("MetalFX", tint: colorScheme.workspaceAccent)
            }
            LiveTelemetryStripMetrics(
                telemetry: model.telemetry,
                active: model.active,
                showsAudioSync: model.applied?.source == .captureCard && model.applied?.audioEnabled == true,
                language: language)
            Spacer()
            if model.applied?.source == .captureCard, model.applied?.audioEnabled == true {
                Button {
                    model.toggleAudioMute()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: model.audioControls.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .foregroundStyle(model.audioControls.muted ? Color.secondary : colorScheme.workspaceAccent)
                        Text(
                            model.audioControls.muted
                                ? language.text("静音", "Muted")
                                : "\(Int((model.audioControls.clampedVolume * 100).rounded()))%"
                        )
                        .monospacedDigit()
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(model.audioControls.muted ? .secondary : .primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.055), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(language.text("静音或恢复音频（⌥⌘M）", "Mute or Unmute Audio (⌥⌘M)"))
            }
            Button {
                model.togglePreviewExpansion()
            } label: {
                Image(systemName: "viewfinder")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.055), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(language.text("窗口内最大化画面", "Expand Preview in Window"))
            .help(language.text("窗口内最大化画面（双击画面 / ⇧⌘M）", "Expand preview in window (Double-click / ⇧⌘M)"))
        }
        .padding(.horizontal, 2)
    }

    private func stripChip(_ title: String, tint: Color = .secondary) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(tint == .secondary ? .primary.opacity(0.85) : tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                (tint == .secondary ? Color.primary.opacity(0.055) : tint.opacity(0.14)),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    tint == .secondary ? Color.primary.opacity(0.07) : tint.opacity(0.28),
                    lineWidth: 1)
            )
    }
}

private struct LiveTelemetryStripMetrics: View {
    @Environment(\.colorScheme) private var colorScheme
    let telemetry: LiveTelemetryModel
    let active: Bool
    let showsAudioSync: Bool
    let language: AppLanguage

    var body: some View {
        let latencyP50 = telemetry.presentationLatencyP50
        let audioSyncMs = showsAudioSync ? telemetry.audioSyncErrorMilliseconds : nil
        Group {
            if telemetry.presentedFPS > 0.5 || latencyP50 != nil {
                let showInterpolatedFlow = telemetry.activeEffectiveMultiplier > 1 && telemetry.contentFPS > 0.5
                HStack(spacing: 8) {
                    if telemetry.presentedFPS > 0.5 {
                        HStack(spacing: 4) {
                            Image(systemName: showInterpolatedFlow ? "sparkles" : "play.circle")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(colorScheme.workspaceAccent)
                            if showInterpolatedFlow {
                                Text(String(format: "%.1f", telemetry.contentFPS))
                                    .foregroundStyle(.secondary)
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            Text(String(format: "%.1f", telemetry.presentedFPS))
                                .foregroundStyle(.primary)
                            Text("fps")
                                .foregroundStyle(.secondary)
                        }
                        .help(
                            language.text(
                                "实时帧率（输入内容 → 实际显示）",
                                "Live frame rate (source content → presented output)"))
                    }
                    if let p50 = latencyP50 {
                        if telemetry.presentedFPS > 0.5 { telemetryDivider }
                        let p95Suffix =
                            telemetry.presentationLatencyP95.map { String(format: " · p95 %.1f ms", $0) } ?? ""
                        HStack(spacing: 4) {
                            Text(language.text("延迟", "Latency"))
                                .foregroundStyle(.secondary)
                            Text(String(format: "%.0f", p50))
                                .foregroundStyle(p50 > 90 ? colorScheme.workspaceWarning : Color.primary)
                            Text("ms")
                                .foregroundStyle(.secondary)
                        }
                        .help(
                            language.text(
                                String(format: "画面端到端延迟：中位 %.1f ms%@", p50, p95Suffix),
                                String(format: "Capture-to-display latency: median %.1f ms%@", p50, p95Suffix)))
                    }
                    if let syncMs = audioSyncMs {
                        if telemetry.presentedFPS > 0.5 || latencyP50 != nil { telemetryDivider }
                        let tightSync = abs(syncMs) <= 25
                        HStack(spacing: 4) {
                            Circle()
                                .fill(tightSync ? colorScheme.workspaceAccent : Color.orange)
                                .frame(width: 5, height: 5)
                            Text(language.text("音画", "Sync"))
                                .foregroundStyle(.secondary)
                            Text(String(format: "%+.0f", syncMs))
                                .foregroundStyle(tightSync ? Color.primary : colorScheme.workspaceWarning)
                            Text("ms")
                                .foregroundStyle(.secondary)
                        }
                        .help(
                            language.text(
                                String(format: "音画同步偏差：%+.1f ms（接近 0 ms 表示声画对齐）", syncMs),
                                String(
                                    format: "Audio-video sync offset: %+.1f ms (closer to 0 ms is tighter)",
                                    syncMs)))
                    }
                }
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.055), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            }
            if telemetry.overloaded {
                Label(
                    telemetry.performanceMessage(active: active).localized(in: language),
                    systemImage: "exclamationmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(colorScheme.workspaceWarning)
                .lineLimit(1)
            }
        }
    }

    private var telemetryDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.14))
            .frame(width: 1, height: 10)
    }
}

private struct FullscreenHUDBadgeView: View {
    let telemetry: LiveTelemetryModel
    let settings: SessionDraft
    let language: AppLanguage

    var body: some View {
        Text(
            WorkspaceModel.formatFullscreenHUDSummary(
                presentedFPS: telemetry.presentedFPS, settings: settings,
                fgHeld: telemetry.fgHeld, activeEffectiveMultiplier: telemetry.activeEffectiveMultiplier,
                passthroughFrames: telemetry.passthroughFrames, contentInterval: telemetry.contentInterval,
                latencyP50: telemetry.presentationLatencyP50,
                audioSyncErrorMilliseconds: telemetry.audioSyncErrorMilliseconds, language: language)
        )
        .font(.system(.caption, design: .monospaced).weight(.medium))
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.black.opacity(0.55), in: Capsule())
        .padding(14)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct PerformanceDiagnosticsView: View {
    var model: WorkspaceModel
    let language: AppLanguage

    var body: some View {
        let summary = model.diagnosticSummary(in: language)
        VStack(alignment: .leading, spacing: 18) {
            Text(language.text("开发者性能诊断", "Developer Diagnostics")).font(.title2)
            ScrollView {
                Text(summary)
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(language.text("关闭", "Close")) { model.diagnosticsPresented = false }.keyboardShortcut(.cancelAction)
        }.padding(24).frame(minWidth: 620, idealHeight: 760)
    }
}

private struct PreviewPanel: View {
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.colorScheme) private var colorScheme
    var model: WorkspaceModel
    let language: AppLanguage

    private var unobstructedFullscreen: Bool {
        model.immersive && model.active && model.hasOutput
            && model.errorMessage == nil && !model.waitingForInput && !model.waitingForPresentation
            && !model.hasBlockingSignalWarning
    }

    private var showsFullscreenOverlays: Bool {
        model.immersive && (!unobstructedFullscreen || model.fullscreenControlsVisible)
    }

    private var showsExpandedOverlays: Bool {
        !model.immersive && model.previewExpanded
    }

    private var idleCopy: (icon: String, title: String, detail: String, actionLabel: String?) {
        switch model.draft.source {
        case .window:
            let hasWindow = model.canStart
            return (
                "macwindow",
                hasWindow
                    ? model.windowTitle.localized(in: language)
                    : language.text("选择要增强的窗口", "Choose a Window to Enhance"),
                hasWindow
                    ? language.text("窗口已就绪，点击下方按钮立即开始。", "Window is ready. Click below to start.")
                    : language.text("先在播放器或浏览器中打开视频，再选择对应窗口。", "Start video playback, then select that window."),
                hasWindow
                    ? language.text("开始采集", "Start Capture")
                    : language.text("选择窗口", "Choose Window")
            )
        case .testPattern:
            return (
                "sparkles.tv",
                language.text("内置测试源", "Built-In Test Pattern"),
                language.text("开发者模式合成信号源。", "Developer synthetic test signal."),
                language.text("运行测试源", "Run Test Pattern")
            )
        case .captureCard:
            if model.devices.isEmpty {
                return (
                    "tv.and.mediabox",
                    language.text("未检测到采集卡", "No Capture Card Detected"),
                    language.text(
                        "请将主机 HDMI 接入采集卡，并通过高速 USB 连接到 Mac。",
                        "Connect your console over HDMI to the capture card and plug the card into your Mac."
                    ),
                    nil
                )
            }
            let deviceName =
                model.devices.first(where: { $0.id == model.draft.deviceID })?.name
                ?? language.text("采集卡", "Capture Card")
            let formatSummary = model.selectedFormat?.title.localized(in: language) ?? ""
            return (
                "gamecontroller.fill",
                deviceName,
                formatSummary.isEmpty
                    ? language.text("在右侧选择采集格式后即可开始。", "Choose a capture format in the inspector to begin.")
                    : formatSummary,
                model.canStart ? language.text("开始游玩", "Start Session") : nil
            )
        }
    }

    var body: some View {
        let panelShape = RoundedRectangle(
            cornerRadius: model.previewOnly ? 0 : MetalPreviewView.windowedCornerRadius, style: .circular)
        ZStack {
            if !unobstructedFullscreen {
                panelShape.fill(Color(red: 0.02, green: 0.022, blue: 0.03))
            }
            // Keep the preview's corner clipping on the native Metal layer.
            MetalPreviewSurface(
                mailbox: model.mailbox, active: model.active,
                outputFrameDuration: model.outputFrameDuration,
                presentationMode: (model.applied ?? model.draft).presentationMode,
                prefersLateSelection: PreviewDisplayTiming.prefersLateSelection(
                    for: model.applied?.interpolation, inputSize: model.inputSize),
                immersive: model.immersive,
                roundedCorners: !model.previewOnly,
                hdr10Active: model.effectiveHDR10Active,
                hdrDisplayStyle: model.draft.hdrDisplayStyle,
                onPointerMove: { nearTopChrome, revealsChrome in
                    if revealsChrome {
                        model.revealFullscreenControls(pointerNearTopChrome: nearTopChrome)
                    } else {
                        model.noteFullscreenPointerMicroMove()
                    }
                },
                onDisplayIDChange: { model.setPreviewDisplayID($0) },
                onDisplayEDRHeadroomChange: { model.setDisplayEDRHeadroom($0) }
            )
            .allowsHitTesting(false).accessibilityHidden(true)

            if model.originalComparison && model.active && model.hasOutput {
                Rectangle().fill(.white.opacity(0.75)).frame(width: 1)
                    .allowsHitTesting(false).accessibilityHidden(true)
                VStack {
                    Spacer()
                    HStack(spacing: 0) {
                        comparisonLabel(language.text("原画", "Original"))
                        comparisonLabel(language.text("处理后", "Processed"))
                    }.padding(.bottom, 16)
                }.allowsHitTesting(false)
            }

            if !model.active || !model.hasOutput {
                idleBackdrop(in: panelShape)
            } else if model.waitingForInput {
                ZStack {
                    panelShape.fill(Color.black.opacity(0.45))
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                            .tint(colorScheme.workspaceAccent)
                        Text(language.text("正在等待 HDMI 信号…", "Waiting for HDMI Signal…"))
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .allowsHitTesting(false)
            } else if model.waitingForPresentation {
                ZStack {
                    panelShape.fill(Color.black.opacity(0.35))
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                            .tint(colorScheme.workspaceAccent)
                        Text(language.text("已收到画面，正在等待显示呈现…", "Video received, waiting for display presentation…"))
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .allowsHitTesting(false)
            }
        }
        .overlay {
            if !model.previewOnly {
                panelShape
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onTapGesture(count: 2) {
            if model.immersive { model.toggleFullScreen() } else { model.togglePreviewExpansion() }
        }
        .overlay(alignment: .top) {
            if model.previewOnly {
                if let error = model.errorMessage {
                    fullscreenErrorBanner(
                        error.localized(in: language),
                        settingsPane: model.permissionErrorPane)
                }
            } else if let message = model.errorMessage {
                let settingsPane = model.permissionErrorPane
                windowedFloatingBanner(
                    text: message.localized(in: language),
                    icon: "exclamationmark.triangle.fill",
                    actionTitle: settingsPane != nil
                        ? language.text("打开系统设置", "Open System Settings") : nil,
                    action: settingsPane.map { pane in { model.openPrivacySettings(for: pane) } },
                    dismiss: { model.errorMessage = nil })
            } else if let warning = model.signalWarning {
                windowedFloatingBanner(
                    text: warning.localized(in: language),
                    icon: "antenna.radiowaves.left.and.right.slash",
                    actionTitle: model.isColorModeMismatchWarning
                        ? language.text("切换为自动", "Switch to Auto") : nil,
                    action: model.isColorModeMismatchWarning ? { model.switchColorModeToAutomatic() } : nil,
                    dismiss: nil)
            } else if let update = model.visibleAvailableUpdate {
                windowedUpdateBanner(for: update)
            }
        }
        .overlay(alignment: .topLeading) {
            if model.immersive && model.active && model.fullscreenHUDVisible && !showsFullscreenOverlays {
                fullscreenHUDBadge
            } else if showsFullscreenOverlays || showsExpandedOverlays {
                fullscreenStatusPill
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if showsFullscreenOverlays || showsExpandedOverlays {
                fullscreenActionButtons
            }
        }
        .onDisappear { model.hideFullscreenControls() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(language.text("视频预览", "Video Preview"))
    }

    private func idleBackdrop(in shape: RoundedRectangle) -> some View {
        ZStack {
            shape.fill(
                LinearGradient(
                    colors: colorScheme == .light
                        ? [Color(red: 0.99, green: 0.995, blue: 1), Color(red: 0.93, green: 0.96, blue: 0.98)]
                        : [Color(red: 0.04, green: 0.048, blue: 0.065), Color(red: 0.022, green: 0.025, blue: 0.035)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
            shape.fill(
                RadialGradient(
                    colors: [colorScheme.workspaceAccent.opacity(0.09), Color.clear],
                    center: .center,
                    startRadius: 10,
                    endRadius: 240
                ))
            VStack(spacing: 16) {
                if model.active {
                    ProgressView()
                        .controlSize(.large)
                        .tint(colorScheme.workspaceAccent)
                    Text(
                        model.waitingForInput
                            ? language.text("正在等待 HDMI 信号…", "Waiting for HDMI Signal…")
                            : language.text("正在启动画面…", "Starting Preview…")
                    )
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.primary)
                } else {
                    let info = idleCopy
                    ZStack {
                        Circle()
                            .fill(colorScheme.workspaceAccent.opacity(0.12))
                            .frame(width: 72, height: 72)
                            .overlay(Circle().strokeBorder(colorScheme.workspaceAccent.opacity(0.28), lineWidth: 1))
                        Image(systemName: info.icon)
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(colorScheme.workspaceAccent)
                    }
                    VStack(spacing: 6) {
                        Text(info.title)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(info.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                    if let action = info.actionLabel {
                        let actionIcon = model.draft.source == .window && !model.canStart ? "macwindow" : "play.fill"
                        let actionForeground: Color = colorScheme == .light ? .white : .black
                        Button {
                            if model.draft.source == .window && !model.canStart {
                                model.chooseWindow()
                            } else {
                                model.start()
                            }
                        } label: {
                            Label(action, systemImage: actionIcon)
                                .font(.callout.weight(.semibold))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(colorScheme.workspaceAccent)
                        .foregroundStyle(appearsActive ? actionForeground : Color.primary)
                        .controlSize(.large)
                        .padding(.top, 4)
                    } else if model.draft.source == .captureCard && model.devices.isEmpty {
                        Button {
                            Task { await model.refreshDevices() }
                        } label: {
                            Label(language.text("重新扫描设备", "Scan Again"), systemImage: "arrow.clockwise")
                                .font(.callout.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .padding(.top, 4)
                    }
                }
            }
            .padding(28)
        }
    }

    private var fullscreenHUDBadge: some View {
        FullscreenHUDBadgeView(
            telemetry: model.telemetry,
            settings: model.applied ?? model.draft,
            language: language)
    }

    private func windowedFloatingBanner(
        text: String, icon: String, actionTitle: String? = nil, action: (() -> Void)? = nil,
        dismiss: (() -> Void)?
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(colorScheme.workspaceWarning)
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .textSelection(.enabled)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(colorScheme.workspaceAccent)
                    .controlSize(.small)
            }
            if let dismiss {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(language.text("关闭提示", "Dismiss Banner"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(colorScheme.workspaceWarning.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .padding(.top, 14)
        .padding(.horizontal, 20)
    }

    private func windowedUpdateBanner(for update: AvailableReleaseUpdate) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(colorScheme.workspaceSuccess)
            Text(
                language.text(
                    "发现新版本 \(update.tagName)（当前 \(model.appVersion.displayLabel)）",
                    "Update available: \(update.tagName) (current \(model.appVersion.displayLabel))"
                )
            )
            .font(.callout.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            Button(language.text("前往下载", "Download")) {
                model.openUpdateDownloadPage()
            }
            .buttonStyle(.borderedProminent)
            .tint(colorScheme.workspaceSuccess)
            .controlSize(.small)
            Button {
                model.dismissAvailableUpdate()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(language.text("忽略此版本提示", "Dismiss Update"))
            .help(language.text("忽略此版本提示", "Dismiss this update"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(colorScheme.workspaceSuccess.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
        .padding(.top, 14)
        .padding(.horizontal, 20)
    }

    private func fullscreenErrorBanner(_ text: String, settingsPane: PrivacySettingsPane?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.callout)
                .foregroundStyle(.white)
                .lineLimit(2)
            if let settingsPane {
                Button(language.text("打开系统设置", "Open System Settings")) {
                    model.openPrivacySettings(for: settingsPane)
                }
                .buttonStyle(.borderedProminent)
                .tint(.mint)
                .controlSize(.small)
            }
            Button {
                model.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(language.text("关闭错误提示", "Dismiss Error"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.black.opacity(0.72), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.55), lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .padding(.top, 54)
        .padding(.horizontal, 20)
    }

    private var fullscreenStatusPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(
                    model.signalWarning != nil || model.waitingForInput
                        ? .orange : (model.state == .running ? .mint : .gray)
                )
                .frame(width: 6, height: 6)
            Text(
                model.signalWarning?.localized(in: language)
                    ?? (model.waitingForInput
                        ? language.text("等待 HDMI 信号", "Waiting for HDMI Signal")
                        : (model.effectiveHDR10Active
                            ? (model.displaySupportsActiveEDR
                                ? language.text("HDR10 实时预览", "Live HDR10")
                                : language.text("HDR10 → SDR 映射中", "HDR10 → SDR Tone-Mapping"))
                            : language.text("实时预览", "Live Preview")))
            )
            if model.originalComparison {
                Text(language.text("· 左原画 / 右处理", "· Original / Processed")).foregroundStyle(.mint)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.black.opacity(0.45), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .padding(14)
    }

    private var fullscreenActionButtons: some View {
        HStack(spacing: 8) {
            if model.active, model.applied?.source == .captureCard, model.applied?.audioEnabled == true {
                Button {
                    model.toggleAudioMute()
                } label: {
                    Label(
                        model.audioControls.muted ? language.text("取消静音", "Unmute") : language.text("静音", "Mute"),
                        systemImage: model.audioControls.muted ? "speaker.slash.fill" : "speaker.wave.2.fill"
                    )
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.black.opacity(0.65), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            Button {
                if model.immersive { model.toggleFullScreen() } else { model.togglePreviewExpansion() }
            } label: {
                Label(
                    model.immersive
                        ? language.text("退出全屏", "Exit Fullscreen")
                        : language.text("恢复工作区", "Restore Workspace"),
                    systemImage: "arrow.down.right.and.arrow.up.left"
                )
                .font(.callout.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.black.opacity(0.65), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .environment(\.colorScheme, .dark)
        .onHover { hovering in
            model.setFullscreenChromeHovering(hovering)
        }
        .onDisappear {
            model.setFullscreenChromeHovering(false)
        }
        .padding(14)
    }

    private func comparisonLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.black.opacity(0.65), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.15), lineWidth: 1))
            .environment(\.colorScheme, .dark)
            .frame(maxWidth: .infinity)
    }
}

extension ColorScheme {
    var workspaceAccent: Color {
        self == .light ? Color(red: 0.01, green: 0.4, blue: 0.34) : .mint
    }

    /// High-contrast warning tint meeting W3C WCAG 2.1 AA (>= 4.5:1) on light studio surfaces.
    var workspaceWarning: Color {
        self == .light ? Color(red: 0.65, green: 0.31, blue: 0.0) : .orange
    }

    /// High-contrast green positive/update tint meeting W3C WCAG 2.1 AA (>= 4.5:1) on light and dark studio surfaces.
    var workspaceSuccess: Color {
        self == .light ? Color(red: 0.08, green: 0.45, blue: 0.18) : .green
    }
}

private struct PreviewBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct WindowHostAccessor: NSViewRepresentable {
    let onResolve: @MainActor (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        Task { @MainActor in onResolve(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        Task { @MainActor in onResolve(nsView.window) }
    }
}
