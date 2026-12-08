import AVFoundation
import AudioToolbox
import CoreAudio
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import os

actor CaptureCatalog {
    /// Non-capture audio transports that must never be auto-matched as a capture card's companion audio.
    private static let nonExternalAudioTransports: Set<UInt32> = [
        kAudioDeviceTransportTypeBuiltIn,
        kAudioDeviceTransportTypeVirtual,
        kAudioDeviceTransportTypeAggregate,
        kAudioDeviceTransportTypeAutoAggregate,
        kAudioDeviceTransportTypeBluetooth,
        kAudioDeviceTransportTypeBluetoothLE,
        kAudioDeviceTransportTypeAirPlay,
        0x6363_7764,  // 'ccwd' Continuity Camera wireless audio
    ]

    static func isExternalCaptureAudio(transportType: Int32, uniqueID: String) -> Bool {
        guard uniqueID != "BuiltInMicrophoneDevice" else { return false }
        let transport = UInt32(bitPattern: transportType)
        return !nonExternalAudioTransports.contains(transport)
    }

    func audioDevices() -> [CaptureAudioDeviceDescriptor] {
        Self.availableAudioDevices().map {
            CaptureAudioDeviceDescriptor(
                id: $0.uniqueID, name: $0.localizedName,
                isExternal: Self.isExternalCaptureAudio(transportType: $0.transportType, uniqueID: $0.uniqueID),
                manufacturer: $0.manufacturer)
        }
    }

    func audioOutputDevices() -> [AudioOutputDeviceDescriptor] {
        Self.availableAudioOutputDevices()
    }

    static func availableAudioOutputDevices() -> [AudioOutputDeviceDescriptor] {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var defaultID = AudioObjectID(kAudioObjectUnknown)
        var defaultSize = UInt32(MemoryLayout<AudioObjectID>.size)
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(systemObject, &defaultAddress, 0, nil, &defaultSize, &defaultID)

        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &devicesAddress, 0, nil, &byteSize) == noErr,
            byteSize > 0
        else { return [] }
        let count = Int(byteSize) / MemoryLayout<AudioObjectID>.stride
        var ids = Array(repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        let status = ids.withUnsafeMutableBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(systemObject, &devicesAddress, 0, nil, &byteSize, base)
        }
        guard status == noErr else { return [] }

        var descriptors: [AudioOutputDeviceDescriptor] = []
        for deviceID in ids where outputChannelCount(deviceID: deviceID) > 0 {
            guard let uid = coreAudioString(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID),
                !uid.isEmpty
            else { continue }
            let name = coreAudioString(objectID: deviceID, selector: kAudioObjectPropertyName) ?? uid
            descriptors.append(AudioOutputDeviceDescriptor(id: uid, name: name, isDefault: deviceID == defaultID))
        }
        return descriptors.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private static func outputChannelCount(deviceID: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &byteSize) == noErr,
            byteSize >= UInt32(MemoryLayout<AudioBufferList>.size)
        else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(byteSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &byteSize, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func coreAudioString(objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let cfString = value?.takeRetainedValue() else { return nil }
        return cfString as String
    }

    private static func coreAudioUInt32(
        objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    /// Resolves the physical CoreAudio output device identity and combined hardware + stream + safety + I/O buffer
    /// latency. Always call outside real-time audio locks.
    static func resolveAudioOutputIdentity(uniqueID: String?) -> AudioOutputDeviceIdentity? {
        let deviceID: AudioObjectID
        if let uniqueID, !uniqueID.isEmpty {
            var resolved = AudioObjectID(kAudioObjectUnknown)
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var cfUID: CFString = uniqueID as CFString
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = withUnsafeMutablePointer(to: &cfUID) { uidPointer in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject), &address,
                    UInt32(MemoryLayout<CFString>.size), uidPointer, &size, &resolved)
            }
            guard status == noErr, resolved != AudioObjectID(kAudioObjectUnknown) else { return nil }
            deviceID = resolved
        } else {
            var defaultID = AudioObjectID(kAudioObjectUnknown)
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            guard
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &defaultID) == noErr,
                defaultID != AudioObjectID(kAudioObjectUnknown)
            else { return nil }
            deviceID = defaultID
        }
        let resolvedUID = coreAudioString(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID) ?? uniqueID ?? ""
        var sampleRateAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var sampleRate: Double = 0
        var sampleRateSize = UInt32(MemoryLayout<Double>.size)
        guard
            AudioObjectGetPropertyData(deviceID, &sampleRateAddress, 0, nil, &sampleRateSize, &sampleRate) == noErr,
            sampleRate.isFinite, sampleRate >= 8_000
        else { return nil }

        let scope = kAudioDevicePropertyScopeOutput
        let deviceLatency =
            coreAudioUInt32(objectID: deviceID, selector: kAudioDevicePropertyLatency, scope: scope) ?? 0
        let safetyOffset =
            coreAudioUInt32(objectID: deviceID, selector: kAudioDevicePropertySafetyOffset, scope: scope) ?? 0
        let bufferFrames =
            coreAudioUInt32(objectID: deviceID, selector: kAudioDevicePropertyBufferFrameSize, scope: scope) ?? 0

        var streamLatency: UInt32 = 0
        var streamsAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var streamsSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(deviceID, &streamsAddress, 0, nil, &streamsSize) == noErr,
            streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size)
        {
            var streams = [AudioStreamID](repeating: 0, count: Int(streamsSize) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(deviceID, &streamsAddress, 0, nil, &streamsSize, &streams) == noErr,
                let first = streams.first
            {
                streamLatency =
                    coreAudioUInt32(
                        objectID: first, selector: kAudioStreamPropertyLatency, scope: kAudioObjectPropertyScopeGlobal)
                    ?? 0
            }
        }
        let clampedLatency = Self.combinedLatencySeconds(
            device: deviceLatency, stream: streamLatency,
            safetyOffset: safetyOffset, bufferFrames: bufferFrames, sampleRate: sampleRate)
        return AudioOutputDeviceIdentity(
            deviceID: deviceID,
            uniqueID: resolvedUID,
            nominalSampleRate: sampleRate,
            bufferFrameSize: bufferFrames,
            outputLatencySeconds: clampedLatency)
    }

    /// Computes combined CoreAudio output latency in seconds using 64-bit integer summation
    /// so buggy drivers reporting `UInt32.max` for any latency component cannot trap on overflow.
    static func combinedLatencySeconds(
        device: UInt32, stream: UInt32, safetyOffset: UInt32, bufferFrames: UInt32, sampleRate: Double
    ) -> Double {
        guard sampleRate.isFinite, sampleRate >= 8_000 else { return 0 }
        let totalFrames = UInt64(device) + UInt64(stream) + UInt64(safetyOffset) + UInt64(bufferFrames)
        let totalSeconds = Double(totalFrames) / sampleRate
        return totalSeconds.isFinite ? min(0.25, max(0, totalSeconds)) : 0
    }

    /// Queries the active CoreAudio output device's combined hardware + stream + safety + I/O buffer latency.
    static func audioOutputLatencySeconds(uniqueID: String?) -> Double {
        resolveAudioOutputIdentity(uniqueID: uniqueID)?.outputLatencySeconds ?? 0
    }

    static func availableAudioDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
        ).devices
    }

    static let frameRateMatchTolerance = 0.002

    /// Expose uncompressed 120 Hz UVC capture modes (e.g. 1440p120 / 1080p120 on Elgato 4K X) and unlock
    /// high-refresh 60→120 (2×) and 40→120 (3×) interpolation pipelines (`PLAYGLIDE_ALLOW_120HZ_CAPTURE=0` opts out).
    static let allow120HzCaptureEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_ALLOW_120HZ_CAPTURE"] != "0"

    static func maximumFrameRate(allow120Hz: Bool = CaptureCatalog.allow120HzCaptureEnabled) -> Double {
        allow120Hz ? 120.1 : 60.01
    }

    static func supports(
        duration: CMTime, in ranges: [(minFPS: Double, maxFPS: Double, minDuration: CMTime, maxDuration: CMTime)],
        allow120Hz: Bool = CaptureCatalog.allow120HzCaptureEnabled
    ) -> Bool {
        guard duration.isNumeric, duration.seconds > 0 else { return false }
        let fps = 1 / duration.seconds
        guard fps.isFinite, fps > 0, fps <= maximumFrameRate(allow120Hz: allow120Hz) else { return false }
        return ranges.contains { range in
            (range.minDuration.isNumeric && range.maxDuration.isNumeric
                && CMTimeCompare(duration, range.minDuration) >= 0 && CMTimeCompare(duration, range.maxDuration) <= 0)
                || (fps >= range.minFPS - frameRateMatchTolerance && fps <= range.maxFPS + frameRateMatchTolerance)
        }
    }

    func devices(allow120Hz: Bool = CaptureCatalog.allow120HzCaptureEnabled) -> [CaptureDeviceDescriptor] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
            .devices.map { device in
                var choices: [CaptureFormatDescriptor] = []
                for (index, format) in device.formats.enumerated() {
                    let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                    guard dimensions.width > 0, dimensions.height > 0,
                        dimensions.width <= 3840, dimensions.height <= 2160
                    else { continue }
                    let size = VideoSize(width: Int(dimensions.width), height: Int(dimensions.height))
                    let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                    let formatAllow120Hz = allow120Hz && !CaptureFormatDescriptor.isCompressed(subtype: subtype)
                    let maxFPS = Self.maximumFrameRate(allow120Hz: formatAllow120Hz)
                    let ranges = format.videoSupportedFrameRateRanges.map {
                        (
                            minFPS: $0.minFrameRate, maxFPS: $0.maxFrameRate,
                            minDuration: $0.minFrameDuration, maxDuration: $0.maxFrameDuration
                        )
                    }
                    // Prefer the driver's exact discrete durations before standard candidates for continuous ranges.
                    var durations: [CMTime] = []
                    for range in format.videoSupportedFrameRateRanges where range.maxFrameRate <= maxFPS {
                        durations.append(range.minFrameDuration)
                    }
                    durations.append(contentsOf: [
                        CMTime(value: 1, timescale: 30), CMTime(value: 1, timescale: 60),
                        CMTime(value: 1001, timescale: 30000), CMTime(value: 1001, timescale: 60000),
                    ])
                    if formatAllow120Hz {
                        durations.append(contentsOf: [
                            CMTime(value: 1, timescale: 120), CMTime(value: 1001, timescale: 120000),
                        ])
                    }
                    for duration in durations {
                        guard Self.supports(duration: duration, in: ranges, allow120Hz: formatAllow120Hz) else {
                            continue
                        }
                        let id = "\(index):\(duration.value):\(duration.timescale)"
                        if !choices.contains(where: {
                            $0.index == index && abs($0.duration.seconds - duration.seconds) < 0.000001
                        }) {
                            choices.append(
                                CaptureFormatDescriptor(
                                    id: id, index: index, size: size, subtype: subtype, duration: duration))
                        }
                    }
                }
                return CaptureDeviceDescriptor(
                    id: device.uniqueID, name: device.localizedName, formats: choices,
                    hasBuiltInAudio: device.hasMediaType(.audio))
            }
    }
}

