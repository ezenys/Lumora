import AppKit
import Darwin
import SwiftUI

@main
enum PlayGlideLauncher {
    @MainActor
    static func main() {
        let identifier = Bundle.main.bundleIdentifier ?? "com.eliosxie.PlayGlide"
        let lockURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(identifier).lock")
        let descriptor = lockURL.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600) } ?? -1
        }
        guard descriptor >= 0 else {
            perror("PlayGlide: could not open the instance lock")
            return
        }
        // Keep the lock file in place. The OS releases the lock when the process exits.
        defer { close(descriptor) }
        let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first {
            $0.processIdentifier != getpid() && $0.isFinishedLaunching && !$0.isTerminated
        }
        // Launch Services covers normal app launches. The lock also covers direct executable launches.
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK {
                runningApp?.activate(options: [.activateAllWindows])
            } else {
                perror("PlayGlide: could not acquire the instance lock")
            }
            return
        }
        if let runningApp, runningApp.activate(options: [.activateAllWindows]) || !runningApp.isTerminated {
            return
        }
        PlayGlideApp.main()
    }
}

struct PlayGlideApp: App {
    @State private var workspace = WorkspaceModel(defaults: .standard)
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.system
    @AppStorage("com.eliosxie.PlayGlide.lightAppearance") private var usesLightAppearance = false

    @MainActor
    static func refreshDisplayTarget() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let scale = screen.backingScaleFactor
        DisplayTarget.update(
            width: Int((screen.frame.width * scale).rounded()), height: Int((screen.frame.height * scale).rounded()))
    }

    var body: some Scene {
        let interfaceLanguage = language.resolved
        Window("Lumora", id: "workspace") {
            WorkspaceView(
                model: workspace, language: interfaceLanguage, languageSelection: $language,
                usesLightAppearance: $usesLightAppearance
            )
            .environment(\.locale, language.locale)
            .preferredColorScheme(usesLightAppearance ? .light : .dark)
            .frame(minWidth: 1000, minHeight: 680)
            .task {
                Self.refreshDisplayTarget()
                SystemDisplayHDRController.shared.restoreOrphanedManagedDisplays()
                await workspace.checkForUpdatesIfDue()
                #if PLAYGLIDE_DEVELOPMENT
                    if ProcessInfo.processInfo.arguments.contains("--demo-autostart") {
                        workspace.draft.source = .testPattern
                        workspace.start()
                    }
                #endif
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            ) { _ in
                Self.refreshDisplayTarget()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await workspace.checkForUpdatesIfDue() }
            }
        }
        .defaultSize(width: 1360, height: 860)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(interfaceLanguage.text("检查更新…", "Check for Updates…")) {
                    Task { await workspace.checkForUpdatesManually() }
                }
                .disabled(workspace.updateStatus == .checking)
            }
            CommandGroup(replacing: .appSettings) {
                Button("Настройки (панель)") {
                    workspace.toggleSettingsPanel()
                }
                .keyboardShortcut(",", modifiers: [.command])
            }
            CommandMenu("Options") {
                LumoraOptionsMenu(workspace: workspace)
            }
            CommandMenu("Language / 语言") {
                Picker("Language / 语言", selection: $language) {
                    ForEach(AppLanguage.allCases, id: \.self) { option in
                        Text(option.optionName).tag(option)
                    }
                }
                .pickerStyle(.inline)
            }
            CommandGroup(after: .toolbar) {
                Button(
                    workspace.active
                        ? interfaceLanguage.text("停止会话", "Stop Session")
                        : interfaceLanguage.text("开始会话", "Start Session")
                ) {
                    if workspace.active { workspace.stop() } else { workspace.start() }
                }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(workspace.state == .stopping || (!workspace.active && !workspace.canStart))
                Button("Показать / скрыть панель настроек") {
                    workspace.toggleSettingsPanel()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                Button(
                    workspace.previewExpanded
                        ? interfaceLanguage.text("恢复工作区", "Restore Workspace")
                        : interfaceLanguage.text("画面窗口内最大化", "Expand Preview")
                ) {
                    workspace.togglePreviewExpansion()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(workspace.immersive)
                Button(
                    workspace.originalComparison
                        ? interfaceLanguage.text("关闭原画分屏对照", "Hide Original Comparison")
                        : interfaceLanguage.text("左右分屏对照原画", "Compare Original & Processed")
                ) {
                    workspace.originalComparison.toggle()
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(!workspace.active || !workspace.hasOutput)
                Button(
                    workspace.fullscreenHUDVisible
                        ? interfaceLanguage.text("隐藏全屏帧率角标", "Hide Fullscreen FPS Badge")
                        : interfaceLanguage.text("显示全屏帧率角标", "Show Fullscreen FPS Badge")
                ) {
                    workspace.toggleFullscreenHUD()
                }
                .keyboardShortcut("s", modifiers: [.command, .option])
                Button(
                    workspace.audioControls.muted
                        ? interfaceLanguage.text("取消静音", "Unmute Capture Audio")
                        : interfaceLanguage.text("静音采集卡音频", "Mute Capture Audio")
                ) {
                    workspace.toggleAudioMute()
                }
                .keyboardShortcut("m", modifiers: [.command, .option])
                .disabled(!workspace.draft.audioEnabled && workspace.applied?.audioEnabled != true)
                if BuildFeatures.developerUI {
                    Divider()
                    Button(interfaceLanguage.text("开发者性能诊断", "Developer Diagnostics")) {
                        workspace.diagnosticsPresented = true
                    }
                }
            }
        }
    }
}