actor AVFoundationCaptureSource: VideoCaptureSource {
    /// Four-slot bounded ingress absorbs a 2-to-3 frame UVC micro-burst (0.02–1.1 ms apart under 4K HDR)
    /// or a single ~16.8 ms processing overlap without overwriting newly arrived frames, while keeping
    /// backpressure strictly bounded.
    static let streamBufferCapacity = 4

    /// Execute blocking `AVCaptureSession.startRunning()`/`stopRunning()` (`AVCaptureSession.h:586`) on a
    /// dedicated serial queue off the capture actor so the watchdog and `stop()` stay responsive during slow
    /// UVC driver handshakes (`PLAYGLIDE_OFF_ACTOR_SESSION_CONTROL=0` reverts to legacy in-actor execution).
    static let offActorSessionControlEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_OFF_ACTOR_SESSION_CONTROL"] != "0"

    /// Perform at most one automatic format-preserving UVC stream re-handshake when a fresh capture session
    /// outputs only uniform black frames across its initial startup window (`PLAYGLIDE_COLD_BLACK_RECOVERY=0` opts out).
    static let coldBlackRecoveryEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_COLD_BLACK_RECOVERY"] != "0"

    private static let lifecycleLogger = Logger(subsystem: "com.eliosxie.PlayGlide", category: "CaptureLifecycle")

    static func prefersSRGBActiveColorSpace(for colorMode: InputColorMode) -> Bool {
        colorMode == .sdrRec709
    }

    private let deviceID: String
    private let format: CaptureFormatDescriptor
    private let mailbox: FrameMailbox
    private let generation: UUID
    private let audioEnabled: Bool
    private let audioDeviceID: String
    private let colorMode: InputColorMode
    private let executorQueue = DispatchSerialQueue(label: "com.eliosxie.PlayGlide.capture.actor", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }
    /// Dedicated serial queue for blocking `AVCaptureSession` start/stop/teardown calls (`AVCaptureSession.h:586`)
    /// so the capture actor remains responsive to watchdog checks and user cancellation while UVC drivers hand-shake.
    private let sessionQueue = DispatchQueue(label: "com.eliosxie.PlayGlide.capture.session", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.eliosxie.PlayGlide.capture.samples", qos: .userInteractive)
    private var delegate: CaptureDelegate?
    private let audioQueue = DispatchQueue(label: "com.eliosxie.PlayGlide.capture.audio", qos: .userInteractive)
    private var audioDelegate: CaptureAudioDelegate?
    private var audioMonitor: CaptureAudioMonitor?
    private var activeDevice: AVCaptureDevice?
    private var selectedDeviceFormat: AVCaptureDevice.Format?
    private var observedDeviceIDs: Set<String> = []
    private var recoveryPolicy = CaptureSessionRecoveryPolicy()
    private var recoveryTask: Task<Void, Never>?
    private var coldBlackRecoveryTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var lastFrameReceivedAt: Double = 0
    private var lastWatchdogRecoveryAt: Double = -Double.infinity
    private var sessionStartingSince: Double?
    private var sessionRestartInFlight = false
    private var coldBlackRecoveryAttempted = false
    private let coldBlackRecoveryEnabled: Bool
    private var needsRecoveryPolicyReset = false
    private var stopRequested = false
    private var continuation: AsyncThrowingStream<VideoFrame, Error>.Continuation?
    private var observations: [any NSObjectProtocol] = []

    private static let startupStallWarning = AppText(
        "采集设备启动缓慢，正在等待驱动响应…",
        "Capture device startup is slow; waiting for driver response…")

    init(
        deviceID: String, format: CaptureFormatDescriptor, mailbox: FrameMailbox, generation: UUID,
        audioEnabled: Bool = false, audioDeviceID: String = "", colorMode: InputColorMode = .sdrRec709,
        coldBlackRecoveryEnabled: Bool = AVFoundationCaptureSource.coldBlackRecoveryEnabled
    ) {
        self.deviceID = deviceID
        self.format = format
        self.mailbox = mailbox
        self.generation = generation
        self.audioEnabled = audioEnabled
        self.audioDeviceID = audioDeviceID
        self.colorMode = colorMode
        self.coldBlackRecoveryEnabled = coldBlackRecoveryEnabled
    }

    func start() async throws -> AsyncThrowingStream<VideoFrame, Error> {
        guard continuation == nil, !stopRequested else {
            throw PipelineError(AppText("采集已经启动或已停止", "Capture has already started or stopped."))
        }
        let authStarted = mediaHostTime()
        let authorized: Bool
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: authorized = true
        case .notDetermined: authorized = await AVCaptureDevice.requestAccess(for: .video)
        default: authorized = false
        }
        let authSeconds = max(0, mediaHostTime() - authStarted)
        mailbox.mutate(generation) { $0.videoAuthSeconds = authSeconds }
        guard authorized else {
            throw PipelineError(
                AppText(
                    "相机权限未允许；请在系统设置 → 隐私与安全性 → 相机中允许 Lumora",
                    "Allow Lumora to use the camera in System Settings → Privacy & Security → Camera."))
        }
        try Task.checkCancellation()
        guard !stopRequested else { throw CancellationError() }
        guard
            let device = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.external], mediaType: .video,
                position: .unspecified
            ).devices.first(where: { $0.uniqueID == deviceID })
        else {
            throw PipelineError(
                AppText("所选外接视频设备已断开，请刷新设备列表", "The selected video device disconnected. Refresh the device list."))
        }
        guard !device.isInUseByAnotherApplication else {
            throw PipelineError(AppText("采集设备正被其他应用占用", "Another app is using the capture device."))
        }
        guard device.formats.indices.contains(format.index) else {
            throw PipelineError(
                AppText("设备格式已变化，请刷新并重新选择", "The device formats changed. Refresh and select a format again."))
        }
        let selected = device.formats[format.index]
        let dimensions = CMVideoFormatDescriptionGetDimensions(selected.formatDescription)
        guard Int(dimensions.width) == format.size.width, Int(dimensions.height) == format.size.height,
            CMFormatDescriptionGetMediaSubType(selected.formatDescription) == format.subtype
        else {
            throw PipelineError(
                AppText("所选格式与设备当前能力不一致，请刷新格式", "The selected format is unavailable. Refresh the format list."))
        }
        let ranges = selected.videoSupportedFrameRateRanges.map {
            (
                minFPS: $0.minFrameRate, maxFPS: $0.maxFrameRate,
                minDuration: $0.minFrameDuration, maxDuration: $0.maxFrameDuration
            )
        }
        let formatAllow120Hz = CaptureCatalog.allow120HzCaptureEnabled && !format.isCompressed
        guard CaptureCatalog.supports(duration: format.duration, in: ranges, allow120Hz: formatAllow120Hz)
        else { throw PipelineError(AppText("设备不支持所选帧时长", "The device does not support the selected frame duration.")) }
        var selectedAudioDevice: AVCaptureDevice?
        if audioEnabled {
            let audioDevice: AVCaptureDevice
            if audioDeviceID.isEmpty || audioDeviceID == deviceID {
                guard device.hasMediaType(.audio) else {
                    throw PipelineError(
                        AppText(
                            "所选视频设备没有音频端口；请在音频输入中选择采集卡对应的 HDMI 音频设备",
                            "The selected video device has no audio port. Choose the capture card's HDMI audio device under Audio Input."
                        ))
                }
                audioDevice = device
            } else {
                guard
                    let selectedAudio = CaptureCatalog.availableAudioDevices().first(where: {
                        $0.uniqueID == audioDeviceID
                    })
                else {
                    throw PipelineError(
                        AppText(
                            "所选音频设备已断开，请刷新并重新选择采集卡音频输入",
                            "The audio device disconnected. Refresh and select the capture audio input again."))
                }
                audioDevice = selectedAudio
            }
            guard !audioDevice.isInUseByAnotherApplication else {
                throw PipelineError(AppText("采集卡音频设备正被其他应用占用", "Another app is using the capture-card audio device."))
            }
            let audioAuthorized: Bool
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: audioAuthorized = true
            case .notDetermined: audioAuthorized = await AVCaptureDevice.requestAccess(for: .audio)
            default: audioAuthorized = false
            }
            guard audioAuthorized else {
                throw PipelineError(
                    AppText(
                        "音频权限未允许；请在系统设置 → 隐私与安全性 → 麦克风中允许 Lumora，或关闭采集卡音频",
                        "Allow Lumora to use the microphone in System Settings → Privacy & Security → Microphone, or turn off capture audio."
                    ))
            }
            try Task.checkCancellation()
            guard !stopRequested else { throw CancellationError() }
            selectedAudioDevice = audioDevice
        }
        guard !stopRequested else { throw CancellationError() }
        // Construct inputs only after all requested permissions have been granted.
        let input = try AVCaptureDeviceInput(device: device)
        let audioInput: AVCaptureDeviceInput?
        if let selectedAudioDevice {
            if selectedAudioDevice.uniqueID == deviceID {
                audioInput = input
            } else {
                audioInput = try AVCaptureDeviceInput(device: selectedAudioDevice)
            }
        } else {
            audioInput = nil
        }
        let output = AVCaptureVideoDataOutput()
        let pair = AsyncThrowingStream<VideoFrame, Error>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.streamBufferCapacity))
        continuation = pair.continuation
        let sink = CaptureDelegate(
            continuation: pair.continuation, format: format, mailbox: mailbox, generation: generation,
            colorMode: colorMode, synchronizationClock: session.synchronizationClock,
            coldBlackRecoveryEnabled: coldBlackRecoveryEnabled,
            onHealthyFrame: { [weak self] signal in
                Task { await self?.noteHealthyFrame(signal) }
            },
            onColdBlackRecovery: { [weak self] summary in
                Task { await self?.scheduleColdBlackRecovery(summary) }
            })
        delegate = sink
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            session.beginConfiguration()
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                throw PipelineError(AppText("无法连接视频输入", "Could not connect the video input."))
            }
            session.addInput(input)
            device.activeFormat = selected
            device.activeVideoMinFrameDuration = format.duration
            device.activeVideoMaxFrameDuration = format.duration
            if Self.prefersSRGBActiveColorSpace(for: colorMode), selected.supportedColorSpaces.contains(.sRGB) {
                device.activeColorSpace = .sRGB
            }
            // UVC capture cards (e.g. Elgato 4K X under 4K HDR) deliver 2-to-3 frame micro-bursts 0.02–1.1 ms
            // apart while copyPlanes runs for ~0.55 ms; letting AVCaptureVideoDataOutput discard "late" callbacks
            // drops 10% of valid frames. Bounded queuing is enforced by AsyncThrowingStream(.bufferingNewest(4)).
            output.alwaysDiscardsLateVideoFrames =
                ProcessInfo.processInfo.environment["PLAYGLIDE_DISCARD_LATE_UVC"] == "1"
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                throw PipelineError(AppText("无法创建逐帧视频输出", "Could not create the frame-by-frame video output."))
            }
            session.addOutput(output)
            let preferred = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let pixelFormat: OSType
            if output.availableVideoPixelFormatTypes.contains(preferred) {
                pixelFormat = preferred
            } else if output.availableVideoPixelFormatTypes.contains(kCVPixelFormatType_32BGRA) {
                pixelFormat = kCVPixelFormatType_32BGRA
            } else {
                session.commitConfiguration()
                throw PipelineError(
                    AppText("设备无法输出支持的 YUV/BGRA 像素格式", "The device could not output a supported YUV or BGRA format."))
            }
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
            output.setSampleBufferDelegate(sink, queue: queue)
            observedDeviceIDs = [deviceID]
            if let audioInput {
                if audioInput !== input {
                    guard session.canAddInput(audioInput) else {
                        session.commitConfiguration()
                        throw PipelineError(
                            AppText(
                                "无法将所选音频输入加入同一采集会话",
                                "Could not add the selected audio input to the video capture session."
                            )
                        )
                    }
                    session.addInput(audioInput)
                }
                let audioOutput = AVCaptureAudioDataOutput()
                audioOutput.audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsNonInterleaved: false,
                ]
                guard session.canAddOutput(audioOutput) else {
                    session.commitConfiguration()
                    throw PipelineError(AppText("无法创建采集卡音频输出", "Could not create capture-card audio output."))
                }
                // Explicit ports prevent a multiplexed video device from stealing a separately selected audio input.
                session.addOutputWithNoConnections(audioOutput)
                let ports = audioInput.ports.filter { $0.mediaType == .audio }
                guard !ports.isEmpty else {
                    session.commitConfiguration()
                    throw PipelineError(
                        AppText(
                            "所选音频输入没有可用音频端口",
                            "The selected audio input has no available audio port."))
                }
                let connection = AVCaptureConnection(inputPorts: ports, output: audioOutput)
                guard session.canAddConnection(connection) else {
                    session.commitConfiguration()
                    throw PipelineError(
                        AppText(
                            "驱动无法在当前视频格式下同时提供音频",
                            "The driver could not provide audio with the selected video format."))
                }
                session.addConnection(connection)
                let monitor = CaptureAudioMonitor(
                    mailbox: mailbox, generation: generation,
                    installSystemObserver: true,
                    failure: { pair.continuation.finish(throwing: PipelineError($0)) })
                let audioSink = CaptureAudioDelegate(monitor: monitor)
                audioMonitor = monitor
                audioDelegate = audioSink
                audioOutput.setSampleBufferDelegate(audioSink, queue: audioQueue)
                monitor.start(on: audioQueue)
                observedDeviceIDs.insert(audioInput.device.uniqueID)
            }
            session.commitConfiguration()
        }
        sink.setSynchronizationClock(session.synchronizationClock)
        activeDevice = device
        selectedDeviceFormat = selected
        lastFrameReceivedAt = mediaHostTime()
        installObservations()
        startNoFrameWatchdog()
        try Task.checkCancellation()
        guard !stopRequested else { throw CancellationError() }
        // Run blocking startRunning on dedicated sessionQueue while holding device.lockForConfiguration()
        // on that same queue (AVCaptureSession.h:586), keeping the capture actor free for watchdog & stop().
        let startBegin = mediaHostTime()
        sessionStartingSince = startBegin
        let startResult = try await startSessionOffActor(device: device, selected: selected)
        sessionStartingSince = nil
        let startSeconds = max(0, mediaHostTime() - startBegin)
        mailbox.mutate(generation) {
            $0.captureSessionStartSeconds = startSeconds
            if $0.signalWarning == Self.startupStallWarning {
                $0.signalWarning = nil
            }
        }
        if stopRequested || Task.isCancelled {
            if startResult.isRunning {
                await stopSessionOffActor(removeIO: false)
            }
            throw CancellationError()
        }
        sink.setSynchronizationClock(startResult.syncClock)
        guard startResult.isRunning else {
            throw PipelineError(
                AppText(
                    "设备无法启动，可能被占用或驱动不可用",
                    "The device could not start. It may be in use, or its driver may be unavailable."))
        }
        let actual = startResult.actualDimensions
        guard actual.width == dimensions.width, actual.height == dimensions.height,
            abs(startResult.actualMinDuration.seconds - format.duration.seconds) < 0.00001
        else {
            await stopSessionOffActor(removeIO: false)
            throw PipelineError(
                AppText(
                    "驱动替换了所选输入格式，已停止采集；请重新选择真实可用格式",
                    "The driver substituted the selected format. Select an available format and start capture again."))
        }
        return pair.stream
    }

    private struct SessionStartResult: Sendable {
        let isRunning: Bool
        let syncClock: CMClock?
        let actualDimensions: CMVideoDimensions
        let actualMinDuration: CMTime
    }

    private func startSessionOffActor(
        device: AVCaptureDevice, selected: AVCaptureDevice.Format
    ) async throws -> SessionStartResult {
        let duration = format.duration
        let prefersSRGB = Self.prefersSRGBActiveColorSpace(for: colorMode)
        guard Self.offActorSessionControlEnabled else {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.activeFormat = selected
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            if prefersSRGB, selected.supportedColorSpaces.contains(.sRGB) {
                device.activeColorSpace = .sRGB
            }
            session.startRunning()
            let actual = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            return SessionStartResult(
                isRunning: session.isRunning,
                syncClock: session.synchronizationClock,
                actualDimensions: actual,
                actualMinDuration: device.activeVideoMinFrameDuration)
        }
        let sessionBox = CaptureSessionQueueBox(value: session)
        let deviceBox = CaptureSessionQueueBox(value: device)
        let formatBox = CaptureSessionQueueBox(value: selected)
        return try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async {
                let session = sessionBox.value
                let device = deviceBox.value
                let selected = formatBox.value
                do {
                    try device.lockForConfiguration()
                    defer { device.unlockForConfiguration() }
                    device.activeFormat = selected
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                    if prefersSRGB, selected.supportedColorSpaces.contains(.sRGB) {
                        device.activeColorSpace = .sRGB
                    }
                    // Keep the configuration lock through startRunning on macOS; never execute this on MainActor.
                    session.startRunning()
                    let actual = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
                    let minDuration = device.activeVideoMinFrameDuration
                    let result = SessionStartResult(
                        isRunning: session.isRunning,
                        syncClock: session.synchronizationClock,
                        actualDimensions: actual,
                        actualMinDuration: minDuration)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func stopSessionOffActor(removeIO: Bool) async {
        guard Self.offActorSessionControlEnabled else {
            if session.isRunning { session.stopRunning() }
            if removeIO {
                session.beginConfiguration()
                for input in session.inputs { session.removeInput(input) }
                for output in session.outputs { session.removeOutput(output) }
                session.commitConfiguration()
            }
            return
        }
        let sessionBox = CaptureSessionQueueBox(value: session)
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                let session = sessionBox.value
                if session.isRunning { session.stopRunning() }
                if removeIO {
                    session.beginConfiguration()
                    for input in session.inputs { session.removeInput(input) }
                    for output in session.outputs { session.removeOutput(output) }
                    session.commitConfiguration()
                }
                continuation.resume()
            }
        }
    }

    private func installObservations() {
        let ids = observedDeviceIDs
        observations.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureDevice.wasDisconnectedNotification,
                object: nil, queue: nil
            ) { [weak self] notification in
                guard let id = (notification.object as? AVCaptureDevice)?.uniqueID, ids.contains(id) else { return }
                Task {
                    await self?.fail(
                        AppText("采集卡已断开，请重新连接后刷新设备", "The capture card disconnected. Reconnect it and refresh devices.")
                    )
                }
            })
        observations.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: session, queue: nil
            ) { [weak self] notification in
                let detail =
                    (notification.userInfo?[AVCaptureSessionErrorKey] as? Error).map { AppText(error: $0) }
                    ?? AppText("未知采集错误", "Unknown capture error")
                Task { await self?.handleRuntimeError(detail) }
            })
    }

    private func handleRuntimeError(_ detail: AppText) {
        guard !stopRequested, continuation != nil else { return }
        guard recoveryTask == nil else { return }
        let connected = activeDevice?.isConnected ?? false
        guard let delayMs = recoveryPolicy.nextDelayMilliseconds(at: mediaHostTime(), deviceConnected: connected) else {
            fail(AppText("采集会话错误：\(detail.chinese)", "Capture session error: \(detail.english)"))
            return
        }
        mailbox.flush(generation)
        mailbox.mutate(generation) {
            $0.signalWarning = AppText("HDMI 信号异常，正在自动恢复…", "HDMI signal interrupted. Trying to recover…")
        }
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            await self?.attemptSessionRecovery(detail)
        }
    }

    private func noteHealthyFrame(_ signal: CaptureHealthSignal) {
        switch signal {
        case .accepted(let arrival):
            lastFrameReceivedAt = arrival
            if needsRecoveryPolicyReset {
                needsRecoveryPolicyReset = false
                recoveryPolicy.reset()
            }
        case .policyFiltered(let arrival):
            // Valid advancing HDR frames filtered only by SDR policy keep the no-frame watchdog
            // alive without prematurely resetting runtime-error recovery backoff.
            lastFrameReceivedAt = arrival
        }
    }

    static func shouldTriggerWatchdog(
        now: Double, lastFrameReceivedAt: Double, lastWatchdogRecoveryAt: Double
    ) -> Bool {
        now.isFinite && lastFrameReceivedAt.isFinite
            && now - lastFrameReceivedAt > 4.0 && now - lastWatchdogRecoveryAt >= 10.0
    }

    private func startNoFrameWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { break }
                await self.checkNoFrameWatchdog()
            }
        }
    }

    private func checkNoFrameWatchdog() async {
        guard !stopRequested, continuation != nil, recoveryTask == nil else { return }
        let now = mediaHostTime()
        if let startingSince = sessionStartingSince {
            if now - startingSince > 4.0 {
                mailbox.mutate(generation) {
                    $0.startupSessionStalled = true
                    if $0.signalWarning == nil {
                        $0.signalWarning = Self.startupStallWarning
                    }
                }
            }
            return
        }
        guard !sessionRestartInFlight, activeDevice?.isConnected == true else { return }
        // Trigger at most one gentle format-preserving re-handshake every 10 s if stalled > 4 s.
        guard
            Self.shouldTriggerWatchdog(
                now: now, lastFrameReceivedAt: lastFrameReceivedAt, lastWatchdogRecoveryAt: lastWatchdogRecoveryAt)
        else { return }
        lastWatchdogRecoveryAt = now
        _ = await reapplyFormatAndRestartSession()
    }

    @discardableResult
    private func reapplyFormatAndRestartSession() async -> Bool {
        guard !sessionRestartInFlight, let device = activeDevice, device.isConnected else { return false }
        sessionRestartInFlight = true
        defer { sessionRestartInFlight = false }
        // Clear any stale pre-restart clock domain before restarting the capture graph (AVCaptureSession.h:617).
        delegate?.setSynchronizationClock(nil)
        let duration = format.duration
        let prefersSRGB = Self.prefersSRGBActiveColorSpace(for: colorMode)
        let restarted: (isRunning: Bool, syncClock: CMClock?)
        if !Self.offActorSessionControlEnabled {
            if session.isRunning {
                session.stopRunning()
            }
            if let selected = selectedDeviceFormat {
                do {
                    try device.lockForConfiguration()
                    defer { device.unlockForConfiguration() }
                    device.activeFormat = selected
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                    if prefersSRGB, selected.supportedColorSpaces.contains(.sRGB) {
                        device.activeColorSpace = .sRGB
                    }
                    session.startRunning()
                    restarted = (session.isRunning, session.synchronizationClock)
                } catch {
                    session.startRunning()
                    restarted = (session.isRunning, session.synchronizationClock)
                }
            } else {
                session.startRunning()
                restarted = (session.isRunning, session.synchronizationClock)
            }
        } else {
            let sessionBox = CaptureSessionQueueBox(value: session)
            let deviceBox = CaptureSessionQueueBox(value: device)
            let formatBox = selectedDeviceFormat.map { CaptureSessionQueueBox(value: $0) }
            restarted = await withCheckedContinuation { continuation in
                sessionQueue.async {
                    let session = sessionBox.value
                    let device = deviceBox.value
                    if session.isRunning {
                        session.stopRunning()
                    }
                    if let selected = formatBox?.value {
                        do {
                            try device.lockForConfiguration()
                            defer { device.unlockForConfiguration() }
                            device.activeFormat = selected
                            device.activeVideoMinFrameDuration = duration
                            device.activeVideoMaxFrameDuration = duration
                            if prefersSRGB, selected.supportedColorSpaces.contains(.sRGB) {
                                device.activeColorSpace = .sRGB
                            }
                            // Keep device configuration lock through startRunning on macOS so sessionPreset does not
                            // reset activeFormat/frame duration (AVCaptureDevice.h:369-380 applies auto inputPriority on iOS).
                            session.startRunning()
                            continuation.resume(returning: (session.isRunning, session.synchronizationClock))
                            return
                        } catch {
                            // Fall back to restarting without configuration lock if driver transiently rejects locking.
                        }
                    }
                    session.startRunning()
                    continuation.resume(returning: (session.isRunning, session.synchronizationClock))
                }
            }
        }
        guard !stopRequested else {
            if restarted.isRunning {
                await stopSessionOffActor(removeIO: false)
            }
            return false
        }
        delegate?.setSynchronizationClock(restarted.syncClock)
        return restarted.isRunning
    }

    private func attemptSessionRecovery(_ detail: AppText) async {
        recoveryTask = nil
        guard !stopRequested, continuation != nil else { return }
        guard activeDevice?.isConnected == true else {
            fail(AppText("采集卡已断开，请重新连接后刷新设备", "The capture card disconnected. Reconnect it and refresh devices."))
            return
        }
        // runtimeErrorNotification can fire while session.isRunning still reports true;
        // stop first so CMIOGraph tears down the stalled stream before restarting with locked format.
        let running = await reapplyFormatAndRestartSession()
        guard !stopRequested, continuation != nil else { return }
        if running {
            needsRecoveryPolicyReset = true
            lastFrameReceivedAt = mediaHostTime()
            mailbox.mutate(generation) { $0.captureRecoveries += 1 }
        } else {
            handleRuntimeError(detail)
        }
    }

    private func scheduleColdBlackRecovery(_ summary: ColdStartBlackFramePolicy.TriggerSummary) {
        guard coldBlackRecoveryEnabled, !stopRequested, continuation != nil,
            recoveryTask == nil, coldBlackRecoveryTask == nil, !sessionRestartInFlight, !coldBlackRecoveryAttempted,
            activeDevice?.isConnected == true, selectedDeviceFormat != nil
        else { return }
        coldBlackRecoveryAttempted = true
        coldBlackRecoveryTask = Task { [weak self] in
            await self?.performColdBlackRecovery(summary)
        }
    }

    private func performColdBlackRecovery(_ summary: ColdStartBlackFramePolicy.TriggerSummary) async {
        defer { coldBlackRecoveryTask = nil }
        guard !stopRequested, !Task.isCancelled, continuation != nil,
            recoveryTask == nil, !sessionRestartInFlight,
            let device = activeDevice, device.isConnected, let selected = selectedDeviceFormat
        else { return }
        sessionRestartInFlight = true
        defer { sessionRestartInFlight = false }
        let range = summary.pixelRange
        let elapsedMs = Int((summary.elapsedSeconds * 1000).rounded())
        Self.lifecycleLogger.notice(
            "coldBlackRecovery start blackFrames=\(summary.blackFrameCount, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) c0=[\(range.minX, privacy: .public)..\(range.maxX, privacy: .public)] c1=[\(range.minY, privacy: .public)..\(range.maxY, privacy: .public)] c2=[\(range.minZ, privacy: .public)..\(range.maxZ, privacy: .public)]"
        )
        delegate?.setSynchronizationClock(nil)
        mailbox.flush(generation)
        await stopSessionOffActor(removeIO: false)
        try? await Task.sleep(for: .milliseconds(150))
        guard !stopRequested, !Task.isCancelled, continuation != nil, device.isConnected else { return }
        do {
            let restarted = try await startSessionOffActor(device: device, selected: selected)
            if stopRequested || Task.isCancelled {
                if restarted.isRunning {
                    await stopSessionOffActor(removeIO: false)
                }
                return
            }
            guard restarted.isRunning else {
                Self.lifecycleLogger.error("coldBlackRecovery restarted session not running")
                handleRuntimeError(AppText("冷启动黑屏自动重握手失败", "Cold-start black-frame recovery failed."))
                return
            }
            delegate?.setSynchronizationClock(restarted.syncClock)
            delegate?.noteColdBlackRecoveryCompleted()
            lastFrameReceivedAt = mediaHostTime()
            mailbox.mutate(generation) {
                $0.captureRecoveries += 1
                $0.coldBlackRecoveries += 1
            }
            Self.lifecycleLogger.notice("coldBlackRecovery completed running=true")
        } catch {
            guard !stopRequested, !Task.isCancelled else { return }
            let message = error.localizedDescription
            Self.lifecycleLogger.error("coldBlackRecovery failed error=\(message, privacy: .public)")
            handleRuntimeError(AppText(error: error))
        }
    }

    private func fail(_ message: AppText) {
        watchdogTask?.cancel()
        watchdogTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        coldBlackRecoveryTask?.cancel()
        coldBlackRecoveryTask = nil
        continuation?.finish(throwing: PipelineError(message))
    }

    func stop() async {
        stopRequested = true
        sessionStartingSince = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        coldBlackRecoveryTask?.cancel()
        coldBlackRecoveryTask = nil
        audioMonitor?.stop()
        continuation?.finish()
        continuation = nil
        for observer in observations { NotificationCenter.default.removeObserver(observer) }
        observations.removeAll()
        for output in session.outputs {
            (output as? AVCaptureVideoDataOutput)?.setSampleBufferDelegate(nil, queue: nil)
            (output as? AVCaptureAudioDataOutput)?.setSampleBufferDelegate(nil, queue: nil)
        }
        await stopSessionOffActor(removeIO: true)
        // Drain the serial callback queue before releasing its actor-owned delegate/converter.
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
        await withCheckedContinuation { continuation in audioQueue.async { continuation.resume() } }
        activeDevice = nil
        selectedDeviceFormat = nil
        delegate = nil
        audioDelegate = nil
        audioMonitor = nil
    }
}

private struct CaptureSessionQueueBox<Value>: @unchecked Sendable {
    let value: Value
}

enum CaptureHealthSignal: Sendable, Equatable {
    case accepted(Double)
    case policyFiltered(Double)
}

/// AVFoundation invokes these methods on exactly one configured serial queue.
final class CaptureDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private static let lifecycleLogger = Logger(subsystem: "com.eliosxie.PlayGlide", category: "CaptureLifecycle")

    let continuation: AsyncThrowingStream<VideoFrame, Error>.Continuation
    let format: CaptureFormatDescriptor
    let mailbox: FrameMailbox
    let generation: UUID
    let colorMode: InputColorMode
    private let synchronizationClock = Mutex<CMClock?>(nil)
    private let awaitingPostRecoveryFirstFrame = Mutex(false)
    private let coldBlackRecoveryEnabled: Bool
    private let onHealthyFrame: (@Sendable (CaptureHealthSignal) -> Void)?
    private let onColdBlackRecovery: (@Sendable (ColdStartBlackFramePolicy.TriggerSummary) -> Void)?
    private let ingest: CaptureFrameIngest
    private var gate = CaptureSampleGate()
    private var coldBlackPolicy = ColdStartBlackFramePolicy()
    private var loggedInitialFrameRange = false
    private var sequence: Int64 = 0
    private var activeWarning: AppText?
    private var lastHealthyNotificationAt: Double = -Double.infinity
    private var lastPolicyFilteredPTS: CMTime?

    init(
        continuation: AsyncThrowingStream<VideoFrame, Error>.Continuation, format: CaptureFormatDescriptor,
        mailbox: FrameMailbox, generation: UUID, colorMode: InputColorMode = .sdrRec709,
        synchronizationClock: CMClock? = nil,
        coldBlackRecoveryEnabled: Bool = AVFoundationCaptureSource.coldBlackRecoveryEnabled,
        onHealthyFrame: (@Sendable (CaptureHealthSignal) -> Void)? = nil,
        onColdBlackRecovery: (@Sendable (ColdStartBlackFramePolicy.TriggerSummary) -> Void)? = nil
    ) {
        self.continuation = continuation
        self.format = format
        self.mailbox = mailbox
        self.generation = generation
        self.colorMode = colorMode
        self.synchronizationClock.withLock { $0 = synchronizationClock }
        self.coldBlackRecoveryEnabled = coldBlackRecoveryEnabled
        self.onHealthyFrame = onHealthyFrame
        self.onColdBlackRecovery = onColdBlackRecovery
        self.ingest = CaptureFrameIngest(colorMode: colorMode)
    }

    var currentSynchronizationClock: CMClock? {
        synchronizationClock.withLock { $0 }
    }

    func setSynchronizationClock(_ clock: CMClock?) {
        synchronizationClock.withLock { $0 = clock }
    }

    func noteColdBlackRecoveryCompleted() {
        awaitingPostRecoveryFirstFrame.withLock { $0 = true }
    }

    static func classifyDropReason(attachment: String?) -> CaptureDropReason {
        guard let attachment else { return .unknown }
        if attachment == (kCMSampleBufferDroppedFrameReason_FrameWasLate as String) {
            return .frameWasLate
        }
        if attachment == (kCMSampleBufferDroppedFrameReason_OutOfBuffers as String) {
            return .outOfBuffers
        }
        if attachment == (kCMSampleBufferDroppedFrameReason_Discontinuity as String) {
            return .discontinuity
        }
        return .unknown
    }

    static func classifyDropReason(from sampleBuffer: CMSampleBuffer) -> CaptureDropReason {
        let attachment =
            CMGetAttachment(
                sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil)
            as? String
        return classifyDropReason(attachment: attachment)
    }

    static func sampleAgeSeconds(sampleTime: CMTime, arrival: Double, clock: CMClock?) -> Double? {
        guard let clock, sampleTime.isNumeric else { return nil }
        let hostTime = CMSyncConvertTime(sampleTime, from: clock, to: CMClockGetHostTimeClock())
        guard hostTime.isNumeric else { return nil }
        let age = arrival - hostTime.seconds
        guard age.isFinite, age >= 0, age <= 5.0 else { return nil }
        return age
    }
    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        processSampleBuffer(sampleBuffer, arrival: mediaHostTime())
    }

    func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, arrival: Double = mediaHostTime()) {
        autoreleasepool {
            do {
                let buffer = CMSampleBufferGetImageBuffer(sampleBuffer)
                let size = buffer.map {
                    VideoSize(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0))
                }
                let transfer = buffer.flatMap {
                    CVBufferCopyAttachment($0, kCVImageBufferTransferFunctionKey, nil) as? String
                }
                let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let pixelFormat = buffer.map { CVPixelBufferGetPixelFormatType($0) }
                let reliableHDRMeta =
                    pixelFormat.map {
                        CaptureSampleGate.carriesReliableHDRTransferMetadata(pixelFormat: $0)
                    } ?? false
                let decision = gate.evaluate(
                    hasImage: buffer != nil, size: size, transferFunction: transfer, timestampValid: time.isNumeric,
                    allowsHDR: colorMode != .sdrRec709, requiresHDR: colorMode == .hdr10PQ,
                    reliableHDRTransferMetadata: reliableHDRMeta)
                switch decision {
                case .dropTransient(let hdr, let warning):
                    sequence += 1
                    let warningChanged = warning != nil && activeWarning != warning
                    if let warning { activeWarning = warning }
                    let gateReason: CaptureGateDropReason
                    if buffer == nil {
                        gateReason = .noImage
                    } else if !time.isNumeric {
                        gateReason = .invalidTimestamp
                    } else if hdr {
                        gateReason = .hdrPolicy
                    } else {
                        gateReason = .invalidSize
                    }
                    mailbox.mutate(generation) {
                        $0.rawVideoCallbacks += 1
                        if $0.firstRawVideoCallbackAt == nil { $0.firstRawVideoCallbackAt = arrival }
                        $0.ingressDropped += 1
                        $0.gateDropReasons[gateReason, default: 0] += 1
                        if hdr { $0.hdrFramesSkipped += 1 }
                        if warningChanged { $0.signalWarning = warning }
                    }
                    // Only a valid, timestamp-advancing stream filtered explicitly by the user's SDR color policy
                    // keeps the no-frame watchdog alive; corrupt/empty/frozen samples must still trigger recovery.
                    let validPolicyFilteredStream =
                        hdr && buffer != nil && time.isNumeric
                        && (lastPolicyFilteredPTS.map { CMTimeCompare(time, $0) > 0 } ?? true)
                    if validPolicyFilteredStream {
                        lastPolicyFilteredPTS = time
                        if let onHealthyFrame, arrival - lastHealthyNotificationAt >= 0.5 {
                            lastHealthyNotificationAt = arrival
                            onHealthyFrame(.policyFiltered(arrival))
                        }
                    }
                    return
                case .accept(let rehandshaked, let warning):
                    guard let buffer else { return }
                    lastPolicyFilteredPTS = nil
                    let rawDuration = CMSampleBufferGetDuration(sampleBuffer)
                    let duration = rawDuration.isNumeric && rawDuration.seconds > 0 ? rawDuration : format.duration
                    // Establish an owned immutable boundary; capture-pool aliases never cross executors.
                    // A matching SDR Rec.709 surface is copied plane by plane instead of a GPU round trip.
                    let owned = try ingest.ingest(buffer)
                    let needsPostRecoveryLog = awaitingPostRecoveryFirstFrame.withLock { pending -> Bool in
                        guard pending else { return false }
                        pending = false
                        return true
                    }
                    let needsStartupObservation = !loggedInitialFrameRange || coldBlackPolicy.state == .observing
                    let resolvedSignature: PictureSignature?
                    if needsStartupObservation || needsPostRecoveryLog {
                        let sig =
                            owned.signature ?? owned.pixelBuffer.withUnsafeBuffer { ContentDetector.sampleRaw($0) }
                        resolvedSignature = sig
                        if !loggedInitialFrameRange || needsPostRecoveryLog {
                            let tag = needsPostRecoveryLog ? "postRecoveryFirstFrame" : "firstFrame"
                            loggedInitialFrameRange = true
                            let fmt = fourCC(owned.pixelBuffer.withUnsafeBuffer { CVPixelBufferGetPixelFormatType($0) })
                            let frameSize = owned.pixelBuffer.size
                            if let sig, let range = sig.pixelRangeSummary() {
                                Self.lifecycleLogger.info(
                                    "\(tag, privacy: .public) fmt=\(fmt, privacy: .public) size=\(frameSize.width, privacy: .public)x\(frameSize.height, privacy: .public) hdr10=\(owned.isHDR10PQ, privacy: .public) c0=[\(range.minX, privacy: .public)..\(range.maxX, privacy: .public)] c1=[\(range.minY, privacy: .public)..\(range.maxY, privacy: .public)] c2=[\(range.minZ, privacy: .public)..\(range.maxZ, privacy: .public)] uniformBlack=\(sig.isUniformBlack, privacy: .public)"
                                )
                            } else {
                                Self.lifecycleLogger.info(
                                    "\(tag, privacy: .public) fmt=\(fmt, privacy: .public) size=\(frameSize.width, privacy: .public)x\(frameSize.height, privacy: .public) hdr10=\(owned.isHDR10PQ, privacy: .public) signature=nil"
                                )
                            }
                        }
                        if coldBlackPolicy.state == .observing,
                            case .triggerRecovery(let summary) = coldBlackPolicy.observe(
                                at: arrival, signature: sig, enabled: coldBlackRecoveryEnabled)
                        {
                            onColdBlackRecovery?(summary)
                        }
                    } else {
                        resolvedSignature = owned.signature
                    }
                    let frame = VideoFrame(
                        pixelBuffer: owned.pixelBuffer, presentationTime: time, duration: duration,
                        sequence: sequence, arrivalTime: arrival, pictureSignature: resolvedSignature)
                    sequence += 1
                    let warningChanged = activeWarning != warning
                    activeWarning = warning
                    let sampleAge = Self.sampleAgeSeconds(
                        sampleTime: time, arrival: arrival, clock: synchronizationClock.withLock { $0 })
                    mailbox.recordCaptureIngest(
                        copied: owned.copied, seconds: mediaHostTime() - arrival,
                        surface: owned.changedDescription?.summary, rehandshaked: rehandshaked,
                        detectedHDR10: owned.isHDR10PQ, sampleAgeSeconds: sampleAge,
                        signalWarning: warning, updateWarning: warningChanged, rawCallbackAt: arrival,
                        generation: generation)
                    mailbox.capture(frame, generation: generation)
                    if let onHealthyFrame, arrival - lastHealthyNotificationAt >= 0.5 {
                        lastHealthyNotificationAt = arrival
                        onHealthyFrame(.accepted(arrival))
                    }
                    switch continuation.yield(frame) {
                    case .dropped(let dropped): mailbox.recordInputOverwrite(dropped, generation: generation)
                    case .terminated: break
                    case .enqueued: break
                    @unknown default: break
                    }
                }
            } catch let error as CVError where error == .wouldExceedAllocationThreshold {
                sequence += 1
                mailbox.mutate(generation) {
                    $0.rawVideoCallbacks += 1
                    if $0.firstRawVideoCallbackAt == nil { $0.firstRawVideoCallbackAt = arrival }
                    $0.ingressDropped += 1
                    $0.gateDropReasons[.poolLimit, default: 0] += 1
                }
            } catch { continuation.finish(throwing: error) }
        }
    }
    func captureOutput(
        _ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        sequence += 1
        let reason = Self.classifyDropReason(from: sampleBuffer)
        mailbox.mutate(generation) {
            $0.ingressDropped += 1
            $0.ingressDropReasons[reason, default: 0] += 1
        }
    }
}