/// Lumora: Console Link-style "Options" menu in the menu bar, reachable in fullscreen too.
struct LumoraOptionsMenu: View {
    @Bindable var workspace: WorkspaceModel

    private var enhance: EnhanceModel { EnhanceModel.shared }

    private func enhanceBinding<T>(_ keyPath: WritableKeyPath<EnhanceParams, T>) -> Binding<T> {
        Binding(
            get: { EnhanceModel.shared.params[keyPath: keyPath] },
            set: { EnhanceModel.shared.params[keyPath: keyPath] = $0 })
    }

    private var superSamplingLevel: Binding<Int> {
        Binding(
            get: {
                let p = EnhanceModel.shared.params
                return EnhanceParams.superSamplingPresets.firstIndex {
                    abs($0.0 - p.sharpen) < 0.001 && abs($0.1 - p.antiAlias) < 0.001
                } ?? -1
            },
            set: { EnhanceModel.shared.applySuperSamplingPreset($0) })
    }

    private var hdrBoostLevel: Binding<Int> {
        Binding(
            get: { Int((EnhanceModel.shared.params.hdrBoost * 4).rounded()) },
            set: { EnhanceModel.shared.params.hdrBoost = Double($0) / 4 })
    }

    private var stabilizeLevel: Binding<Int> {
        Binding(
            get: { Int((EnhanceModel.shared.params.fgStabilize * 4).rounded()) },
            set: { EnhanceModel.shared.params.fgStabilize = Double($0) / 4 })
    }

    var body: some View {
        Picker("Генерация кадров", selection: $workspace.lumoraFrameGeneration) {
            ForEach(LumoraFrameGeneration.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        Picker("Стабилизация генерации (меньше шума)", selection: stabilizeLevel) {
            Text("Выкл").tag(0)
            Text("25%").tag(1)
            Text("50%").tag(2)
            Text("75%").tag(3)
            Text("100%").tag(4)
        }
        Picker(
            "Апскейл",
            selection: Binding(
                get: { workspace.draft.upscaling },
                set: {
                    var next = workspace.draft
                    next.upscaling = $0
                    if $0 != .off, workspace.availableUpscalingTargets.contains(.display) {
                        next.outputPreset = .display
                    }
                    workspace.draft = next
                })
        ) {
            Text("Выкл").tag(UpscalingStrategy.off)
            Text("MetalFX").tag(UpscalingStrategy.metalFXSpatial)
        }
        .disabled(workspace.availableUpscalingTargets.isEmpty)
        Divider()
        Toggle("Улучшение картинки", isOn: enhanceBinding(\.enabled))
        Picker("Супердискретизация", selection: superSamplingLevel) {
            Text("Выкл").tag(0)
            Text("Низкая").tag(1)
            Text("Средняя").tag(2)
            Text("Высокая").tag(3)
            Text("Ультра").tag(4)
        }
        Picker("Расширение яркости (HDR)", selection: hdrBoostLevel) {
            Text("Выкл").tag(0)
            Text("25%").tag(1)
            Text("50%").tag(2)
            Text("75%").tag(3)
            Text("100%").tag(4)
        }
        Picker("Цветовое пространство", selection: enhanceBinding(\.colorSpace)) {
            Text("Стандарт (sRGB)").tag(EnhanceColorSpace.standard)
            Text("Display P3").tag(EnhanceColorSpace.displayP3)
            Text("Adobe RGB").tag(EnhanceColorSpace.adobeRGB)
            Text("Яркий (Vivid)").tag(EnhanceColorSpace.vivid)
        }
        Picker("Диапазон (Limited / Full)", selection: enhanceBinding(\.levels)) {
            Text("Авто").tag(EnhanceLevels.auto)
            Text("Расширить (блёклая картинка)").tag(EnhanceLevels.expand)
            Text("Сжать (провалы в тенях)").tag(EnhanceLevels.compress)
        }
        Divider()
        Button("Панель настроек и цветокоррекция") {
            workspace.toggleSettingsPanel()
        }
    }
}