private final class CaptureAudioDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, Sendable {
    let monitor: CaptureAudioMonitor

    init(monitor: CaptureAudioMonitor) { self.monitor = monitor }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        monitor.receive(sampleBuffer)
    }
}

/// The lock owns all mutable audio state. Only app-owned, read-only PCM enters the queue.
/// A bounded timer feeds up to 80 ms ahead plus one packet; backpressure cannot grow a task queue.
final class CaptureAudioMonitor: Sendable {
    /// Pump newly received capture audio packets immediately under the same lock instead of waiting
    /// up to 5 ms for the periodic timer (`PLAYGLIDE_AUDIO_IMMEDIATE_PUMP=0` opts out independently).
    static let immediatePumpEnabled: Bool = {
        if let value = ProcessInfo.processInfo.environment["PLAYGLIDE_AUDIO_IMMEDIATE_PUMP"] {
            return value != "0"
        }
        return PresentationMode.fastPassthroughEnabled
    }()
    /// Smooth audio continuity under transient video pauses, hot mode switches, USB timestamp micro-jitter,
    /// and tight CoreAudio output latency (`PLAYGLIDE_AUDIO_SMOOTH_SYNC=0` restores legacy behavior for A/B).
    static let smoothSyncEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_AUDIO_SMOOTH_SYNC"] != "0"
    /// Emit opt-in audio synchronization diagnostics to stderr (`PLAYGLIDE_AUDIO_TRACE=1`).
    static let traceEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_AUDIO_TRACE"] == "1"

    private struct TraceWindow {
        var lastSummaryHost: Double = 0
        var minGapUs: Double = .infinity
        var maxGapUs: Double = -.infinity
        var minHeadroomMs: Double = .infinity
        var maxHeadroomMs: Double = -.infinity
        var minEnqueuedHeadroomMs: Double = .infinity
        var minErrorMs: Double = .infinity
        var maxErrorMs: Double = -.infinity
        var lastPacketDurationMs: Double = 0
        var lateSkips = 0
        var rateCalls = 0
        var automaticFlushes = 0
        var discontinuityResets = 0
        var pauses = 0
        var aligns = 0
        var receivedInWindow = 0
        var enqueuedInWindow = 0

        mutating func resetWindow(at now: Double) {
            lastSummaryHost = now
            minGapUs = .infinity
            maxGapUs = -.infinity
            minHeadroomMs = .infinity
            maxHeadroomMs = -.infinity
            minEnqueuedHeadroomMs = .infinity
            minErrorMs = .infinity
            maxErrorMs = -.infinity
            lateSkips = 0
            rateCalls = 0
            automaticFlushes = 0
            discontinuityResets = 0
            pauses = 0
            aligns = 0
            receivedInWindow = 0
            enqueuedInWindow = 0
        }
    }

    private static func emitTrace(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    private struct PCM: Sendable {
        let data: CMReadOnlyDataBlockBuffer
        let format: CMFormatDescription
        let sampleCount: Int

        func enqueue(to output: any CaptureAudioPlayback, at pts: CMTime) -> Bool {
            data.withUnsafeBlockBuffer { data in
                var buffer: CMSampleBuffer?
                guard
                    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                        allocator: nil, dataBuffer: data, formatDescription: format, sampleCount: sampleCount,
                        presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &buffer
                    ) == noErr, let buffer
                else { return false }
                output.enqueue(buffer)
                return true
            }
        }
    }

    private struct PublishedAudioTelemetry: Equatable {
        let status: AppText
        let rate: Float
        let muted: Bool
        let volume: Float
        let offsetMilliseconds: Double
    }

    private struct State {
        var active = false
        var playback: (any CaptureAudioPlayback)?
        var timer: (any DispatchSourceTimer)?
        var buffers = AudioBufferQueue<PCM>()
        var controller = AudioSyncController()
        var alignmentWaitStartedAt: Double?
        var coldAnchorWaitStartedAt: Double?
        var nextSequence: Int64 = 0
        var lastReceived: Double = 0
        var lastEnqueuedEnd: CMTime = .invalid
        var autoSafetyOffsetSeconds: Double = 0
        var sampleRate: Double = 0
        var channels: UInt32 = 0
        var appliedGain: (volume: Float, muted: Bool)?
        var appliedOutputRequested: String?
        var appliedOutputUID: String?
        var appliedOutputIdentity: AudioOutputDeviceIdentity?
        var failedOutputDevices: [String: Double] = [:]
        var defaultOutputFailureCount = 0
        var defaultOutputRetryAfter: Double = 0
        var lastOutputRouteCheck: Double = 0
        var hasPumpQueue = false
        var routeCheckInFlight = false
        var lastTelemetry: PublishedAudioTelemetry?
        var lastTelemetryError: Double?
        var lastTelemetryTime: Double = 0
        var trace = TraceWindow()
    }
    private static let failedDeviceCooldownSeconds = 30.0
    static let defaultOutputRetryBackoffSeconds: [Double] = [0.25, 0.5, 1.0, 2.0]
    private let state = Mutex(State())
    private let routeCheckQueue = DispatchQueue(label: "com.eliosxie.PlayGlide.audio.routeCheck", qos: .userInitiated)
    private let mailbox: FrameMailbox
    private let generation: UUID
    private let failure: @Sendable (AppText) -> Void
    private let makePlayback: @Sendable () -> any CaptureAudioPlayback
    private let resolveOutputRoute: @Sendable (String) -> AudioOutputRouteResolution
    private let hostTime: @Sendable () -> Double
    private let immediatePump: Bool
    private let smoothSync: Bool
    private let trace: Bool
    private let installSystemObserver: Bool
    private let recoverDefaultOutputContinuously: Bool
    private let routeObserver = Mutex<CoreAudioOutputObserver?>(nil)

    init(
        mailbox: FrameMailbox, generation: UUID,
        makePlayback: @escaping @Sendable () -> any CaptureAudioPlayback = { SampleBufferAudioPlayback() },
        resolveOutputDevice: (@Sendable (String) -> String?)? = nil,
        resolveOutputRoute: (@Sendable (String) -> AudioOutputRouteResolution)? = nil,
        hostTime: @escaping @Sendable () -> Double = { mediaHostTime() },
        immediatePump: Bool = CaptureAudioMonitor.immediatePumpEnabled,
        smoothSync: Bool = CaptureAudioMonitor.smoothSyncEnabled,
        trace: Bool = CaptureAudioMonitor.traceEnabled,
        installSystemObserver: Bool = false,
        recoverDefaultOutputContinuously: Bool? = nil,
        failure: @escaping @Sendable (AppText) -> Void
    ) {
        self.mailbox = mailbox
        self.generation = generation
        self.failure = failure
        self.makePlayback = makePlayback
        if let resolveOutputRoute {
            self.resolveOutputRoute = resolveOutputRoute
        } else if let resolveOutputDevice {
            self.resolveOutputRoute = { requested in
                AudioOutputRouteResolution(targetUID: resolveOutputDevice(requested), physical: nil)
            }
        } else if installSystemObserver {
            self.resolveOutputRoute = { requested in
                let target = AudioOutputRouteResolver.resolvedDeviceUID(
                    requested: requested, available: CaptureCatalog.availableAudioOutputDevices())
                let physical = CaptureCatalog.resolveAudioOutputIdentity(uniqueID: target)
                return AudioOutputRouteResolution(targetUID: target, physical: physical)
            }
        } else {
            self.resolveOutputRoute = { requested in
                let target = AudioOutputRouteResolver.resolvedDeviceUID(
                    requested: requested, available: CaptureCatalog.availableAudioOutputDevices())
                return AudioOutputRouteResolution(targetUID: target, physical: nil)
            }
        }
        self.hostTime = hostTime
        self.immediatePump = immediatePump
        self.smoothSync = smoothSync
        self.trace = trace
        self.installSystemObserver = installSystemObserver
        self.recoverDefaultOutputContinuously = recoverDefaultOutputContinuously ?? installSystemObserver
    }

    func start(on queue: DispatchQueue? = nil) {
        let controls = mailbox.audioControls()
        let requestedOutput = controls.normalizedOutputDeviceID
        let resolution = resolveOutputRoute(requestedOutput)
        let startedAt = hostTime()
        let started: Bool = state.withLock {
            guard !$0.active else { return false }
            let output = makePlayback()
            let gain = (volume: controls.clampedVolume, muted: controls.muted)
            output.setOutputDevice(uniqueID: resolution.targetUID)
            if let latency = resolution.physical?.outputLatencySeconds {
                output.updateOutputLatency(latency)
            }
            output.setGain(volume: gain.volume, muted: gain.muted)
            $0.appliedGain = gain
            $0.appliedOutputRequested = requestedOutput
            $0.appliedOutputUID = resolution.targetUID
            $0.appliedOutputIdentity = resolution.physical
            $0.lastOutputRouteCheck = startedAt
            $0.playback = output
            $0.active = true
            $0.hasPumpQueue = queue != nil
            $0.routeCheckInFlight = false
            if let queue {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
                timer.setEventHandler { [weak self] in self?.pump() }
                $0.timer = timer
                timer.resume()
            }
            return true
        }
        guard started else { return }
        if installSystemObserver {
            let observer = CoreAudioOutputObserver { [weak self] devicesChanged in
                self?.notifyAudioOutputChanged(devicesChanged: devicesChanged)
            }
            observer.start(observingDeviceID: resolution.physical?.deviceID)
            routeObserver.withLock { $0 = observer }
        }
        mailbox.mutate(generation) {
            $0.audioStatus = AppText("等待音频与视频呈现", "Waiting for audio and video")
            $0.audioMuted = controls.muted
            $0.audioVolume = controls.clampedVolume
            $0.audioOffsetMilliseconds = controls.clampedOffsetMilliseconds
        }
    }

    /// Re-resolves the active audio output route and physical latency off-lock (e.g. when macOS changes the
    /// default output device, plugs/unplugs an audio device, or updates the I/O buffer size) and applies any
    /// real change atomically. Duplicate notifications with identical physical identity are idempotent no-ops.
    func notifyAudioOutputChanged(devicesChanged: Bool = true) {
        let controls = mailbox.audioControls()
        let requestedOutput = controls.normalizedOutputDeviceID
        let now = hostTime()
        let queryOutput: String? = state.withLock { state -> String? in
            guard state.active else { return nil }
            if devicesChanged {
                state.failedOutputDevices.removeAll(keepingCapacity: true)
            }
            let blacklisted =
                !requestedOutput.isEmpty
                && state.failedOutputDevices[requestedOutput].map { now - $0 < Self.failedDeviceCooldownSeconds }
                    == true
            return blacklisted ? "" : requestedOutput
        }
        guard let queryOutput else { return }
        let resolution = resolveOutputRoute(queryOutput)
        let (observedDeviceID, shouldWakeRetry): (AudioObjectID?, Bool) = state.withLock { state in
            guard state.active else { return (nil, false) }
            if let output = state.playback {
                applyResolvedOutput(
                    resolution, requestedOutput: requestedOutput, now: now, flushed: false,
                    output: output, state: &state)
                return (state.appliedOutputIdentity?.deviceID, false)
            }
            // System audio route changed while awaiting default-output recovery backoff: wake immediately.
            if recoverDefaultOutputContinuously, state.defaultOutputRetryAfter > 0 {
                state.defaultOutputRetryAfter = 0
                return (resolution.physical?.deviceID, true)
            }
            return (nil, false)
        }
        if let observer = routeObserver.withLock({ $0 }) {
            observer.observeDevice(observedDeviceID)
        }
        if shouldWakeRetry {
            pump()
        }
    }

    func receive(_ buffer: CMSampleBuffer) {
        let controls = immediatePump ? mailbox.audioControls() : nil
        let outcome: (fellBackToDefault: Bool, failed: FailPayload?) = state.withLock {
            guard $0.active else { return (false, nil) }
            guard CMSampleBufferDataIsReady(buffer),
                let format = CMSampleBufferGetFormatDescription(buffer),
                let audio = format.audioStreamBasicDescription
            else {
                // Transient empty/unready audio packets during HDMI handshake must not kill video.
                resetPlayback(&$0, clearBuffers: false)
                mailbox.mutate(generation) {
                    $0.audioDropped += 1
                    $0.audioStatus = AppText("等待音频重同步", "Waiting to resync audio")
                }
                return (false, nil)
            }
            guard audio.mFormatID == kAudioFormatLinearPCM,
                audio.mSampleRate.isFinite, audio.mSampleRate >= 8_000, audio.mSampleRate <= 192_000,
                audio.mChannelsPerFrame > 0, audio.mChannelsPerFrame <= 8
            else {
                let payload = failLocked(
                    AppText(
                        "采集卡音频必须为 8–192 kHz、最多 8 声道的 PCM", "Capture audio must be 8–192 kHz PCM with up to 8 channels."),
                    state: &$0)
                return (false, payload)
            }
            let changed =
                $0.sampleRate != 0
                && ($0.sampleRate != audio.mSampleRate || $0.channels != audio.mChannelsPerFrame)
            if changed { resetPlayback(&$0, clearBuffers: true) }
            $0.sampleRate = audio.mSampleRate
            $0.channels = audio.mChannelsPerFrame
            // PCM sample count is authoritative, including drivers which omit the buffer duration.
            let sampleCount = CMSampleBufferGetNumSamples(buffer)
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            let duration = CMTime(
                value: Int64(sampleCount), timescale: Int32(audio.mSampleRate.rounded()))
            guard pts.isNumeric, pts.seconds >= 0, sampleCount > 0, duration.seconds <= 0.1 else {
                resetPlayback(&$0, clearBuffers: false)
                mailbox.mutate(generation) {
                    $0.audioDropped += 1
                    $0.audioStatus = AppText("等待音频重同步", "Waiting to resync audio")
                }
                return (false, nil)
            }
            guard let data = Self.copyPCM(buffer) else {
                resetPlayback(&$0, clearBuffers: false)
                mailbox.mutate(generation) {
                    $0.audioDropped += 1
                    $0.audioStatus = AppText("等待音频重同步", "Waiting to resync audio")
                }
                return (false, nil)
            }
            let result = $0.buffers.append(
                time: pts, duration: duration, payload: PCM(data: data, format: format, sampleCount: sampleCount),
                negativeJitterTolerance: smoothSync ? 0.002 : 0.000_001,
                committedBeforeSequence: $0.nextSequence)
            if trace {
                let gapUs = $0.buffers.lastGapSeconds * 1_000_000
                $0.trace.minGapUs = min($0.trace.minGapUs, gapUs)
                $0.trace.maxGapUs = max($0.trace.maxGapUs, gapUs)
                $0.trace.lastPacketDurationMs = duration.seconds * 1000
                $0.trace.receivedInWindow += 1
                if result.reset {
                    $0.trace.discontinuityResets += 1
                    Self.emitTrace(
                        String(
                            format: "PLAYGLIDE_AUDIO_EVENT kind=discontinuity gapUs=%.1f pts=%.4f durMs=%.2f",
                            gapUs, pts.seconds, duration.seconds * 1000))
                }
            }
            if result.reset { resetPlayback(&$0, clearBuffers: false) }
            $0.lastReceived = hostTime()
            mailbox.mutate(generation) {
                $0.audioReceived += 1
                $0.audioDropped += result.dropped
                $0.audioHistoryEvicted += result.evictedHistory
                $0.audioFormat = AppText(
                    "\(Int(audio.mSampleRate)) Hz · \(audio.mChannelsPerFrame) 声道 PCM",
                    "\(Int(audio.mSampleRate)) Hz · \(audio.mChannelsPerFrame)-channel PCM")
            }
            if let controls {
                let pumpResult = pumpLocked(&$0, controls: controls)
                return (pumpResult.fellBackToDefault, pumpResult.failed)
            }
            return (false, nil)
        }
        if let failed = outcome.failed {
            finishFailureOffLock(failed)
        } else if outcome.fellBackToDefault {
            notifyAudioOutputChanged(devicesChanged: false)
        }
    }

    private static func copyPCM(_ buffer: CMSampleBuffer) -> CMReadOnlyDataBlockBuffer? {
        guard let source = CMSampleBufferGetDataBuffer(buffer) else { return nil }
        let length = CMBlockBufferGetDataLength(source)
        guard length > 0, length <= 1_048_576 else { return nil }
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let destination = bytes.baseAddress else { return false }
            return CMBlockBufferCopyDataBytes(source, atOffset: 0, dataLength: length, destination: destination)
                == noErr
        }
        return copied ? CMReadOnlyDataBlockBuffer(data) : nil
    }

    func pump() {
        let controls = mailbox.audioControls()
        let requestedOutput = controls.normalizedOutputDeviceID
        let now = hostTime()
        let check: (neededSync: Bool, scheduleAsyncRetry: Bool, flushed: Bool) = state.withLock { state in
            guard state.active else { return (false, false, false) }
            guard let output = state.playback else {
                let dueRetry = recoverDefaultOutputContinuously && now >= state.defaultOutputRetryAfter
                return (dueRetry, false, false)
            }
            let flushed = output.consumeAutomaticFlush()
            if state.appliedOutputRequested != requestedOutput {
                state.failedOutputDevices.removeValue(forKey: requestedOutput)
                return (true, false, flushed)
            }
            let blacklisted =
                !requestedOutput.isEmpty
                && state.failedOutputDevices[requestedOutput].map { now - $0 < Self.failedDeviceCooldownSeconds }
                    == true
            let periodicRetry =
                !requestedOutput.isEmpty && !blacklisted && now - state.lastOutputRouteCheck >= 1.0
            if flushed {
                return (true, false, true)
            }
            if periodicRetry {
                if state.hasPumpQueue {
                    guard !state.routeCheckInFlight else { return (false, false, false) }
                    state.lastOutputRouteCheck = now
                    state.routeCheckInFlight = true
                    return (false, true, false)
                }
                return (true, false, false)
            }
            return (false, false, false)
        }
        if check.scheduleAsyncRetry {
            routeCheckQueue.async { [weak self] in
                guard let self else { return }
                self.notifyAudioOutputChanged(devicesChanged: false)
                self.state.withLock { $0.routeCheckInFlight = false }
            }
        }
        let resolved = check.neededSync ? resolveOutputRoute(requestedOutput) : nil
        let (observedDeviceID, needsAsyncFallbackIdentity, failed) = state.withLock {
            state -> (AudioObjectID?, Bool, FailPayload?) in
            guard state.active else { return (nil, false, nil) }
            let result = pumpLocked(
                &state, controls: controls, preResolvedRoute: resolved, preFlushed: check.flushed)
            return (state.appliedOutputIdentity?.deviceID, result.fellBackToDefault, result.failed)
        }
        if let failed {
            finishFailureOffLock(failed)
            return
        }
        if check.neededSync, let observer = routeObserver.withLock({ $0 }) {
            observer.observeDevice(observedDeviceID)
        }
        if needsAsyncFallbackIdentity {
            notifyAudioOutputChanged(devicesChanged: false)
        }
    }

    private func applyResolvedOutput(
        _ resolution: AudioOutputRouteResolution, requestedOutput: String, now: Double, flushed: Bool,
        output: any CaptureAudioPlayback, state: inout State
    ) {
        let uidChanged = resolution.targetUID != state.appliedOutputUID
        let physicalChanged = resolution.physical != nil && resolution.physical != state.appliedOutputIdentity
        state.appliedOutputRequested = requestedOutput
        state.lastOutputRouteCheck = now
        if uidChanged || physicalChanged {
            if uidChanged {
                output.setOutputDevice(uniqueID: resolution.targetUID)
            }
            if let latency = resolution.physical?.outputLatencySeconds {
                output.updateOutputLatency(latency)
            }
            state.appliedOutputUID = resolution.targetUID
            state.appliedOutputIdentity = resolution.physical
        }
        if flushed || ((uidChanged || physicalChanged) && state.controller.rate > 0) {
            if trace {
                if flushed { state.trace.automaticFlushes += 1 }
                Self.emitTrace(
                    String(
                        format: "PLAYGLIDE_AUDIO_EVENT kind=%@ now=%.3f outLatMs=%.2f",
                        flushed ? "automaticFlush" : "routeChanged", now, output.outputLatencySeconds * 1000))
            }
            resetPlayback(&state, clearBuffers: false)
        }
    }

    private struct FailPayload: @unchecked Sendable {
        let message: AppText
        let timer: (any DispatchSourceTimer)?
        let playback: (any CaptureAudioPlayback)?
    }

    private func pumpLocked(
        _ state: inout State, controls: AudioPlaybackControls,
        preResolvedRoute: AudioOutputRouteResolution? = nil, preFlushed: Bool = false
    ) -> (fellBackToDefault: Bool, failed: FailPayload?) {
        guard state.active else { return (false, nil) }
        let now = hostTime()
        let gain = (volume: controls.clampedVolume, muted: controls.muted)
        var fellBackToDefault = false
        var output: any CaptureAudioPlayback
        if let existing = state.playback {
            output = existing
        } else {
            guard recoverDefaultOutputContinuously, now >= state.defaultOutputRetryAfter else {
                return (false, nil)
            }
            let replacement = makePlayback()
            if replacement.failure != nil {
                state.defaultOutputFailureCount += 1
                let backoffIndex = min(
                    Self.defaultOutputRetryBackoffSeconds.count - 1,
                    max(0, state.defaultOutputFailureCount - 1))
                state.defaultOutputRetryAfter = now + Self.defaultOutputRetryBackoffSeconds[backoffIndex]
                publishRecoveryWaitingStatus(state: &state, controls: controls, now: now)
                return (false, nil)
            }
            replacement.setOutputDevice(uniqueID: preResolvedRoute?.targetUID)
            if let latency = preResolvedRoute?.physical?.outputLatencySeconds {
                replacement.updateOutputLatency(latency)
            }
            replacement.setGain(volume: gain.volume, muted: gain.muted)
            state.appliedGain = gain
            state.playback = replacement
            state.appliedOutputRequested = controls.normalizedOutputDeviceID
            state.appliedOutputUID = preResolvedRoute?.targetUID
            state.appliedOutputIdentity = preResolvedRoute?.physical
            state.lastOutputRouteCheck = now
            state.defaultOutputRetryAfter = 0
            output = replacement
            fellBackToDefault = preResolvedRoute == nil
        }
        if state.appliedGain?.volume != gain.volume || state.appliedGain?.muted != gain.muted {
            output.setGain(volume: gain.volume, muted: gain.muted)
            state.appliedGain = gain
        }
        let requestedOutput = controls.normalizedOutputDeviceID
        if let preResolvedRoute {
            applyResolvedOutput(
                preResolvedRoute, requestedOutput: requestedOutput, now: now, flushed: preFlushed,
                output: output, state: &state)
        } else if preFlushed {
            if trace {
                state.trace.automaticFlushes += 1
                Self.emitTrace(
                    String(
                        format: "PLAYGLIDE_AUDIO_EVENT kind=automaticFlush now=%.3f outLatMs=%.2f",
                        now, output.outputLatencySeconds * 1000))
            }
            resetPlayback(&state, clearBuffers: false)
        }
        if let error = output.failure {
            if let failedUID = state.appliedOutputUID {
                // Dedicated output device failed or unplugged: blacklist it during cooldown so 1 Hz checks
                // do not create an endless disconnect loop, and recreate playback on system default.
                state.failedOutputDevices[failedUID] = now
                resetPlayback(&state, clearBuffers: false)
                let fallback = makePlayback()
                fallback.setOutputDevice(uniqueID: nil)
                fallback.setGain(volume: gain.volume, muted: gain.muted)
                state.playback = fallback
                state.appliedOutputUID = nil
                state.appliedOutputIdentity = nil
                state.lastOutputRouteCheck = now
                output = fallback
                fellBackToDefault = true
            } else if recoverDefaultOutputContinuously {
                // Default output failed: attempt one immediate swap for single route handoffs, then apply
                // bounded exponential backoff (0.25..2.0 s) so sustained no-output states never kill video
                // or rebuild AVSampleBufferAudioRenderer on every PCM packet (AVSampleBufferAudioRenderer.h:31-35).
                let previousFailures = state.defaultOutputFailureCount
                state.defaultOutputFailureCount += 1
                resetPlayback(&state, clearBuffers: false)
                if previousFailures == 0 {
                    let replacement = makePlayback()
                    if replacement.failure == nil {
                        replacement.setOutputDevice(uniqueID: nil)
                        replacement.setGain(volume: gain.volume, muted: gain.muted)
                        state.playback = replacement
                        state.appliedOutputIdentity = nil
                        state.lastOutputRouteCheck = now
                        state.defaultOutputRetryAfter = 0
                        output = replacement
                        fellBackToDefault = true
                        mailbox.mutate(generation) {
                            $0.audioStatus = AppText("音频输出已切换，正在恢复…", "Audio output changed; recovering…")
                        }
                    } else {
                        state.playback = nil
                        state.appliedOutputIdentity = nil
                        state.defaultOutputRetryAfter = now + Self.defaultOutputRetryBackoffSeconds[0]
                        publishRecoveryWaitingStatus(state: &state, controls: controls, now: now)
                        return (false, nil)
                    }
                } else {
                    state.playback = nil
                    state.appliedOutputIdentity = nil
                    let backoffIndex = min(
                        Self.defaultOutputRetryBackoffSeconds.count - 1,
                        max(0, state.defaultOutputFailureCount - 2))
                    state.defaultOutputRetryAfter = now + Self.defaultOutputRetryBackoffSeconds[backoffIndex]
                    publishRecoveryWaitingStatus(state: &state, controls: controls, now: now)
                    return (false, nil)
                }
            } else {
                // Default system output transiently disconnected in non-continuous mode: recover once if
                // replacement starts healthy, otherwise surface fatal failure once.
                let replacement = makePlayback()
                if replacement.failure == nil {
                    resetPlayback(&state, clearBuffers: false)
                    replacement.setOutputDevice(uniqueID: nil)
                    replacement.setGain(volume: gain.volume, muted: gain.muted)
                    state.playback = replacement
                    state.appliedOutputIdentity = nil
                    state.lastOutputRouteCheck = now
                    output = replacement
                    fellBackToDefault = true
                    mailbox.mutate(generation) {
                        $0.audioStatus = AppText("音频输出已切换，正在恢复…", "Audio output changed; recovering…")
                    }
                } else {
                    let payload = failLocked(
                        AppText("音频播放失败：\(error.chinese)", "Audio playback failed: \(error.english)"),
                        state: &state)
                    return (false, payload)
                }
            }
        }
        let anchor =
            now - state.lastReceived <= 0.25
            ? mailbox.audioReference(generation, now: now, maxAnchorAge: smoothSync ? 1.0 : 0.25) : nil
        let userOffsetSeconds = controls.offsetSeconds
        let outputLatency = smoothSync ? output.outputLatencySeconds : 0
        let requiredHeadroom = outputLatency > 0 ? outputLatency + 0.018 : 0
        // Sample synchronizer playback time and host clock back-to-back after locks/route checks so
        // rate slews never pass a stale hostTime into AVSampleBufferRenderSynchronizer.
        let buffers = state.buffers
        let playback = output.currentTime
        let playbackNow = smoothSync ? hostTime() : now
        // On macOS, each AVSampleBufferRenderSynchronizer.setRate call synchronously stalls CoreAudio for ~33–48 ms.
        // Wait briefly (up to 450 ms) if the very first video frame has a cold pipeline-compile latency spike (> 95 ms
        // audio headroom) so initial alignment locks directly onto steady-state latency with zero startup setRate calls.
        var waitingForColdVideoSettle = false
        if smoothSync, requiredHeadroom > 0, state.controller.revision == nil, let anchor,
            let newestEnd = buffers.entries.last?.end
        {
            let userOffsetTime = CMTime(seconds: userOffsetSeconds, preferredTimescale: 1_000_000_000)
            let rawStart = CMTimeSubtract(
                anchor.mediaTime(at: playbackNow + AudioSyncController.startLead), userOffsetTime)
            let available = CMTimeSubtract(newestEnd, rawStart).seconds
            if available.isFinite, available > 0.095 {
                let started = state.coldAnchorWaitStartedAt ?? playbackNow
                state.coldAnchorWaitStartedAt = started
                if playbackNow - started < 0.45 {
                    waitingForColdVideoSettle = true
                }
            }
            if !waitingForColdVideoSettle {
                state.coldAnchorWaitStartedAt = nil
                if available.isFinite, available < requiredHeadroom {
                    state.autoSafetyOffsetSeconds = min(0.060, max(0, requiredHeadroom - available))
                } else {
                    state.autoSafetyOffsetSeconds = 0
                }
            }
        } else if !smoothSync {
            state.coldAnchorWaitStartedAt = nil
            state.autoSafetyOffsetSeconds = 0
        }
        let effectiveOffsetSeconds = userOffsetSeconds + state.autoSafetyOffsetSeconds
        let offsetTime = CMTime(seconds: effectiveOffsetSeconds, preferredTimescale: 1_000_000_000)
        let bufferedHeadroom =
            (playback.isNumeric ? buffers.entries.last.map { CMTimeSubtract($0.end, playback).seconds } : nil)
        let preventSpeedup =
            smoothSync && requiredHeadroom > 0
            && (bufferedHeadroom.map { $0 < requiredHeadroom + 0.008 } ?? false)
        // A proposed alignment becomes the active clock only after playback is scheduled.
        var controller = state.controller
        let hardwareSmoothSync = smoothSync && requiredHeadroom > 0
        let action = controller.update(
            anchor: anchor, playbackTime: playback, now: playbackNow, offsetSeconds: effectiveOffsetSeconds,
            preventSpeedup: preventSpeedup,
            slewEntryThreshold: hardwareSmoothSync ? 0.045 : 0.015,
            slewExitThreshold: hardwareSmoothSync ? 0.010 : 0.004,
            canAlign: !waitingForColdVideoSettle
                && (anchor.map {
                    buffers.contains(
                        CMTimeSubtract($0.mediaTime(at: playbackNow + AudioSyncController.startLead), offsetTime))
                } ?? false))
        var alignment: (CMTime, Double)?
        switch action {
        case .pause:
            if trace {
                state.trace.pauses += 1
                Self.emitTrace(
                    String(
                        format: "PLAYGLIDE_AUDIO_EVENT kind=pause now=%.3f rxAgeMs=%.1f anchorNil=%@",
                        playbackNow, (playbackNow - state.lastReceived) * 1000, anchor == nil ? "true" : "false"))
            }
            resetPlayback(&state, clearBuffers: false)
        case .align(let time, let hostTime):
            if trace {
                state.trace.aligns += 1
                let availMs =
                    buffers.entries.last.map { CMTimeSubtract($0.end, time).seconds * 1000 } ?? -999
                Self.emitTrace(
                    String(
                        format: "PLAYGLIDE_AUDIO_EVENT kind=align now=%.3f pts=%.4f availMs=%.2f"
                            + " autoSafeMs=%.2f outLatMs=%.2f",
                        playbackNow, time.seconds, availMs, state.autoSafetyOffsetSeconds * 1000,
                        outputLatency * 1000))
            }
            if state.controller.rate > 0 { resetPlayback(&state, clearBuffers: false) }
            state.nextSequence = state.buffers.entries.first?.sequence ?? 0
            alignment = (time, hostTime)
        case .rate(let rate):
            if trace {
                state.trace.rateCalls += 1
                Self.emitTrace(
                    String(
                        format: "PLAYGLIDE_AUDIO_EVENT kind=rate now=%.3f rate=%.4f errMs=%.2f"
                            + " filtMs=%.2f headroomMs=%.2f",
                        playbackNow, rate, (controller.errorSeconds ?? 0) * 1000,
                        (controller.filteredErrorSeconds ?? 0) * 1000, (bufferedHeadroom ?? -999) * 1000))
            }
            // Anchor rate slews to the freshly sampled (media, host) pair; passing invalid times stalls
            // AVSampleBufferRenderSynchronizer's timebase by ~21 ms per call on macOS (R8).
            if playback.isNumeric {
                output.setRate(
                    rate, time: playback,
                    hostTime: CMTime(seconds: playbackNow, preferredTimescale: 1_000_000_000))
            } else {
                output.setRate(rate, time: .invalid, hostTime: .invalid)
            }
        case .none: break
        }
        let fastPath = FrameMailbox.fastPathEnabled
        guard let anchor, controller.rate > 0 else {
            state.controller = controller
            if state.alignmentWaitStartedAt != nil { finishAlignmentWait(&state, at: playbackNow, failed: true) }
            let telemetry = PublishedAudioTelemetry(
                status: AppText("等待音频与视频呈现", "Waiting for audio and video"), rate: 0, muted: controls.muted,
                volume: controls.clampedVolume, offsetMilliseconds: controls.clampedOffsetMilliseconds)
            if !fastPath || state.lastTelemetry != telemetry || state.lastTelemetryError != nil
                || playbackNow - state.lastTelemetryTime >= 0.05
            {
                state.lastTelemetry = telemetry
                state.lastTelemetryError = nil
                state.lastTelemetryTime = playbackNow
                mailbox.mutate(generation) {
                    $0.audioStatus = telemetry.status
                    $0.audioRate = telemetry.rate
                    $0.audioSyncErrorMilliseconds = nil
                    $0.audioMuted = telemetry.muted
                    $0.audioVolume = telemetry.volume
                    $0.audioOffsetMilliseconds = telemetry.offsetMilliseconds
                }
            }
            return (fellBackToDefault, nil)
        }
        let start = alignment?.0 ?? playback
        // Keep the renderer fed relative to both the target video anchor and the active audio playback cursor:
        // when video latency temporarily spikes (+30..+70 ms) while audio stays smoothly at 1.0x, computing
        // horizon solely from `anchor` shrinks enqueued headroom to `80 ms - err` and starves FigAudioQueue
        // below hardware output latency. Each sample still plays strictly at its own PTS on the timebase.
        let anchorHorizon = CMTimeSubtract(anchor.mediaTime(at: max(playbackNow, hostTime()) + 0.08), offsetTime)
        let playbackHorizon = CMTimeAdd(playback, CMTime(seconds: 0.08, preferredTimescale: 1_000_000_000))
        let horizon =
            alignment == nil && playback.isNumeric ? CMTimeMaximum(anchorHorizon, playbackHorizon) : anchorHorizon
        var enqueuedCount = 0
        for entry in state.buffers.entries where entry.sequence >= state.nextSequence {
            if CMTimeCompare(entry.end, start) <= 0 {
                if alignment == nil, trace {
                    state.trace.lateSkips += 1
                    Self.emitTrace(
                        String(
                            format: "PLAYGLIDE_AUDIO_EVENT kind=lateSkip now=%.3f entryEnd=%.4f start=%.4f lateMs=%.2f",
                            playbackNow, entry.end.seconds, start.seconds,
                            CMTimeSubtract(start, entry.end).seconds * 1000))
                }
                state.nextSequence = entry.sequence + 1
                continue
            }
            guard CMTimeCompare(entry.time, horizon) <= 0, output.isReady else { break }
            guard entry.payload.enqueue(to: output, at: entry.time) else {
                let payload = failLocked(
                    AppText("无法构建采集卡音频播放缓冲", "Could not create the capture audio playback buffer."),
                    state: &state, aligning: alignment != nil)
                return (false, payload)
            }
            enqueuedCount += 1
            state.lastEnqueuedEnd = entry.end
            state.nextSequence = entry.sequence + 1
        }
        if trace {
            state.trace.enqueuedInWindow += enqueuedCount
            if let bufferedHeadroom {
                state.trace.minHeadroomMs = min(state.trace.minHeadroomMs, bufferedHeadroom * 1000)
                state.trace.maxHeadroomMs = max(state.trace.maxHeadroomMs, bufferedHeadroom * 1000)
            }
            if playback.isNumeric, state.lastEnqueuedEnd.isNumeric {
                let enqHeadroomMs = CMTimeSubtract(state.lastEnqueuedEnd, playback).seconds * 1000
                state.trace.minEnqueuedHeadroomMs = min(state.trace.minEnqueuedHeadroomMs, enqHeadroomMs)
            }
            if let err = controller.errorSeconds {
                state.trace.minErrorMs = min(state.trace.minErrorMs, err * 1000)
                state.trace.maxErrorMs = max(state.trace.maxErrorMs, err * 1000)
            }
            if state.trace.lastSummaryHost == 0 { state.trace.lastSummaryHost = playbackNow }
            if playbackNow - state.trace.lastSummaryHost >= 1.0 {
                let t = state.trace
                let f = { (v: Double) -> String in v.isFinite ? String(format: "%.2f", v) : "-" }
                Self.emitTrace(
                    "PLAYGLIDE_AUDIO_TRACE t=\(String(format: "%.2f", playbackNow))"
                        + " pktMs=\(f(t.lastPacketDurationMs))"
                        + " rx=\(t.receivedInWindow) enq=\(t.enqueuedInWindow)"
                        + " gapUs=[\(f(t.minGapUs)),\(f(t.maxGapUs))]"
                        + " headMs=[\(f(t.minHeadroomMs)),\(f(t.maxHeadroomMs))]"
                        + " enqHeadMinMs=\(f(t.minEnqueuedHeadroomMs))"
                        + " errMs=[\(f(t.minErrorMs)),\(f(t.maxErrorMs))]"
                        + " filtMs=\(f((controller.filteredErrorSeconds ?? .nan) * 1000))"
                        + " rate=\(String(format: "%.4f", controller.rate))"
                        + " autoSafeMs=\(String(format: "%.1f", state.autoSafetyOffsetSeconds * 1000))"
                        + " outLatMs=\(String(format: "%.1f", outputLatency * 1000))"
                        + " lateSkips=\(t.lateSkips) rateCalls=\(t.rateCalls) flushes=\(t.automaticFlushes)"
                        + " pauses=\(t.pauses) aligns=\(t.aligns)"
                )
                state.trace.resetWindow(at: playbackNow)
            }
        }
        if let (time, hostTime) = alignment {
            guard enqueuedCount > 0 else {
                let started = state.alignmentWaitStartedAt ?? now
                state.alignmentWaitStartedAt = started
                let telemetry = PublishedAudioTelemetry(
                    status: AppText("等待音频输出", "Waiting for audio output"), rate: 0, muted: controls.muted,
                    volume: controls.clampedVolume, offsetMilliseconds: controls.clampedOffsetMilliseconds)
                state.lastTelemetry = telemetry
                state.lastTelemetryError = nil
                state.lastTelemetryTime = now
                mailbox.mutate(generation) {
                    $0.audioStatus = telemetry.status
                    $0.audioRate = telemetry.rate
                    $0.audioSyncErrorMilliseconds = nil
                    $0.audioAlignmentWaitMilliseconds = (now - started) * 1000
                    $0.audioMuted = telemetry.muted
                    $0.audioVolume = telemetry.volume
                    $0.audioOffsetMilliseconds = telemetry.offsetMilliseconds
                }
                return (fellBackToDefault, nil)
            }
            if let error = output.failure {
                if recoverDefaultOutputContinuously, state.appliedOutputUID == nil {
                    state.defaultOutputFailureCount += 1
                    resetPlayback(&state, clearBuffers: false)
                    state.playback = nil
                    state.appliedOutputIdentity = nil
                    let backoffIndex = min(
                        Self.defaultOutputRetryBackoffSeconds.count - 1,
                        max(0, state.defaultOutputFailureCount - 1))
                    state.defaultOutputRetryAfter = now + Self.defaultOutputRetryBackoffSeconds[backoffIndex]
                    publishRecoveryWaitingStatus(state: &state, controls: controls, now: now)
                    return (false, nil)
                }
                let payload = failLocked(
                    AppText("音频播放失败：\(error.chinese)", "Audio playback failed: \(error.english)"),
                    state: &state, aligning: true)
                return (false, payload)
            }
            output.setRate(1, time: time, hostTime: CMTime(seconds: hostTime, preferredTimescale: 1_000_000_000))
            finishAlignmentWait(&state, at: now)
        }
        state.controller = controller
        if controller.rate > 0, output.failure == nil {
            state.defaultOutputFailureCount = 0
            state.defaultOutputRetryAfter = 0
        }
        let status =
            controls.muted
            ? AppText("按视频呈现同步播放（已静音）", "Synced to video (muted)") : AppText("按视频呈现同步播放", "Synced to video")
        let telemetry = PublishedAudioTelemetry(
            status: status, rate: controller.rate, muted: controls.muted,
            volume: controls.clampedVolume, offsetMilliseconds: controls.clampedOffsetMilliseconds)
        let errorChanged: Bool
        switch (state.lastTelemetryError, controller.errorSeconds) {
        case (nil, nil): errorChanged = false
        case (let old?, let current?): errorChanged = abs(old - current) >= 0.0001
        default: errorChanged = true
        }
        if !fastPath || enqueuedCount > 0 || alignment != nil || state.lastTelemetry != telemetry
            || errorChanged || now - state.lastTelemetryTime >= 0.05
        {
            state.lastTelemetry = telemetry
            state.lastTelemetryError = controller.errorSeconds
            state.lastTelemetryTime = now
            mailbox.mutate(generation) {
                if enqueuedCount > 0 { $0.audioEnqueued += enqueuedCount }
                if alignment != nil { $0.audioResyncs += 1 }
                $0.audioStatus = telemetry.status
                $0.audioRate = telemetry.rate
                $0.audioSyncErrorMilliseconds = controller.errorSeconds.map { $0 * 1000 }
                $0.audioMuted = telemetry.muted
                $0.audioVolume = telemetry.volume
                $0.audioOffsetMilliseconds = telemetry.offsetMilliseconds
            }
        }
        return (fellBackToDefault, nil)
    }

    private func publishRecoveryWaitingStatus(
        state: inout State, controls: AudioPlaybackControls, now: Double
    ) {
        let status = AppText("等待系统音频输出恢复…", "Waiting for audio output to recover…")
        let telemetry = PublishedAudioTelemetry(
            status: status, rate: 0, muted: controls.muted,
            volume: controls.clampedVolume, offsetMilliseconds: controls.clampedOffsetMilliseconds)
        if state.lastTelemetry != telemetry || state.lastTelemetryError != nil {
            state.lastTelemetry = telemetry
            state.lastTelemetryError = nil
            state.lastTelemetryTime = now
            mailbox.mutate(generation) {
                $0.audioStatus = status
                $0.audioRate = 0
                $0.audioSyncErrorMilliseconds = nil
                $0.audioMuted = telemetry.muted
                $0.audioVolume = telemetry.volume
                $0.audioOffsetMilliseconds = telemetry.offsetMilliseconds
            }
        }
    }

    private func finishAlignmentWait(_ value: inout State, at now: Double, failed: Bool = false) {
        let started = value.alignmentWaitStartedAt
        value.alignmentWaitStartedAt = nil
        guard started != nil || failed else { return }
        mailbox.mutate(generation) {
            if let started { $0.audioAlignmentWaitMilliseconds = (now - started) * 1000 }
            if failed { $0.audioAlignmentFailures += 1 }
        }
    }

    private func resetPlayback(_ value: inout State, clearBuffers: Bool) {
        if value.alignmentWaitStartedAt != nil { finishAlignmentWait(&value, at: hostTime()) }
        value.playback?.setRate(0, time: .invalid, hostTime: .invalid)
        value.playback?.flush()
        value.controller = AudioSyncController()
        value.coldAnchorWaitStartedAt = nil
        value.lastEnqueuedEnd = .invalid
        value.autoSafetyOffsetSeconds = 0
        if clearBuffers { value.buffers.removeAll() }
        value.nextSequence = value.buffers.entries.first?.sequence ?? 0
    }

    private func failLocked(_ message: AppText, state value: inout State, aligning: Bool = false) -> FailPayload {
        if aligning || value.alignmentWaitStartedAt != nil {
            finishAlignmentWait(&value, at: hostTime(), failed: true)
        }
        resetPlayback(&value, clearBuffers: true)
        value.active = false
        value.hasPumpQueue = false
        value.routeCheckInFlight = false
        let timer = value.timer
        value.timer = nil
        let playback = value.playback
        value.playback = nil
        mailbox.mutate(generation) {
            $0.audioStatus = message
            $0.audioRate = 0
            $0.audioSyncErrorMilliseconds = nil
        }
        return FailPayload(message: message, timer: timer, playback: playback)
    }

    private func finishFailureOffLock(_ payload: FailPayload) {
        let observer = routeObserver.withLock { current -> CoreAudioOutputObserver? in
            let existing = current
            current = nil
            return existing
        }
        observer?.stop()
        payload.timer?.cancel()
        if let playback = payload.playback {
            playback.setRate(0, time: .invalid, hostTime: .invalid)
            playback.flush()
        }
        failure(payload.message)
    }

    func stop() {
        let observer = routeObserver.withLock { current -> CoreAudioOutputObserver? in
            let existing = current
            current = nil
            return existing
        }
        observer?.stop()
        let (timer, playback, alignmentStartedAt) = state.withLock {
            state -> ((any DispatchSourceTimer)?, (any CaptureAudioPlayback)?, Double?) in
            state.active = false
            state.hasPumpQueue = false
            state.routeCheckInFlight = false
            state.defaultOutputFailureCount = 0
            state.defaultOutputRetryAfter = 0
            let existingTimer = state.timer
            state.timer = nil
            let existingPlayback = state.playback
            state.playback = nil
            let startedAt = state.alignmentWaitStartedAt
            state.alignmentWaitStartedAt = nil
            state.controller = AudioSyncController()
            state.coldAnchorWaitStartedAt = nil
            state.lastEnqueuedEnd = .invalid
            state.autoSafetyOffsetSeconds = 0
            state.buffers.removeAll()
            state.nextSequence = 0
            return (existingTimer, existingPlayback, startedAt)
        }
        // Teardown timer and CoreAudio/AVSampleBufferRenderSynchronizer off-lock to prevent priority inversion.
        timer?.cancel()
        if let playback {
            playback.setRate(0, time: .invalid, hostTime: .invalid)
            playback.flush()
        }
        let stopNow = alignmentStartedAt != nil ? hostTime() : 0
        mailbox.mutate(generation) {
            if let alignmentStartedAt {
                $0.audioAlignmentWaitMilliseconds = (stopNow - alignmentStartedAt) * 1000
            }
            $0.audioStatus = AppText("已停止", "Stopped")
            $0.audioRate = 0
        }
    }
}

/// Event-driven CoreAudio output route and device-parameter observer. All HAL queries run on its dedicated
/// background queue so real-time audio locks never block on `coreaudiod` IPC.
final class CoreAudioOutputObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.playglide.audio.route", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let onChange: @Sendable (Bool) -> Void
    private var active = false
    private var observedDeviceID: AudioObjectID?
    private var observedStreamID: AudioStreamID?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var deviceParamListener: AudioObjectPropertyListenerBlock?
    private var streamLatencyListener: AudioObjectPropertyListenerBlock?

    init(onChange: @escaping @Sendable (Bool) -> Void) {
        self.onChange = onChange
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        stop()
    }

    func start(observingDeviceID deviceID: AudioObjectID?) {
        queue.async { [weak self] in
            guard let self, !self.active else { return }
            self.active = true
            let handler = self.onChange
            let defaultBlock: AudioObjectPropertyListenerBlock = { _, _ in
                NotificationCenter.default.post(name: .playGlideAudioOutputDevicesDidChange, object: nil)
                handler(false)
            }
            let devicesBlock: AudioObjectPropertyListenerBlock = { _, _ in
                NotificationCenter.default.post(name: .playGlideAudioOutputDevicesDidChange, object: nil)
                handler(true)
            }
            self.defaultOutputListener = defaultBlock
            self.devicesListener = devicesBlock
            var defaultAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var devicesAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &defaultAddress, self.queue, defaultBlock)
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &devicesAddress, self.queue, devicesBlock)
            self.attachDeviceListenersLocked(deviceID)
        }
    }

    func observeDevice(_ deviceID: AudioObjectID?) {
        queue.async { [weak self] in
            guard let self, self.active else { return }
            self.attachDeviceListenersLocked(deviceID)
        }
    }

    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            stopLocked()
        } else {
            queue.sync {
                stopLocked()
            }
        }
    }

    private func stopLocked() {
        guard active else { return }
        active = false
        detachDeviceListenersLocked()
        if let defaultOutputListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue, defaultOutputListener)
            self.defaultOutputListener = nil
        }
        if let devicesListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue, devicesListener)
            self.devicesListener = nil
        }
    }

    /// Property addresses attached to the active CoreAudio output device so hardware/Bluetooth
    /// profile switches (e.g. A2DP <-> HFP) trigger immediate latency re-query (AudioHardwareBase.h:750, 753).
    static let observedDevicePropertyAddresses: [AudioObjectPropertyAddress] = [
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyLatency,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertySafetyOffset,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain),
    ]

    private func attachDeviceListenersLocked(_ deviceID: AudioObjectID?) {
        guard observedDeviceID != deviceID else { return }
        detachDeviceListenersLocked()
        guard let deviceID, deviceID != AudioObjectID(kAudioObjectUnknown) else { return }
        let handler = onChange
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            handler(false)
        }
        deviceParamListener = block
        observedDeviceID = deviceID
        for var address in Self.observedDevicePropertyAddresses {
            AudioObjectAddPropertyListenerBlock(deviceID, &address, queue, block)
        }
        // Also observe first output stream latency (AudioHardwareBase.h:1094, 1124).
        var streamsAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var streamsSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(deviceID, &streamsAddress, 0, nil, &streamsSize) == noErr,
            streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size)
        {
            var streams = [AudioStreamID](repeating: 0, count: Int(streamsSize) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(deviceID, &streamsAddress, 0, nil, &streamsSize, &streams) == noErr,
                let firstStream = streams.first, firstStream != AudioObjectID(kAudioObjectUnknown)
            {
                let streamBlock: AudioObjectPropertyListenerBlock = { _, _ in
                    handler(false)
                }
                observedStreamID = firstStream
                streamLatencyListener = streamBlock
                var streamLatencyAddress = AudioObjectPropertyAddress(
                    mSelector: kAudioStreamPropertyLatency,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain)
                AudioObjectAddPropertyListenerBlock(firstStream, &streamLatencyAddress, queue, streamBlock)
            }
        }
    }

    private func detachDeviceListenersLocked() {
        if let streamID = observedStreamID, let streamBlock = streamLatencyListener {
            var streamLatencyAddress = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyLatency,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(streamID, &streamLatencyAddress, queue, streamBlock)
        }
        observedStreamID = nil
        streamLatencyListener = nil
        guard let deviceID = observedDeviceID, let block = deviceParamListener else {
            observedDeviceID = nil
            deviceParamListener = nil
            return
        }
        for var address in Self.observedDevicePropertyAddresses {
            AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue, block)
        }
        observedDeviceID = nil
        deviceParamListener = nil
    }
}

/// Kept behind an injectable boundary so synchronization tests never open an audio output device.
protocol CaptureAudioPlayback: AnyObject {
    var currentTime: CMTime { get }
    var isReady: Bool { get }
    var failure: AppText? { get }
    var outputLatencySeconds: Double { get }
    func setRate(_ rate: Float, time: CMTime, hostTime: CMTime)
    func setGain(volume: Float, muted: Bool)
    func setOutputDevice(uniqueID: String?)
    func updateOutputLatency(_ seconds: Double)
    func consumeAutomaticFlush() -> Bool
    func enqueue(_ buffer: CMSampleBuffer)
    func flush()
}

extension CaptureAudioPlayback {
    var outputLatencySeconds: Double { 0 }
    func updateOutputLatency(_ seconds: Double) {}
}

final class SampleBufferAudioPlayback: CaptureAudioPlayback {
    private final class FlushFlag: Sendable {
        let value = Mutex(false)
    }
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let flushedAutomatically = FlushFlag()
    private var flushObserver: (any NSObjectProtocol)?
    private(set) var outputLatencySeconds: Double

    init() {
        outputLatencySeconds = 0
        synchronizer.addRenderer(renderer)
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        renderer.audioTimePitchAlgorithm = .varispeed
        let flag = flushedAutomatically
        flushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: renderer, queue: nil
        ) { _ in
            flag.value.withLock { $0 = true }
        }
    }

    deinit {
        if let flushObserver { NotificationCenter.default.removeObserver(flushObserver) }
    }

    var currentTime: CMTime { synchronizer.currentTime() }
    var isReady: Bool { renderer.isReadyForMoreMediaData }
    var failure: AppText? {
        renderer.status == .failed
            ? renderer.error.map { AppText(error: $0) } ?? AppText("系统音频输出不可用", "System audio output is unavailable.")
            : nil
    }
    func setRate(_ rate: Float, time: CMTime, hostTime: CMTime) {
        synchronizer.setRate(rate, time: time, atHostTime: hostTime)
    }
    func setGain(volume: Float, muted: Bool) {
        let clamped = volume.isFinite ? min(1, max(0, volume)) : 1
        if renderer.volume != clamped { renderer.volume = clamped }
        if renderer.isMuted != muted { renderer.isMuted = muted }
    }
    func setOutputDevice(uniqueID: String?) {
        if renderer.audioOutputDeviceUniqueID != uniqueID {
            renderer.audioOutputDeviceUniqueID = uniqueID
        }
    }
    func updateOutputLatency(_ seconds: Double) {
        if seconds.isFinite {
            outputLatencySeconds = min(0.25, max(0, seconds))
        }
    }
    func consumeAutomaticFlush() -> Bool {
        flushedAutomatically.value.withLock {
            let value = $0
            $0 = false
            return value
        }
    }
    func enqueue(_ buffer: CMSampleBuffer) { renderer.enqueue(buffer) }
    func flush() { renderer.flush() }
}
