import CoreMedia
import CoreVideo
import Foundation
import Metal
import Synchronization
import VideoToolbox

/// Automatic 1440p/4K 2× path (`PLAYGLIDE_HYBRID_VT=0` disables): originals keep their native size; each midpoint comes from VT
/// low-latency interpolation of downscaled copies, upscaled with Catmull-Rom, and pixels that are
/// unchanged between the sources take the source value so static detail stays native and does not flicker.
/// Confined to FrameProcessor's actor; the native VT call is awaited by the actor itself.
final class HybridInterpolator {
    /// Controls moving-region 4K/1440p high-frequency detail recovery and overshoot-clamped CAS sharpening.
    /// Default `.detail` runs 16×16 media-engine motion estimation in parallel with VT 1080p and applies light
    /// CAS (`0.10`) on moving pixels; `PLAYGLIDE_HYBRID_DETAIL=none` disables both for A/B runs.
    enum DetailMode: String, Sendable {
        case none
        case cas
        case detail
        case detailOnly = "detail-only"

        static let configured =
            Self(rawValue: ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_DETAIL"] ?? "") ?? .cas
        private static let configuredSharpen: Float? = {
            guard let raw = Float(ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_SHARPEN"] ?? ""),
                raw.isFinite
            else { return nil }
            return min(max(raw, 0), 0.25)
        }()

        var usesMotion: Bool { self == .detail || self == .detailOnly }
        var sharpenStrength: Float {
            switch self {
            case .cas:
                return Self.configuredSharpen ?? 0.14
            case .detail:
                return Self.configuredSharpen ?? 0.10
            case .none, .detailOnly:
                return 0
            }
        }
    }

    /// Media-engine motion estimation timestamps for separating overlapping ME work from VT wait time.
    struct MotionTiming: Sendable, Equatable {
        let startedAt: Double
        let backwardFinishedAt: Double
        let forwardFinishedAt: Double?
    }

    /// Hardware motion vectors estimated concurrently with VT on the media engine.
    /// `backward` maps `B → A` (always computed in detail mode); `forward` maps `A → B` when bidirectional
    /// occlusion estimation is enabled (`PLAYGLIDE_HYBRID_BIDIR != "0"`).
    struct MotionFields: Sendable {
        let backward: CVReadOnlyPixelBuffer
        let forward: CVReadOnlyPixelBuffer?
        let timing: MotionTiming?

        init(
            backward: CVReadOnlyPixelBuffer,
            forward: CVReadOnlyPixelBuffer?,
            timing: MotionTiming? = nil
        ) {
            self.backward = backward
            self.forward = forward
            self.timing = timing
        }
    }

    /// Progressive thread-safe handle for concurrent media-engine motion estimation (`B → A` then `A → B`).
    /// Exposes `.value` for full completion and `wait(budget:)` for bounded presentation-deadline waiting
    /// that gracefully degrades to an already-ready backward field or pure VT midpoint (`nil`) on timeout.
    final class MotionEstimationHandle: Sendable {
        private struct State: Sendable {
            var startedAt: Double?
            var backward: CVReadOnlyPixelBuffer?
            var backwardFinishedAt: Double?
            var forward: CVReadOnlyPixelBuffer?
            var forwardFinishedAt: Double?
            var finished = false
            typealias Waiter = (
                continuation: CheckedContinuation<MotionFields?, Never>, timeout: Task<Void, Never>?
            )
            var waiters: [UUID: Waiter] = [:]

            var currentBest: MotionFields? {
                guard let backward else { return nil }
                let timing = startedAt.flatMap { start in
                    backwardFinishedAt.map { backwardEnd in
                        MotionTiming(
                            startedAt: start, backwardFinishedAt: backwardEnd,
                            forwardFinishedAt: forwardFinishedAt)
                    }
                }
                return MotionFields(backward: backward, forward: forward, timing: timing)
            }
        }

        let sessionEpoch: UInt64
        let pairID: UInt64
        private let state = Mutex(State())
        private let taskBox = Mutex<Task<MotionFields?, Never>?>(nil)

        init(
            sessionEpoch: UInt64 = 0,
            pairID: UInt64 = 0,
            operation: @escaping @Sendable (MotionEstimationHandle) async -> Void
        ) {
            self.sessionEpoch = sessionEpoch
            self.pairID = pairID
            let task = Task { () -> MotionFields? in
                await operation(self)
                return self.markFinished()
            }
            taskBox.withLock { $0 = task }
        }

        func recordBackward(_ buffer: CVReadOnlyPixelBuffer, startedAt: Double, finishedAt: Double) {
            state.withLock {
                $0.startedAt = startedAt
                $0.backward = buffer
                $0.backwardFinishedAt = finishedAt
            }
        }

        func recordForward(_ buffer: CVReadOnlyPixelBuffer, finishedAt: Double) {
            state.withLock {
                $0.forward = buffer
                $0.forwardFinishedAt = finishedAt
            }
        }

        @discardableResult
        func markFinished() -> MotionFields? {
            let (result, waiters) = state.withLock {
                state -> (
                    MotionFields?,
                    [(continuation: CheckedContinuation<MotionFields?, Never>, timeout: Task<Void, Never>?)]
                ) in
                state.finished = true
                let result = state.currentBest
                let waiters = Array(state.waiters.values)
                state.waiters.removeAll(keepingCapacity: false)
                return (result, waiters)
            }
            taskBox.withLock { $0 = nil }
            for waiter in waiters {
                waiter.timeout?.cancel()
                waiter.continuation.resume(returning: result)
            }
            return result
        }

        var isFinished: Bool { state.withLock(\.finished) }
        var currentBest: MotionFields? { state.withLock(\.currentBest) }

        var value: MotionFields? {
            get async {
                let task = taskBox.withLock { $0 }
                if let task { return await task.value }
                return currentBest
            }
        }

        /// Waits up to `budget` seconds for full motion estimation to finish; if the deadline expires first,
        /// immediately returns the best available partial field (`backward`-only or `nil`) without blocking.
        func wait(budget seconds: Double) async -> MotionFields? {
            let immediate: (done: Bool, best: MotionFields?) = state.withLock { ($0.finished, $0.currentBest) }
            if immediate.done || !seconds.isFinite || seconds <= 0 {
                return immediate.best
            }
            let waiterID = UUID()
            let timeoutNanos = UInt64(min(seconds, 1.0) * 1_000_000_000)
            return await withCheckedContinuation { continuation in
                let registered = state.withLock { state -> (finished: Bool, best: MotionFields?) in
                    if state.finished { return (true, state.currentBest) }
                    state.waiters[waiterID] = (continuation, nil)
                    return (false, nil)
                }
                if registered.finished {
                    continuation.resume(returning: registered.best)
                    return
                }
                let timeoutTask = Task { [self] in
                    try? await Task.sleep(nanoseconds: timeoutNanos)
                    guard !Task.isCancelled else { return }
                    let timedOut = self.state.withLock {
                        state -> (CheckedContinuation<MotionFields?, Never>, MotionFields?)? in
                        guard let pending = state.waiters.removeValue(forKey: waiterID) else { return nil }
                        return (pending.continuation, state.currentBest)
                    }
                    if let (pending, best) = timedOut {
                        pending.resume(returning: best)
                    }
                }
                let alreadyFinished = state.withLock { state -> Bool in
                    guard var entry = state.waiters[waiterID] else { return true }
                    entry.timeout = timeoutTask
                    state.waiters[waiterID] = entry
                    return false
                }
                if alreadyFinished {
                    timeoutTask.cancel()
                }
            }
        }
    }

    private struct HybridPipelines: Sendable {
        let loadedFromPrecompiledMetallib: Bool
        let shrinkLuma: any MTLComputePipelineState
        let shrinkChroma: any MTLComputePipelineState
        let selectMotion: any MTLComputePipelineState
        let selectMotionBidir: any MTLComputePipelineState
        let selectMotionSampleMid: any MTLComputePipelineState
        let selectMotionBidirSampleMid: any MTLComputePipelineState
        let mergeNV12: any MTLComputePipelineState
        let mergeBGRA: any MTLComputePipelineState
        let mergeDetailNV12: any MTLComputePipelineState
        let mergeDetailBGRA: any MTLComputePipelineState
        let mergeNV12Out: any MTLComputePipelineState
        let mergeDetailNV12Out: any MTLComputePipelineState
        let mergeNV12Out2x: any MTLComputePipelineState
        let mergeDetailNV12Out2x: any MTLComputePipelineState
    }

    private static let pipelineCache = Mutex<[UInt64: HybridPipelines]>([:])

    static let lazyResourcesEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_LAZY_RESOURCES"] != "0"
    /// Contrast-gated background motion borrowing around static high-contrast HUD text
    /// (`PLAYGLIDE_HYBRID_HUD_DEHALO=0` opts out for A/B rollback).
    static let hudDehaloEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_HUD_DEHALO"] != "0"
    /// Fuse hybrid midpoint composition directly into the 10-bit `MTLFXSpatialScaler` input texture on one
    /// `MTLCommandBuffer` (`PLAYGLIDE_SPATIAL_DEFERRED_COMPOSE=0` restores eager 420v round-trip for A/B rollback).
    static let spatialDeferredComposeEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_SPATIAL_DEFERRED_COMPOSE"] != "0"
    /// Fallback to the ready VT midpoint instead of holding the previous original frame if deferred hybrid
    /// texture mapping fails (`PLAYGLIDE_DEFERRED_FALLBACK_MIDPOINT=0` restores previous-frame placeholder).
    static let deferredFallbackMidpointEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_DEFERRED_FALLBACK_MIDPOINT"] != "0"
    /// Use IEEE-754 exponent bit-mask checks for motion vectors so Metal's default fast-math mode cannot
    /// optimize `isfinite()` away (`PLAYGLIDE_SHADER_SAFE_FINITE=0` restores legacy `isfinite` for A/B).
    static let shaderSafeFiniteEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_SHADER_SAFE_FINITE"] != "0"
    /// Precompute hybrid `selectMotion` asynchronously into a bounded 3-slot Metal texture pool synced via
    /// `MTLSharedEvent` so the display link callback skips compute work (`PLAYGLIDE_PRECOMPUTE_MOTION_DETAIL=0`
    /// opts out for A/B rollback).
    static let precomputeMotionDetailEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_PRECOMPUTE_MOTION_DETAIL"] != "0"
    /// Fuse CPU 2:1 NV12 luma and chroma downscale into a single parallel barrier and move 540p forward
    /// downscaling into the concurrent motion-estimation task (`PLAYGLIDE_FUSED_CPU_SHRINK=1`).
    static let fusedCPUShrinkEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_FUSED_CPU_SHRINK"] == "1"
    /// Preserve paired moving-detail sharpness on MetalFX Spatial 4K paths without disturbing static HUD
    /// (`PLAYGLIDE_SPATIAL_MOVING_DETAIL=0` opts out for A/B rollback).
    static let spatialMovingDetailEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_SPATIAL_MOVING_DETAIL"] != "0"
    /// Protect fast-moving small icons crossing smooth static backgrounds via local 3×3 envelope
    /// breakout gating without degrading high-contrast static text (`PLAYGLIDE_HYBRID_ICON_ENVELOPE=0` opts out).
    static let iconEnvelopeEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_ICON_ENVELOPE"] != "0"
    /// Modulate midpoint CAS inversely with motion-detail confidence `(1 - 0.65 * conf)` so occlusion fallback
    /// regions match native 4K sharpness without over-sharpening recovered moving detail (`PLAYGLIDE_ADAPTIVE_CAS=0`
    /// opts out for A/B rollback).
    static let adaptiveCASEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_ADAPTIVE_CAS"] != "0"
    /// Unconditionally enforce forward-backward cycle consistency (including bilateral collapse on symmetric-error
    /// periodic textures such as fences and grass; `PLAYGLIDE_STRICT_FB_CONSISTENCY=0` opts out for A/B rollback).
    static let strictFBConsistencyEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_STRICT_FB_CONSISTENCY"] != "0"
    /// Cap post-VT wait on concurrent media-engine motion estimation to the remaining midpoint scheduling budget
    /// (`PLAYGLIDE_BOUNDED_ME_WAIT=0` opts out for A/B rollback; falls back to ready backward ME or pure VT).
    static let boundedMotionWaitEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_BOUNDED_ME_WAIT"] != "0"
    /// Align 4:2:0 chroma siting and skip redundant 1:1 luma/chroma difference taps when `low == input`
    /// (`PLAYGLIDE_IDENTITY_HYBRID_SITING_FIX=0` opts out for A/B rollback).
    static let identityHybridSitingFixEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_IDENTITY_HYBRID_SITING_FIX"] != "0"
    /// Align VideoToolbox motion-vector UV lookups to padded macroblock dimensions (`ceil(H/blockPx) * blockPx`)
    /// so non-16-aligned heights like 1080p (`120×68`) and 540p (`60×34`) map without vertical drift
    /// (`PLAYGLIDE_MV_GRID_ALIGN=0` restores legacy unscaled UV lookup for A/B rollback).
    static let mvGridAlignEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_MV_GRID_ALIGN"] != "0"
    /// Zero out-of-bounds motion-warped UV samples and clamp CAS/RCAS taps to the active source rect
    /// (`PLAYGLIDE_MOTION_OOB_GUARD=0` opts out for A/B rollback).
    static let motionOOBGuardEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_MOTION_OOB_GUARD"] != "0"
    /// Enable Metal `.gather()` anti-ringing/bilateral chroma fetches, safe `identityLow` dead-code elimination,
    /// and 1:1 `previewCatmullRom` bypass (`PLAYGLIDE_SHADER_GATHER_OPT=0` opts out for A/B rollback).
    static let shaderGatherOptEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_SHADER_GATHER_OPT"] != "0"
    /// Use `MTLDispatchType.concurrent` compute encoders for disjoint luma/chroma or pair downscales
    /// (`PLAYGLIDE_CONCURRENT_SHRINK_ENCODER=0` restores serial compute encoding for A/B rollback).
    static let concurrentShrinkEncoderEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_CONCURRENT_SHRINK_ENCODER"] != "0"
    /// Pass `.currentBufferWillBeNextReferenceBuffer` on every sequential frame pair per SDK semantics so VT
    /// caches the current buffer's pyramid from pair 1 onward (`PLAYGLIDE_ME_NEXT_REF_HINT=0` restores legacy gating).
    static let meNextRefHintEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_ME_NEXT_REF_HINT"] != "0"
    /// Motion- and static-contrast-gated cleanup of false `lowStatic`/`staticW`/`strokeW` zero-crossing contours
    /// on smooth moving surfaces, opaque HUD bar hole prevention, and occlusion-aware HUD edge deghosting
    /// (`PLAYGLIDE_STATIC_CONTOUR_GUARD=0` opts out for A/B rollback).
    static let staticContourGuardEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_STATIC_CONTOUR_GUARD"] != "0"
    /// Suppress occlusion-halo CAS/RCAS amplification, grazing silhouette rim speckles in `strokeW`, and
    /// unverified one-sided chroma/luma detail artifacts (`PLAYGLIDE_HALO_SUPPRESS=0` opts out for A/B rollback).
    static let haloSuppressEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_HALO_SUPPRESS"] != "0"
    /// Seamlessly shift 4K `hd1080` VT interpolation from 1080p to 720p Flow Scale during fast camera pans
    /// (keeping 100% interpolated cadence, 1080p motion estimation, and 4K HUD/detail recovery;
    /// `PLAYGLIDE_ADAPTIVE_FLOW_SCALE=0` opts out for A/B rollback).
    static let adaptiveFlowScaleEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_ADAPTIVE_FLOW_SCALE"] != "0"
    static let adaptiveFlowScaleSize = VideoSize(width: 1280, height: 720)
    /// Rescues bounded small-to-medium moving structures (rotating minimap icons, 3rd-person character faces)
    /// blurred by 720p VT using diamond-refined bilateral 1080p matching and native 4K synthesis
    /// (`PLAYGLIDE_BILATERAL_FLOW_RESCUE=0` opts out for A/B rollback).
    static let bilateralFlowRescueEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_BILATERAL_FLOW_RESCUE"] != "0"
    /// Neutralizes Apple VTLowLatencyFrameInterpolation's vertical clamp-to-zero padding along top/bottom
    /// border rows on non-16-aligned 420v heights (e.g. 1920x1080) where Cb/Cr->0 produces green edges
    /// (`PLAYGLIDE_VT_BORDER_GUARD=0` opts out for A/B rollback). Serves as defense-in-depth for macOS 26,
    /// native 1080p capture, and any fallback away from 32-aligned 1920x1056.
    static let vtBorderGuardEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_VT_BORDER_GUARD"] != "0"
    /// On macOS 27+, align non-identity 1920x1080 VT interpolation buffers down to 32-aligned 1920x1056
    /// (`1920 % 32 == 0, 1056 % 32 == 0`) to eliminate Apple VT's 1080p vertical zero-padding green edge
    /// at the source (`badPx = 0`, ~1.5 ms faster on ANE, persisted in App Sandbox ANE cache at ~105 ms).
    /// Never applied on macOS 26 (requires exact 16:9) or identity 1080p capture (`PLAYGLIDE_VT_ALIGN_1056=0` opts out).
    static let vtAligned1080Enabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_VT_ALIGN_1056"] != "0"
    static let alignedHD1080Size = VideoSize(width: 1920, height: 1056)
    /// Fuse 32BGRA hybrid composition (used by ScreenCaptureKit window capture) directly
    /// into the Metal preview render pass, avoiding full-frame 32BGRA intermediate write/readback and
    /// synchronous `waitUntilCompleted()` (`PLAYGLIDE_DEFERRED_BGRA=0` opts out for A/B rollback).
    static let deferredBGRAComposeEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_DEFERRED_BGRA"] != "0"

    let input: VideoSize
    let low: VideoSize
    let multiplier: Int
    let detailMode: DetailMode
    let reusedCompiledPipelines: Bool
    var loadedFromPrecompiledMetallib: Bool { pipelines.loadedFromPrecompiledMetallib }
    var hasMotionEstimation: Bool { motionSession != nil }
    var supportsAdaptiveFlowScale: Bool {
        fastSession != nil && fastSourcePool != nil && fastDestinationPool != nil
    }
    var adaptiveFastSession: VTFrameProcessor? { fastSession }
    let session = VTFrameProcessor()
    private let fastSession: VTFrameProcessor?
    private let fastSourcePool: PixelBufferPool?
    private let fastDestinationPool: PixelBufferPool?
    private let motionSession: VTMotionEstimationSession?
    private let forwardMotionSession: VTMotionEstimationSession?
    let motionSize: VideoSize
    private let forwardMotionSize: VideoSize
    private let selectSize: VideoSize
    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipelines: HybridPipelines
    private var shrinkLuma: any MTLComputePipelineState { pipelines.shrinkLuma }
    private var shrinkChroma: any MTLComputePipelineState { pipelines.shrinkChroma }
    private var selectMotion: any MTLComputePipelineState { pipelines.selectMotion }
    private var selectMotionBidir: any MTLComputePipelineState { pipelines.selectMotionBidir }
    private var selectMotionSampleMid: any MTLComputePipelineState { pipelines.selectMotionSampleMid }
    private var selectMotionBidirSampleMid: any MTLComputePipelineState { pipelines.selectMotionBidirSampleMid }
    private var mergeNV12: any MTLComputePipelineState { pipelines.mergeNV12 }
    private var mergeBGRA: any MTLComputePipelineState { pipelines.mergeBGRA }
    private var mergeDetailNV12: any MTLComputePipelineState { pipelines.mergeDetailNV12 }
    private var mergeDetailBGRA: any MTLComputePipelineState { pipelines.mergeDetailBGRA }
    private var mergeNV12Out: any MTLComputePipelineState { pipelines.mergeNV12Out }
    private var mergeDetailNV12Out: any MTLComputePipelineState { pipelines.mergeDetailNV12Out }
    private var mergeNV12Out2x: any MTLComputePipelineState { pipelines.mergeNV12Out2x }
    private var mergeDetailNV12Out2x: any MTLComputePipelineState { pipelines.mergeDetailNV12Out2x }
    private var motionDetailTexture: (any MTLTexture)?
    private var motionDetailPool: MotionDetailSlotPool?
    var precomputedMotionPoolExhaustions: Int { motionDetailPool?.exhaustionFallbacks ?? 0 }
    var precomputedMotionInUseCount: Int { motionDetailPool?.inUseCount ?? 0 }
    private let cache: CVMetalTextureCache
    private var textureCacheFlushCounter = 0
    private let transfer: VTPixelTransferSession
    private let sourceFormat: OSType
    private let sourceRequirements: [String: any Sendable]
    private var sourcePool: PixelBufferPool?
    var hasAllocatedSourcePool: Bool { sourcePool != nil }
    private let requiredSourceRowAlignment: Int
    private let motionSourcePool: PixelBufferPool?
    private let forwardSourcePool: PixelBufferPool?
    private let destinationPool: PixelBufferPool
    private var outputPool: PixelBufferPool?
    private var outputNV12Pool: PixelBufferPool?
    var hasAllocatedOutputPools: Bool { outputPool != nil || outputNV12Pool != nil }
    private(set) var lastPrecomputedHDRModeBits: Int = 0
    private let outputsNV12 = ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_NV12_OUT"] != "0"
    private final class ForwardLowCache: Sendable {
        private let entries = Mutex<[(source: CVReadOnlyPixelBuffer, low: CVReadOnlyPixelBuffer)]>([])
        func lookup(_ key: CVReadOnlyPixelBuffer) -> CVReadOnlyPixelBuffer? {
            entries.withLock { $0.first(where: { $0.source === key })?.low }
        }
        func insert(key: CVReadOnlyPixelBuffer, value: CVReadOnlyPixelBuffer) {
            entries.withLock { list in
                list = Array((list + [(key, value)]).suffix(2))
            }
        }
        func removeAll() { entries.withLock { $0.removeAll() } }
    }

    private final class EpochCounter: Sendable {
        private let value = Atomic<UInt64>(0)
        func current() -> UInt64 { value.load(ordering: .acquiring) }
        func advance() { value.wrappingAdd(1, ordering: .releasing) }
    }

    private var cachedLow: [(source: CVReadOnlyPixelBuffer, low: CVReadOnlyPixelBuffer)] = []
    private var cachedFastLow: [(source: CVReadOnlyPixelBuffer, low: CVReadOnlyPixelBuffer)] = []
    private var cachedMotionLow: [(source: CVReadOnlyPixelBuffer, low: CVReadOnlyPixelBuffer)] = []
    private var pendingLowCacheHits = 0
    private var pendingLowCacheMisses = 0
    private var pendingLowGPUWait: Double = 0
    private var pendingLowGPUExecution: Double = 0
    private var pendingLowCPUDuration: Double = 0
    private let cachedForwardLow = ForwardLowCache()
    private var lastMotionCurrentBufferID: ObjectIdentifier?
    private(set) var lastMotionUsedReferenceHint = false
    private let motionEpochBox = EpochCounter()
    private var motionPairCounter: UInt64 = 0
    private var activeMotionHandle: MotionEstimationHandle?
    /// Fuses hybrid midpoint composition directly into the Metal preview render pass, removing the 12.4 MB
    /// 4K 420v intermediate write and CPU waitUntilCompleted() from the critical path. `PLAYGLIDE_DEFERRED_COMPOSE=0`
    /// restores eager 420v composition for A/B runs.
    static let deferredComposeEnabled = ProcessInfo.processInfo.environment["PLAYGLIDE_DEFERRED_COMPOSE"] != "0"

    /// Tests turn this off to measure the upscaled VT midpoint alone.
    var restoresStaticPixels = true
    /// Exact 2:1 NV12 inputs (4K -> 1080p) shrink on the CPU with SIMD halving adds instead of waking
    /// the GPU for a separate Metal pass. `PLAYGLIDE_HYBRID_CPU_SHRINK=0` keeps Metal for A/B runs.
    var usesCPUDownscale = ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_CPU_SHRINK"] != "0"
    /// Single-barrier fused luma+chroma CPU shrink and async 540p forward downscale (`PLAYGLIDE_FUSED_CPU_SHRINK=1`).
    var usesFusedCPUShrink = HybridInterpolator.fusedCPUShrinkEnabled
    /// Optional overrides for deterministic GPU tests without mutating process environment variables.
    var iconEnvelopeOverride: Bool?
    var hudDehaloOverride: Bool?
    var adaptiveCASOverride: Bool?
    var strictFBConsistencyOverride: Bool?
    var identityHybridSitingFixOverride: Bool?
    var hdr10ReferencePQOverride: Bool?
    var mvGridAlignOverride: Bool?
    var motionOOBGuardOverride: Bool?
    var shaderGatherOptOverride: Bool?
    var meNextRefHintOverride: Bool?
    var staticContourGuardOverride: Bool?
    var haloSuppressOverride: Bool?
    var bilateralFlowRescueOverride: Bool?
    var vtBorderGuardOverride: Bool?
    var deferredBGRAComposeOverride: Bool?

    /// Queries VideoToolbox low-latency interpolation dimension limits on macOS 27+, falling back to macOS 26's
    /// 1080p / 360p bounds when running on macOS 26 or compiling with the Xcode 26 SDK.
    static func lowLatencyLimits(spatialScaleFactor: Int = 1) -> (maximumDimension: Int, maximumPixelCount: Int)? {
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported else { return nil }
        #if compiler(>=6.4)
            if #available(macOS 27.0, *) {
                guard
                    let maximum = VTLowLatencyFrameInterpolationConfiguration.maximumDimension(
                        forSpatialScaleFactor: spatialScaleFactor),
                    let pixels = VTLowLatencyFrameInterpolationConfiguration.maximumPixelCount(
                        forSpatialScaleFactor: spatialScaleFactor),
                    maximum > 0, pixels > 0
                else { return nil }
                return (maximum, pixels)
            }
        #endif
        switch spatialScaleFactor {
        case 1: return (1920, 1920 * 1080)
        case 2: return (640, 640 * 360)
        default: return nil
        }
    }

    /// Checks whether VideoToolbox low-latency temporal interpolation accepts `size` on the current OS.
    /// macOS 27 supports arbitrary even dimensions within `lowLatencyLimits`; macOS 26 validates aspect/size
    /// support via the lightweight `VTLowLatencyFrameInterpolationConfiguration` initializer.
    static func supportsLowLatencySize(
        _ size: VideoSize,
        interpolatedFrames: Int = 1,
        limits: (maximumDimension: Int, maximumPixelCount: Int)? = lowLatencyLimits(spatialScaleFactor: 1),
        validatesConfiguration: Bool? = nil,
        configurationProbe: ((VideoSize, Int) -> Bool)? = nil
    ) -> Bool {
        guard let limits, size.width > 0, size.height > 0,
            max(size.width, size.height) <= limits.maximumDimension,
            size.pixels <= limits.maximumPixelCount
        else { return false }
        let needsProbe: Bool
        if let validatesConfiguration {
            needsProbe = validatesConfiguration
        } else {
            #if compiler(>=6.4)
                if #available(macOS 27.0, *) {
                    needsProbe = false
                } else {
                    needsProbe = true
                }
            #else
                needsProbe = true
            #endif
        }
        guard needsProbe else { return true }
        if let configurationProbe {
            return configurationProbe(size, interpolatedFrames)
        }
        return VTLowLatencyFrameInterpolationConfiguration(
            frameWidth: size.width, frameHeight: size.height,
            numberOfInterpolatedFrames: interpolatedFrames) != nil
    }

    /// The largest even size within VT low-latency's limits that keeps the input aspect ratio.
    /// Passing `maxHeight: 720` (or `PLAYGLIDE_HYBRID_LOW=720`) stays inside Apple Neural Engine
    /// on-chip SRAM without spatial tiling (`SpatialSplitGenericDAG`), cutting VT time from ~12 ms to ~3.5 ms.
    /// Setting `allowIdentity: true` also permits `low == input` for <=1080p inputs so `hd1080` gains zero-copy
    /// 1:1 hybrid HUD locking and 10-bit fused presentation.
    static func lowSize(
        for input: VideoSize,
        maxHeight: Int? = nil,
        allowIdentity: Bool = false,
        limits: (maximumDimension: Int, maximumPixelCount: Int)? = lowLatencyLimits(spatialScaleFactor: 1),
        validatesConfiguration: Bool? = nil,
        configurationProbe: ((VideoSize, Int) -> Bool)? = nil
    ) -> VideoSize? {
        guard let limits, limits.maximumDimension > 0, limits.maximumPixelCount > 0,
            input.width > 0, input.height > 0
        else { return nil }
        let maximum = limits.maximumDimension
        let pixels = limits.maximumPixelCount
        var scale = min(1, Double(maximum) / Double(max(input.width, input.height)))
        scale = min(scale, (Double(pixels) / Double(input.pixels)).squareRoot())
        let envCap = ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_LOW"].flatMap(Int.init)
        if let heightCap = envCap ?? maxHeight, heightCap >= 360, heightCap < input.height {
            scale = min(scale, Double(heightCap) / Double(input.height))
        }
        var size = VideoSize(
            width: Int((Double(input.width) * scale / 2).rounded()) * 2,
            height: Int((Double(input.height) * scale / 2).rounded()) * 2)
        if size.width > maximum || size.height > maximum || size.pixels > pixels {
            size = VideoSize(
                width: Int((Double(input.width) * scale / 2).rounded(.down)) * 2,
                height: Int((Double(input.height) * scale / 2).rounded(.down)) * 2)
        }
        guard size.width > 0, size.height > 0 else { return nil }
        let fitsRelative =
            allowIdentity
            ? (size.width <= input.width && size.height <= input.height)
            : (size.width < input.width && size.height < input.height)
        guard fitsRelative else { return nil }
        guard
            supportsLowLatencySize(
                size,
                interpolatedFrames: 1,
                limits: limits,
                validatesConfiguration: validatesConfiguration,
                configurationProbe: configurationProbe)
        else { return nil }
        return size
    }

    static var isMacOS27OrNewer: Bool {
        #if compiler(>=6.4)
            if #available(macOS 27.0, *) {
                return true
            }
        #endif
        return false
    }

    /// Returns 32-aligned `1920×1056` on macOS 27+ when downscaling `>1080p` inputs (`4K` / `1440p`) to
    /// `1920×1080`, eliminating Apple VT's vertical zero-padding border corruption at the source while
    /// leaving macOS 26 (exact 16:9 requirement) and native `1080p` zero-copy identity inputs untouched.
    static func preferredVTLowSize(
        for input: VideoSize,
        baseLow: VideoSize,
        isMacOS27OrNewer: Bool = isMacOS27OrNewer,
        aligned1080Enabled: Bool = vtAligned1080Enabled
    ) -> VideoSize {
        guard aligned1080Enabled, isMacOS27OrNewer,
            input != baseLow,
            baseLow == InputPreset.hd1080.size
        else { return baseLow }
        return Self.alignedHD1080Size
    }

    init(
        size: VideoSize, low requested: VideoSize? = nil, multiplier: Int = 2, detailMode: DetailMode = .configured,
        bidirectionalMotion: Bool = ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_BIDIR"] != "0",
        enablesMotionEstimation: Bool? = nil
    ) throws {
        let clampedMultiplier = (multiplier == 3 || multiplier == 4) ? multiplier : 2
        let motionEnabled = enablesMotionEstimation ?? detailMode.usesMotion
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard let low = requested ?? Self.lowSize(for: size),
            let configuration = VTLowLatencyFrameInterpolationConfiguration(
                frameWidth: low.width, frameHeight: low.height,
                numberOfInterpolatedFrames: clampedMultiplier > 2 ? 2 : 1),
            configuration.supportedPixelFormats.contains(format)
        else {
            throw PipelineError(
                AppText(
                    "混合插帧需要 VT 低延迟 420v 输入：\(size)",
                    "Hybrid interpolation requires 420v input for VideoToolbox Low Latency: \(size)"))
        }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw PipelineError(AppText("混合插帧需要可用的Metal设备", "Hybrid interpolation requires a Metal device."))
        }
        input = size
        self.low = low
        self.multiplier = clampedMultiplier
        self.detailMode = detailMode
        let usesFullResolutionMotion =
            ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_ME_SCALE"] == "full"
        let upgradedLowMotion =
            !usesFullResolutionMotion
            && ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_L2_ME"] != "0"
            && low.height < 1024 && size.width == 3840 && size.height == 2160
        let motionSize =
            usesFullResolutionMotion
            ? size
            : (upgradedLowMotion ? VideoSize(width: size.width / 2, height: size.height / 2) : low)
        let selectSize = upgradedLowMotion ? motionSize : low
        let usesFullForward = ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_BIDIR"] == "full"
        let halfForward =
            !usesFullForward && motionSize.width >= 1280 && motionSize.height >= 720
            && motionSize.width.isMultiple(of: 32) && motionSize.height.isMultiple(of: 4)
        let forwardMotionSize =
            halfForward ? VideoSize(width: motionSize.width / 2, height: motionSize.height / 2) : motionSize
        self.motionSize = motionSize
        self.forwardMotionSize = forwardMotionSize
        self.selectSize = selectSize
        let lazyResources = Self.lazyResourcesEnabled
        if motionEnabled {
            motionSession = try? VTMotionEstimationSession(
                width: UInt32(motionSize.width), height: UInt32(motionSize.height),
                motionVectorSize: .blockSize16x16, useMultiPassSearch: true)
            forwardMotionSession =
                bidirectionalMotion
                ? (try? VTMotionEstimationSession(
                    width: UInt32(forwardMotionSize.width), height: UInt32(forwardMotionSize.height),
                    motionVectorSize: .blockSize16x16, useMultiPassSearch: true))
                : nil
            if lazyResources {
                motionDetailTexture = nil
            } else {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba16Float, width: selectSize.width, height: selectSize.height, mipmapped: false)
                descriptor.storageMode = .private
                descriptor.usage = [.shaderRead, .shaderWrite]
                motionDetailTexture = device.makeTexture(descriptor: descriptor)
            }
        } else {
            motionSession = nil
            forwardMotionSession = nil
            motionDetailTexture = nil
        }
        self.device = device
        self.queue = queue
        let resolvedPipelines = try Self.resolvePipelines(device: device, useCache: lazyResources)
        pipelines = resolvedPipelines.pipelines
        reusedCompiledPipelines = resolvedPipelines.reused
        var cache: CVMetalTextureCache?
        let attributes = [kCVMetalTextureCacheMaximumTextureAgeKey as String: 1.0] as CFDictionary
        guard CVMetalTextureCacheCreate(nil, attributes, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw PipelineError(AppText("无法创建混合插帧纹理缓存", "Could not create the hybrid interpolation texture cache."))
        }
        self.cache = cache
        var transfer: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr, let transfer
        else { throw PipelineError(AppText("无法创建缩图会话", "Could not create the downscaling session.")) }
        self.transfer = transfer
        let sourceRequirements =
            motionSize == low
            ? Self.mergePixelBufferRequirements(
                configuration.sourcePixelBufferAttributes, with: motionSession?.sourcePixelBufferAttributes)
            : configuration.sourcePixelBufferAttributes
        requiredSourceRowAlignment = Self.rowAlignmentRequirement(in: sourceRequirements)
        self.sourceFormat = format
        self.sourceRequirements = sourceRequirements
        sourcePool =
            size == low
            ? nil : try PixelBufferPool(size: low, format: format, requirements: sourceRequirements)
        motionSourcePool =
            upgradedLowMotion && motionEnabled
            ? try PixelBufferPool(
                size: motionSize, format: format, requirements: motionSession?.sourcePixelBufferAttributes ?? [:])
            : nil
        forwardSourcePool =
            forwardMotionSession != nil && forwardMotionSize != motionSize
            ? try PixelBufferPool(
                size: forwardMotionSize, format: format,
                requirements: forwardMotionSession?.sourcePixelBufferAttributes ?? [:])
            : nil
        destinationPool = try PixelBufferPool(
            size: low, format: format, requirements: configuration.destinationPixelBufferAttributes)
        if Self.adaptiveFlowScaleEnabled && size == InputPreset.uhd4K.size
            && low.width == InputPreset.hd1080.size.width && low.height >= Self.alignedHD1080Size.height
            && clampedMultiplier == 2 && motionEnabled,
            let fastConfig = VTLowLatencyFrameInterpolationConfiguration(
                frameWidth: Self.adaptiveFlowScaleSize.width,
                frameHeight: Self.adaptiveFlowScaleSize.height,
                numberOfInterpolatedFrames: 1),
            fastConfig.supportedPixelFormats.contains(format),
            let auxSourcePool = try? PixelBufferPool(
                size: Self.adaptiveFlowScaleSize, format: format,
                requirements: fastConfig.sourcePixelBufferAttributes),
            let auxDestPool = try? PixelBufferPool(
                size: Self.adaptiveFlowScaleSize, format: format,
                requirements: fastConfig.destinationPixelBufferAttributes)
        {
            let auxSession = VTFrameProcessor()
            if (try? auxSession.startSession(configuration: fastConfig)) != nil {
                fastSession = auxSession
                fastSourcePool = auxSourcePool
                fastDestinationPool = auxDestPool
            } else {
                fastSession = nil
                fastSourcePool = nil
                fastDestinationPool = nil
            }
        } else {
            fastSession = nil
            fastSourcePool = nil
            fastDestinationPool = nil
        }
        if lazyResources {
            outputPool = nil
            outputNV12Pool = nil
        } else {
            outputPool = try PixelBufferPool(size: size, format: kCVPixelFormatType_32BGRA)
            outputNV12Pool = try PixelBufferPool(size: size, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        }
        try session.startSession(configuration: configuration)
    }

    private static func mergePixelBufferRequirements(
        _ base: [String: any Sendable], with extra: [String: any Sendable]?
    ) -> [String: any Sendable] {
        PixelBufferPool.mergeRequirementDictionaries(base, with: extra)
    }

    private static func rowAlignmentRequirement(in attributes: [String: any Sendable]) -> Int {
        max(1, (attributes[kCVPixelBufferBytesPerRowAlignmentKey as String] as? NSNumber)?.intValue ?? 1)
    }

    private static func resolvePipelines(device: any MTLDevice, useCache: Bool) throws -> (
        pipelines: HybridPipelines, reused: Bool
    ) {
        if useCache, let cached = pipelineCache.withLock({ $0[device.registryID] }) {
            return (cached, true)
        }
        let compiled = try makePipelines(device: device)
        if useCache {
            pipelineCache.withLock { $0[device.registryID] = compiled }
        }
        return (compiled, false)
    }

    private static func makePipelines(device: any MTLDevice) throws -> HybridPipelines {
        let loaded = try MetalLibraryLoader.loadLibrary(
            device: device,
            requiredFunctions: ["shrinkLuma", "shrinkChroma", "selectMotion", "merge", "mergeNV12Out"],
            shaderFile: "HybridShaders.metal")
        let library = loaded.library
        func pipeline(
            _ name: String, nv12: Bool, hasMotion: Bool = false, hasForwardMotion: Bool = false,
            exactTwoX: Bool = false, sampleMid: Bool = false
        ) throws -> any MTLComputePipelineState {
            let constants = MTLFunctionConstantValues()
            var nv12 = nv12
            var hasMotion = hasMotion
            var hasForwardMotion = hasForwardMotion
            var exactTwoX = exactTwoX
            var sampleMid = sampleMid
            constants.setConstantValue(&nv12, type: .bool, index: 0)
            constants.setConstantValue(&hasMotion, type: .bool, index: 1)
            constants.setConstantValue(&hasForwardMotion, type: .bool, index: 2)
            constants.setConstantValue(&exactTwoX, type: .bool, index: 3)
            constants.setConstantValue(&sampleMid, type: .bool, index: 4)
            return try device.makeComputePipelineState(
                function: try library.makeFunction(name: name, constantValues: constants))
        }
        return HybridPipelines(
            loadedFromPrecompiledMetallib: loaded.precompiled,
            shrinkLuma: try pipeline("shrinkLuma", nv12: true),
            shrinkChroma: try pipeline("shrinkChroma", nv12: true),
            selectMotion: try pipeline("selectMotion", nv12: true, hasMotion: true, hasForwardMotion: false),
            selectMotionBidir: try pipeline("selectMotion", nv12: true, hasMotion: true, hasForwardMotion: true),
            selectMotionSampleMid: try pipeline(
                "selectMotion", nv12: true, hasMotion: true, hasForwardMotion: false, sampleMid: true),
            selectMotionBidirSampleMid: try pipeline(
                "selectMotion", nv12: true, hasMotion: true, hasForwardMotion: true, sampleMid: true),
            mergeNV12: try pipeline("merge", nv12: true, hasMotion: false),
            mergeBGRA: try pipeline("merge", nv12: false, hasMotion: false),
            mergeDetailNV12: try pipeline("merge", nv12: true, hasMotion: true),
            mergeDetailBGRA: try pipeline("merge", nv12: false, hasMotion: true),
            mergeNV12Out: try pipeline("mergeNV12Out", nv12: true, hasMotion: false, exactTwoX: false),
            mergeDetailNV12Out: try pipeline("mergeNV12Out", nv12: true, hasMotion: true, exactTwoX: false),
            mergeNV12Out2x: try pipeline("mergeNV12Out", nv12: true, hasMotion: false, exactTwoX: true),
            mergeDetailNV12Out2x: try pipeline("mergeNV12Out", nv12: true, hasMotion: true, exactTwoX: true))
    }

    private func resolveSourcePool() throws -> PixelBufferPool {
        if let existing = sourcePool { return existing }
        let pool = try PixelBufferPool(size: low, format: sourceFormat, requirements: sourceRequirements)
        sourcePool = pool
        return pool
    }

    private func resolveOutputPool(nv12: Bool) throws -> PixelBufferPool {
        if nv12 {
            if let existing = outputNV12Pool { return existing }
            let pool = try PixelBufferPool(size: input, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            outputNV12Pool = pool
            return pool
        }
        if let existing = outputPool { return existing }
        let pool = try PixelBufferPool(size: input, format: kCVPixelFormatType_32BGRA)
        outputPool = pool
        return pool
    }

    private func resolveMotionDetailTexture() -> (any MTLTexture)? {
        guard detailMode.usesMotion else { return nil }
        if let existing = motionDetailTexture { return existing }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: selectSize.width, height: selectSize.height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let created = device.makeTexture(descriptor: descriptor)
        motionDetailTexture = created
        return created
    }

    deinit {
        motionEpochBox.advance()
        fastSession?.endSession()
        session.endSession()
    }

    func reset() {
        motionEpochBox.advance()
        cachedLow.removeAll()
        cachedFastLow.removeAll()
        cachedMotionLow.removeAll()
        cachedForwardLow.removeAll()
        lastMotionCurrentBufferID = nil
        lastMotionUsedReferenceHint = false
        motionDetailPool?.invalidateAll()
        CVMetalTextureCacheFlush(cache, 0)
    }

    /// Downscales 4K NV12 to 1080p on CPU SIMD for L2 (720p ANE VT + 1080p media-engine motion).
    private func motionLowFrame(_ frame: VideoFrame) throws -> CVReadOnlyPixelBuffer? {
        guard let motionSourcePool else { return nil }
        if let hit = cachedMotionLow.first(where: { $0.source === frame.pixelBuffer }) { return hit.low }
        let output = try motionSourcePool.makeMutable()
        guard
            Self.shrinkNV12HalfOnCPU(
                from: frame.pixelBuffer, sourceSize: input, to: output, targetSize: motionSize,
                fused: usesFusedCPUShrink)
        else {
            return nil
        }
        let low = CVReadOnlyPixelBuffer(output)
        cachedMotionLow = Array((cachedMotionLow + [(frame.pixelBuffer, low)]).suffix(2))
        return low
    }

    /// Downscales the 1080p/720p motion reference 2:1 on CPU SIMD (~0.06 ms) for lightweight asymmetric
    /// forward occlusion estimation (~0.89 ms on the media engine at 960×540).
    private func forwardLowFrame(from motionRef: CVReadOnlyPixelBuffer, key: CVReadOnlyPixelBuffer) throws
        -> CVReadOnlyPixelBuffer?
    {
        guard let forwardSourcePool else { return motionRef }
        if let hit = cachedForwardLow.lookup(key) { return hit }
        let output = try forwardSourcePool.makeMutable()
        guard
            Self.shrinkNV12HalfOnCPU(
                from: motionRef, sourceSize: motionSize, to: output, targetSize: forwardMotionSize,
                fused: usesFusedCPUShrink)
        else { return nil }
        let low = CVReadOnlyPixelBuffer(output)
        cachedForwardLow.insert(key: key, value: low)
        return low
    }

    private func canReuseIdentitySource(_ buffer: CVReadOnlyPixelBuffer) -> Bool {
        guard input == low else { return false }
        let alignment = max(1, requiredSourceRowAlignment)
        return buffer.withUnsafeBuffer { pixel in
            guard CVPixelBufferGetIOSurface(pixel) != nil,
                CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                CVPixelBufferGetPlaneCount(pixel) == 2,
                CVPixelBufferGetWidth(pixel) == low.width,
                CVPixelBufferGetHeight(pixel) == low.height,
                CVPixelBufferGetWidthOfPlane(pixel, 0) == low.width,
                CVPixelBufferGetHeightOfPlane(pixel, 0) == low.height,
                CVPixelBufferGetWidthOfPlane(pixel, 1) == low.width / 2,
                CVPixelBufferGetHeightOfPlane(pixel, 1) == low.height / 2
            else { return false }
            return CVPixelBufferGetBytesPerRowOfPlane(pixel, 0).isMultiple(of: alignment)
                && CVPixelBufferGetBytesPerRowOfPlane(pixel, 1).isMultiple(of: alignment)
        }
    }

    /// Drains per-pair low-resolution reference preparation breakdown (cache hits/misses, blocking GPU
    /// `waitUntilCompleted()` time, actual GPU kernel execution time, and CPU 2:1 shrink duration).
    func drainLowFramePreparation() -> HybridDownscaleTiming {
        let timing = HybridDownscaleTiming(
            cacheHits: pendingLowCacheHits,
            cacheMisses: pendingLowCacheMisses,
            gpuWait: pendingLowGPUWait,
            gpuExecution: pendingLowGPUExecution,
            cpuDuration: pendingLowCPUDuration)
        pendingLowCacheHits = 0
        pendingLowCacheMisses = 0
        pendingLowGPUWait = 0
        pendingLowGPUExecution = 0
        pendingLowCPUDuration = 0
        return timing
    }

    /// The downscaled copy handed to VT, reused for the next pair. Identity 420v inputs (`low == input`)
    /// pass through zero-copy when alignment matches; exact 2:1 NV12 inputs shrink on the CPU in one pass;
    /// other NV12 sizes use Metal, and non-NV12 formats use VideoToolbox.
    func lowFrame(_ frame: VideoFrame) throws -> CVReadOnlyPixelBuffer {
        if let hit = cachedLow.first(where: { $0.source === frame.pixelBuffer }) {
            pendingLowCacheHits += 1
            return hit.low
        }
        if canReuseIdentitySource(frame.pixelBuffer) {
            pendingLowCacheHits += 1
            let low = frame.pixelBuffer
            cachedLow = Array((cachedLow + [(frame.pixelBuffer, low)]).suffix(2))
            return low
        }
        pendingLowCacheMisses += 1
        let output = try resolveSourcePool().makeMutable()
        if usesCPUDownscale && input.width == low.width * 2 && input.height == low.height * 2 {
            let cpuStarted = mediaHostTime()
            if Self.shrinkNV12HalfOnCPU(
                from: frame.pixelBuffer, sourceSize: input, to: output, targetSize: low,
                fused: usesFusedCPUShrink)
            {
                pendingLowCPUDuration += max(0, mediaHostTime() - cpuStarted)
                let low = CVReadOnlyPixelBuffer(output)
                cachedLow = Array((cachedLow + [(frame.pixelBuffer, low)]).suffix(2))
                return low
            }
        }
        // In L2 mode (720p VT + 1080p ME on 4K), shrink from the CPU-cached 1080p surface (3.1 MB)
        // instead of reading the full 4K frame (12.4 MB) again on GPU.
        if let motionLow = try? motionLowFrame(frame), let motionPlanes = try? planes(motionLow, size: motionSize) {
            try output.withUnsafeBuffer { destination in
                PixelConverter.attach709(to: destination)
                let luma = try texture(destination, format: .r8Unorm, size: low, usage: .shaderWrite)
                let half = VideoSize(width: low.width / 2, height: low.height / 2)
                let lowChroma = try texture(destination, format: .rg8Unorm, size: half, plane: 1, usage: .shaderWrite)
                guard let command = queue.makeCommandBuffer(),
                    let encoder = command.makeComputeCommandEncoder(
                        dispatchType: Self.concurrentShrinkEncoderEnabled ? .concurrent : .serial),
                    let lumaTexture = CVMetalTextureGetTexture(luma),
                    let chromaTexture = CVMetalTextureGetTexture(lowChroma)
                else {
                    throw PipelineError(AppText("无法编码混合插帧缩图", "Could not encode hybrid interpolation downscaling."))
                }
                encoder.setComputePipelineState(shrinkLuma)
                encoder.setTexture(motionPlanes.luma, index: 0)
                encoder.setTexture(lumaTexture, index: 1)
                encoder.dispatchThreads(
                    MTLSize(width: low.width, height: low.height, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                encoder.setComputePipelineState(shrinkChroma)
                encoder.setTexture(motionPlanes.chroma, index: 0)
                encoder.setTexture(chromaTexture, index: 1)
                var offset = SIMD2<Float>.zero
                encoder.setBytes(&offset, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
                encoder.dispatchThreads(
                    MTLSize(width: half.width, height: half.height, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                encoder.endEncoding()
                let waitStarted = mediaHostTime()
                withExtendedLifetime((motionPlanes, luma, lowChroma)) {
                    command.commit()
                    command.waitUntilCompleted()
                }
                pendingLowGPUWait += max(0, mediaHostTime() - waitStarted)
                if command.gpuEndTime > command.gpuStartTime {
                    pendingLowGPUExecution += command.gpuEndTime - command.gpuStartTime
                }
                flushTextureCacheIfDue()
                if let error = command.error { throw error }
                guard command.status == .completed else {
                    throw PipelineError(AppText("混合插帧缩图没有完成", "Hybrid interpolation downscaling did not complete."))
                }
            }
            let low = CVReadOnlyPixelBuffer(output)
            cachedLow = Array((cachedLow + [(frame.pixelBuffer, low)]).suffix(2))
            return low
        }
        if input != low, let source = try reference(frame), let chroma = source.chroma {
            try output.withUnsafeBuffer { destination in
                PixelConverter.attach709(to: destination)
                let luma = try texture(destination, format: .r8Unorm, size: low, usage: .shaderWrite)
                let half = VideoSize(width: low.width / 2, height: low.height / 2)
                let lowChroma = try texture(destination, format: .rg8Unorm, size: half, plane: 1, usage: .shaderWrite)
                guard let command = queue.makeCommandBuffer(),
                    let encoder = command.makeComputeCommandEncoder(
                        dispatchType: Self.concurrentShrinkEncoderEnabled ? .concurrent : .serial),
                    let lumaTexture = CVMetalTextureGetTexture(luma),
                    let chromaTexture = CVMetalTextureGetTexture(lowChroma)
                else {
                    throw PipelineError(AppText("无法编码混合插帧缩图", "Could not encode hybrid interpolation downscaling."))
                }
                encoder.setComputePipelineState(shrinkLuma)
                encoder.setTexture(source.image, index: 0)
                encoder.setTexture(lumaTexture, index: 1)
                encoder.dispatchThreads(
                    MTLSize(width: low.width, height: low.height, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                encoder.setComputePipelineState(shrinkChroma)
                encoder.setTexture(chroma, index: 0)
                encoder.setTexture(chromaTexture, index: 1)
                var offset = source.offset
                encoder.setBytes(&offset, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
                encoder.dispatchThreads(
                    MTLSize(width: half.width, height: half.height, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                encoder.endEncoding()
                let waitStarted = mediaHostTime()
                withExtendedLifetime((source, luma, lowChroma)) {
                    command.commit()
                    command.waitUntilCompleted()
                }
                pendingLowGPUWait += max(0, mediaHostTime() - waitStarted)
                if command.gpuEndTime > command.gpuStartTime {
                    pendingLowGPUExecution += command.gpuEndTime - command.gpuStartTime
                }
                flushTextureCacheIfDue()
                if let error = command.error { throw error }
                guard command.status == .completed else {
                    throw PipelineError(AppText("混合插帧缩图没有完成", "Hybrid interpolation downscaling did not complete."))
                }
            }
        } else {
            let transferStarted = mediaHostTime()
            var status = noErr
            frame.pixelBuffer.withUnsafeBuffer { source in
                output.withUnsafeBuffer { destination in
                    if PixelConverter.isHDR10PQ(source) {
                        PixelConverter.attachHDR10PQ(to: destination)
                    } else {
                        PixelConverter.attach709(to: destination)
                    }
                    status = VTPixelTransferSessionTransferImage(transfer, from: source, to: destination)
                }
            }
            pendingLowCPUDuration += max(0, mediaHostTime() - transferStarted)
            guard status == noErr else {
                throw PipelineError(AppText("混合插帧缩图失败：\(status)", "Hybrid interpolation downscaling failed: \(status)"))
            }
        }
        let low = CVReadOnlyPixelBuffer(output)
        cachedLow = Array((cachedLow + [(frame.pixelBuffer, low)]).suffix(2))
        return low
    }

    /// Downscales the cached 1080p NV12 reference (3.1 MB) to 720p (~0.18 ms on Metal) for Adaptive Flow Scale
    /// during fast camera pans, reusing per-frame cache entries across consecutive pairs.
    func fastLowFrame(_ frame: VideoFrame, from low1080: CVReadOnlyPixelBuffer) throws -> CVReadOnlyPixelBuffer {
        guard let fastSourcePool else { return low1080 }
        if let hit = cachedFastLow.first(where: { $0.source === frame.pixelBuffer }) { return hit.low }
        let target = Self.adaptiveFlowScaleSize
        let lowPlanes = try planes(low1080, size: low)
        let output = try fastSourcePool.makeMutable()
        try output.withUnsafeBuffer { destination in
            PixelConverter.attach709(to: destination)
            let luma = try texture(destination, format: .r8Unorm, size: target, usage: .shaderWrite)
            let half = VideoSize(width: target.width / 2, height: target.height / 2)
            let lowChroma = try texture(destination, format: .rg8Unorm, size: half, plane: 1, usage: .shaderWrite)
            guard let command = queue.makeCommandBuffer(),
                let encoder = command.makeComputeCommandEncoder(
                    dispatchType: Self.concurrentShrinkEncoderEnabled ? .concurrent : .serial),
                let lumaTexture = CVMetalTextureGetTexture(luma),
                let chromaTexture = CVMetalTextureGetTexture(lowChroma)
            else {
                throw PipelineError(AppText("无法编码自适应流尺度缩图", "Could not encode adaptive flow-scale downscaling."))
            }
            encoder.setComputePipelineState(shrinkLuma)
            encoder.setTexture(lowPlanes.luma, index: 0)
            encoder.setTexture(lumaTexture, index: 1)
            encoder.dispatchThreads(
                MTLSize(width: target.width, height: target.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.setComputePipelineState(shrinkChroma)
            encoder.setTexture(lowPlanes.chroma, index: 0)
            encoder.setTexture(chromaTexture, index: 1)
            var offset = SIMD2<Float>.zero
            encoder.setBytes(&offset, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            encoder.dispatchThreads(
                MTLSize(width: half.width, height: half.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
            withExtendedLifetime((lowPlanes, luma, lowChroma)) {
                command.commit()
                command.waitUntilCompleted()
            }
            flushTextureCacheIfDue()
            if let error = command.error { throw error }
            guard command.status == .completed else {
                throw PipelineError(
                    AppText("自适应流尺度缩图没有完成", "Adaptive flow-scale downscaling did not complete."))
            }
        }
        let fastLow = CVReadOnlyPixelBuffer(output)
        cachedFastLow = Array((cachedFastLow + [(frame.pixelBuffer, fastLow)]).suffix(2))
        return fastLow
    }

    func fastDestination(at time: CMTime, hdr10PQ: Bool = false) throws -> VTFrameProcessorFrame {
        guard let fastDestinationPool else {
            throw PipelineError(AppText("自适应流尺度输出池未建立", "The adaptive flow-scale destination pool is unavailable."))
        }
        return try fastDestinationPool.makeVTFrame(at: time, hdr10PQ: hdr10PQ)
    }

    func destination(
        at time: CMTime, hdr10PQ: Bool = false, copyChromaLocationFrom reference: CVReadOnlyPixelBuffer? = nil
    ) throws -> VTFrameProcessorFrame {
        let frame = try destinationPool.makeVTFrame(at: time, hdr10PQ: hdr10PQ)
        if input == low, let reference {
            reference.withUnsafeBuffer { source in
                PixelConverter.copyChromaLocation(from: source, to: frame.buffer)
            }
        }
        return frame
    }

    private final class ExclusiveMutableBuffer: @unchecked Sendable {
        var buffer: CVMutablePixelBuffer?
        init(_ buffer: consuming CVMutablePixelBuffer) { self.buffer = consume buffer }
        func take() -> CVMutablePixelBuffer? { buffer.take() }
    }

    /// Starts hardware motion estimation on the media engine so it can run concurrently with VT.
    /// Progressively exposes `B → A` (backward) as soon as ready and then `A → B` (forward when enabled;
    /// ~4.6 ms total at 1080p, hidden inside the ~12 ms VT pass). Skips non-420v inputs gracefully.
    func startMotionEstimation(previous: VideoFrame, current: VideoFrame) -> MotionEstimationHandle? {
        guard let motionSession else { return nil }
        func isNative420v(_ buffer: CVReadOnlyPixelBuffer) -> Bool {
            buffer.withUnsafeBuffer { pixel in
                CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    && CVPixelBufferGetWidth(pixel) == input.width
                    && CVPixelBufferGetHeight(pixel) == input.height
            }
        }
        guard isNative420v(previous.pixelBuffer), isNative420v(current.pixelBuffer) else { return nil }
        let refA: CVReadOnlyPixelBuffer
        let refB: CVReadOnlyPixelBuffer
        if motionSize == low {
            guard
                let lowA = cachedLow.first(where: { $0.source === previous.pixelBuffer })?.low
                    ?? (try? lowFrame(previous)),
                let lowB = cachedLow.first(where: { $0.source === current.pixelBuffer })?.low
                    ?? (try? lowFrame(current))
            else { return nil }
            refA = lowA
            refB = lowB
        } else if motionSourcePool != nil {
            guard
                let lowA = cachedMotionLow.first(where: { $0.source === previous.pixelBuffer })?.low
                    ?? (try? motionLowFrame(previous)),
                let lowB = cachedMotionLow.first(where: { $0.source === current.pixelBuffer })?.low
                    ?? (try? motionLowFrame(current))
            else { return nil }
            refA = lowA
            refB = lowB
        } else {
            refA = previous.pixelBuffer
            refB = current.pixelBuffer
        }
        let forwardSession = forwardMotionSession
        let asyncForwardShrink = usesFusedCPUShrink && forwardSession != nil && forwardSourcePool != nil
        var fwdRefA: CVReadOnlyPixelBuffer?
        var fwdRefB: CVReadOnlyPixelBuffer?
        var pendingOutA: ExclusiveMutableBuffer?
        var pendingOutB: ExclusiveMutableBuffer?
        if asyncForwardShrink, let forwardSourcePool {
            fwdRefA = cachedForwardLow.lookup(previous.pixelBuffer)
            fwdRefB = cachedForwardLow.lookup(current.pixelBuffer)
            if fwdRefA == nil, let mutable = try? forwardSourcePool.makeMutable() {
                pendingOutA = ExclusiveMutableBuffer(mutable)
            }
            if fwdRefB == nil, let mutable = try? forwardSourcePool.makeMutable() {
                pendingOutB = ExclusiveMutableBuffer(mutable)
            }
        } else if forwardSession != nil {
            fwdRefA = try? forwardLowFrame(from: refA, key: previous.pixelBuffer)
            fwdRefB = try? forwardLowFrame(from: refB, key: current.pixelBuffer)
        }
        let priorHandle = activeMotionHandle.flatMap { $0.isFinished ? nil : $0 }
        let refAID = refA.withUnsafeBuffer { ObjectIdentifier($0) }
        let refBID = refB.withUnsafeBuffer { ObjectIdentifier($0) }
        let useNextRefHint = meNextRefHintOverride ?? Self.meNextRefHintEnabled
        let continuousReference = priorHandle == nil && lastMotionCurrentBufferID == refAID
        lastMotionCurrentBufferID = refBID
        let passNextRefHint = useNextRefHint ? true : continuousReference
        lastMotionUsedReferenceHint = passNextRefHint
        let backwardFlags: VTMotionEstimationSession.FrameFlags =
            passNextRefHint ? .currentBufferWillBeNextReferenceBuffer : []
        let capturedEpochBox = motionEpochBox
        let capturedEpoch = motionEpochBox.current()
        motionPairCounter &+= 1
        let pairID = motionPairCounter
        let capturedMotionSize = motionSize
        let capturedForwardSize = forwardMotionSize
        let capturedPrevKey = previous.pixelBuffer
        let capturedCurrKey = current.pixelBuffer
        let capturedFused = usesFusedCPUShrink
        let capturedForwardCache = cachedForwardLow
        let initialFwdA = fwdRefA
        let initialFwdB = fwdRefB
        let outA = pendingOutA
        let outB = pendingOutB
        let handle = MotionEstimationHandle(sessionEpoch: capturedEpoch, pairID: pairID) { handle in
            if let priorHandle {
                _ = await priorHandle.value
            }
            guard capturedEpochBox.current() == capturedEpoch else { return }
            let startedAt = mediaHostTime()
            guard
                let backward = try? await motionSession.motion(
                    of: refB, comparedTo: refA, flags: backwardFlags
                ).motionVector
            else { return }
            let backwardFinishedAt = mediaHostTime()
            guard capturedEpochBox.current() == capturedEpoch else { return }
            handle.recordBackward(backward, startedAt: startedAt, finishedAt: backwardFinishedAt)
            if let forwardSession {
                var resolvedA = initialFwdA
                var resolvedB = initialFwdB
                if resolvedA == nil, let mutable = outA?.take(),
                    Self.shrinkNV12HalfOnCPU(
                        from: refA, sourceSize: capturedMotionSize, to: mutable, targetSize: capturedForwardSize,
                        fused: capturedFused)
                {
                    let ready = CVReadOnlyPixelBuffer(mutable)
                    resolvedA = ready
                    if capturedEpochBox.current() == capturedEpoch {
                        capturedForwardCache.insert(key: capturedPrevKey, value: ready)
                    }
                }
                if resolvedB == nil, let mutable = outB?.take(),
                    Self.shrinkNV12HalfOnCPU(
                        from: refB, sourceSize: capturedMotionSize, to: mutable, targetSize: capturedForwardSize,
                        fused: capturedFused)
                {
                    let ready = CVReadOnlyPixelBuffer(mutable)
                    resolvedB = ready
                    if capturedEpochBox.current() == capturedEpoch {
                        capturedForwardCache.insert(key: capturedCurrKey, value: ready)
                    }
                }
                guard capturedEpochBox.current() == capturedEpoch else { return }
                if let resolvedA, let resolvedB,
                    let forward = try? await forwardSession.motion(of: resolvedA, comparedTo: resolvedB, flags: [])
                        .motionVector
                {
                    guard capturedEpochBox.current() == capturedEpoch else { return }
                    handle.recordForward(forward, finishedAt: mediaHostTime())
                }
            }
        }
        activeMotionHandle = handle
        return handle
    }

    private final class RetainedMotionInputs: @unchecked Sendable {
        let items: [Any]
        init(_ items: [Any]) { self.items = items }
    }

    /// Asynchronously encodes `selectMotion` into a bounded 3-slot private texture pool synced via `MTLSharedEvent`
    /// without blocking the caller or passing `CVMetalTexture` across threads. Returns `nil` if the pool is full
    /// or mapping fails so the preview pass falls back transparently to inline `previewSelectMotion`.
    func precomputeMotionDetail(
        previousLow: CVReadOnlyPixelBuffer, currentLow: CVReadOnlyPixelBuffer,
        midpoint: CVReadOnlyPixelBuffer, phase: Float, motionField: MotionFields,
        isHDR10PQ: Bool, sharpenStrength: Float? = nil, lowSize: VideoSize? = nil,
        selectPreviousLow: CVReadOnlyPixelBuffer? = nil, selectCurrentLow: CVReadOnlyPixelBuffer? = nil,
        selectLowSize: VideoSize? = nil
    ) -> PrecomputedMotionDetail? {
        guard detailMode.usesMotion else { return nil }
        let activeLow = lowSize ?? low
        let activeSelectLow = selectLowSize ?? activeLow
        let selectPrevBuffer = selectPreviousLow ?? previousLow
        let selectCurrBuffer = selectCurrentLow ?? currentLow
        if motionDetailPool == nil {
            motionDetailPool = MotionDetailSlotPool(device: device, selectSize: selectSize)
        }
        guard let pool = motionDetailPool else { return nil }
        guard let lowA = try? planes(selectPrevBuffer, size: activeSelectLow),
            let lowB = try? planes(selectCurrBuffer, size: activeSelectLow),
            let lowMid = try? planes(midpoint, size: activeLow)
        else { return nil }
        var motionView: CVMetalTexture?
        var forwardMotionView: CVMetalTexture?
        motionField.backward.withUnsafeBuffer { pixel in
            guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_TwoComponent16Half else { return }
            let size = VideoSize(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
            motionView = try? texture(pixel, format: .rg16Float, size: size)
        }
        if let forward = motionField.forward {
            forward.withUnsafeBuffer { pixel in
                guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_TwoComponent16Half else { return }
                let size = VideoSize(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
                forwardMotionView = try? texture(pixel, format: .rg16Float, size: size)
            }
        }
        guard let motionTexture = motionView.flatMap({ CVMetalTextureGetTexture($0) }) else { return nil }
        let forwardMotionTexture = forwardMotionView.flatMap { CVMetalTextureGetTexture($0) }
        guard let token = pool.acquire(hasForward: forwardMotionTexture != nil) else { return nil }
        guard let command = queue.makeCommandBuffer(), let select = command.makeComputeCommandEncoder() else {
            return nil
        }
        let sampledMid = selectSize != activeLow
        if sampledMid {
            select.setComputePipelineState(
                forwardMotionTexture != nil ? selectMotionBidirSampleMid : selectMotionSampleMid)
        } else {
            select.setComputePipelineState(forwardMotionTexture != nil ? selectMotionBidir : selectMotion)
        }
        let resolvedReferencePQ =
            hdr10ReferencePQOverride ?? PreviewImageRenderer.hdr10ReferencePQEnabled
        let hdrBits =
            isHDR10PQ
            ? PreviewImageRenderer.hdr10ShaderModeBits(referencePQ: resolvedReferencePQ) : 0
        lastPrecomputedHDRModeBits = hdrBits
        let hudDehalo = hudDehaloOverride ?? Self.hudDehaloEnabled
        let strictFB = strictFBConsistencyOverride ?? Self.strictFBConsistencyEnabled
        let mvGridAlign = mvGridAlignOverride ?? Self.mvGridAlignEnabled
        let motionOOBGuard = motionOOBGuardOverride ?? Self.motionOOBGuardEnabled
        let staticContourGuard = staticContourGuardOverride ?? Self.staticContourGuardEnabled
        let bilateralFlowRescue =
            sampledMid && (bilateralFlowRescueOverride ?? Self.bilateralFlowRescueEnabled)
        let motionFlags =
            hdrBits | (hudDehalo ? 8 : 0) | (Self.shaderSafeFiniteEnabled ? 16 : 0) | (strictFB ? 32 : 0)
            | (mvGridAlign ? 64 : 0) | (motionOOBGuard ? 256 : 0)
            | (staticContourGuard ? 512 : 0) | (bilateralFlowRescue ? 1024 : 0)
        var weights = SIMD4<Float>(
            phase, restoresStaticPixels ? 1 : 0, sharpenStrength ?? detailMode.sharpenStrength,
            Float(motionSize.width))
        var motionParams = SIMD4<Float>(
            1 / Float(motionSize.width), 1 / Float(motionSize.height),
            Float(motionSize.width) / Float(forwardMotionSize.width),
            Float(motionFlags))
        select.setTexture(lowA.luma, index: 0)
        select.setTexture(lowA.chroma, index: 1)
        select.setTexture(lowB.luma, index: 2)
        select.setTexture(lowB.chroma, index: 3)
        select.setTexture(lowMid.luma, index: 4)
        select.setTexture(motionTexture, index: 5)
        select.setTexture(token.texture, index: 6)
        if let forwardMotionTexture { select.setTexture(forwardMotionTexture, index: 7) }
        select.setBytes(&weights, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        select.setBytes(&motionParams, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
        select.dispatchThreads(
            MTLSize(width: selectSize.width, height: selectSize.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        select.endEncoding()
        command.encodeSignalEvent(token.event, value: token.signalValue)
        var retainedList: [Any] = [
            token, selectPrevBuffer, selectCurrBuffer, midpoint, motionField.backward, lowA, lowB, lowMid,
        ]
        if let motionView { retainedList.append(motionView) }
        if let forwardMotionView { retainedList.append(forwardMotionView) }
        if let forward = motionField.forward { retainedList.append(forward) }
        let retained = RetainedMotionInputs(retainedList)
        command.addCompletedHandler { _ in withExtendedLifetime(retained) {} }
        command.commit()
        flushTextureCacheIfDue()
        return token
    }

    /// Builds a read-only recipe so `PreviewImageRenderer` can execute `selectMotion` and midpoint merge
    /// directly into the 10-bit preview drawable without an intermediate 4K 420v pass or CPU wait.
    func makePreviewRecipe(
        previous: VideoFrame, current: VideoFrame, previousLow: CVReadOnlyPixelBuffer,
        currentLow: CVReadOnlyPixelBuffer, midpoint: CVReadOnlyPixelBuffer, phase: Float,
        motionField: MotionFields? = nil, sharpenStrength: Float? = nil,
        precomputeMotionDetail: Bool = HybridInterpolator.precomputeMotionDetailEnabled,
        lowSize: VideoSize? = nil,
        selectPreviousLow: CVReadOnlyPixelBuffer? = nil, selectCurrentLow: CVReadOnlyPixelBuffer? = nil,
        selectLowSize: VideoSize? = nil
    ) -> HybridPreviewRecipe? {
        func isDirectNV12(_ buffer: CVReadOnlyPixelBuffer) -> (valid: Bool, hdr10: Bool) {
            buffer.withUnsafeBuffer { pixel in
                guard CVPixelBufferGetIOSurface(pixel) != nil,
                    CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    CVPixelBufferGetPlaneCount(pixel) == 2,
                    CVPixelBufferGetWidthOfPlane(pixel, 0) == input.width,
                    CVPixelBufferGetHeightOfPlane(pixel, 0) == input.height,
                    input.width.isMultiple(of: 2), input.height.isMultiple(of: 2),
                    CVPixelBufferGetWidthOfPlane(pixel, 1) == input.width / 2,
                    CVPixelBufferGetHeightOfPlane(pixel, 1) == input.height / 2,
                    ((CVBufferCopyAttachment(pixel, kCVImageBufferFieldCountKey, nil) as? NSNumber)?.intValue ?? 1)
                        == 1,
                    PixelConverter.chromaSitingOffset(of: pixel) != nil
                else { return (false, false) }
                let hdr10 = PixelConverter.isHDR10PQ(pixel)
                let matrix = CVBufferCopyAttachment(pixel, kCVImageBufferYCbCrMatrixKey, nil) as? String
                if hdr10 {
                    let ok =
                        matrix == nil
                        || matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String
                        || matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
                    return (ok, true)
                }
                guard let colorSpace = CVBufferCopyAttachment(pixel, kCVImageBufferCGColorSpaceKey, nil),
                    CFEqual(colorSpace, PixelConverter.rec709),
                    matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
                else { return (false, false) }
                return (true, false)
            }
        }
        func isDirectBGRA(_ buffer: CVReadOnlyPixelBuffer) -> (valid: Bool, hdr10: Bool, needsRec709: Bool) {
            buffer.withUnsafeBuffer { pixel in
                guard CVPixelBufferGetIOSurface(pixel) != nil,
                    CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA,
                    CVPixelBufferGetWidth(pixel) == input.width,
                    CVPixelBufferGetHeight(pixel) == input.height,
                    ((CVBufferCopyAttachment(pixel, kCVImageBufferFieldCountKey, nil) as? NSNumber)?.intValue ?? 1)
                        == 1
                else { return (false, false, false) }
                let isHDR10 = PixelConverter.isHDR10PQ(pixel)
                let needsRec709: Bool
                if isHDR10 {
                    needsRec709 = false
                } else if let colorSpace = CVBufferCopyAttachment(pixel, kCVImageBufferCGColorSpaceKey, nil) {
                    if CFEqual(colorSpace, PixelConverter.rec709) {
                        needsRec709 = true
                    } else if CFEqual(colorSpace, PixelConverter.sRGB) {
                        needsRec709 = false
                    } else {
                        return (false, false, false)
                    }
                } else if let transfer = CVBufferCopyAttachment(pixel, kCVImageBufferTransferFunctionKey, nil)
                    as? String
                {
                    if transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String {
                        needsRec709 = true
                    } else if transfer == kCVImageBufferTransferFunction_sRGB as String {
                        needsRec709 = false
                    } else {
                        return (false, false, false)
                    }
                } else {
                    needsRec709 = false
                }
                return (true, isHDR10, needsRec709)
            }
        }
        let prevCheck = isDirectNV12(previous.pixelBuffer)
        let currCheck = isDirectNV12(current.pixelBuffer)
        let recipeHDR10: Bool
        let recipeIsBGRA: Bool
        if prevCheck.valid && currCheck.valid && prevCheck.hdr10 == currCheck.hdr10 {
            recipeHDR10 = prevCheck.hdr10
            recipeIsBGRA = false
        } else if deferredBGRAComposeOverride ?? Self.deferredBGRAComposeEnabled {
            let prevBGRA = isDirectBGRA(previous.pixelBuffer)
            let currBGRA = isDirectBGRA(current.pixelBuffer)
            guard prevBGRA.valid, currBGRA.valid, prevBGRA.hdr10 == currBGRA.hdr10,
                prevBGRA.needsRec709 == currBGRA.needsRec709
            else { return nil }
            recipeHDR10 = prevBGRA.hdr10
            recipeIsBGRA = true
        } else {
            return nil
        }
        let activeLow = lowSize ?? low
        let resolvedSelectPrev =
            selectPreviousLow
            ?? (activeLow != selectSize && motionSize == selectSize
                ? cachedMotionLow.first(where: { $0.source === previous.pixelBuffer })?.low : nil)
        let resolvedSelectCurr =
            selectCurrentLow
            ?? (activeLow != selectSize && motionSize == selectSize
                ? cachedMotionLow.first(where: { $0.source === current.pixelBuffer })?.low : nil)
        let resolvedSelectLowSize: VideoSize? =
            (resolvedSelectPrev != nil && resolvedSelectCurr != nil)
            ? (selectLowSize ?? motionSize) : nil
        let precomputed: PrecomputedMotionDetail?
        if precomputeMotionDetail, !recipeIsBGRA, let motionField {
            precomputed = self.precomputeMotionDetail(
                previousLow: previousLow, currentLow: currentLow, midpoint: midpoint,
                phase: phase, motionField: motionField, isHDR10PQ: recipeHDR10,
                sharpenStrength: sharpenStrength, lowSize: activeLow,
                selectPreviousLow: resolvedSelectPrev, selectCurrentLow: resolvedSelectCurr,
                selectLowSize: resolvedSelectLowSize)
        } else {
            precomputed = nil
        }
        return HybridPreviewRecipe(
            previous: previous.pixelBuffer, current: current.pixelBuffer,
            previousLow: previousLow, currentLow: currentLow, midpoint: midpoint,
            motionBackward: recipeIsBGRA ? nil : motionField?.backward,
            motionForward: recipeIsBGRA ? nil : motionField?.forward,
            phase: phase, sharpenStrength: sharpenStrength ?? detailMode.sharpenStrength,
            restoresStaticPixels: restoresStaticPixels,
            inputSize: input, lowSize: activeLow, motionSize: motionSize, forwardMotionSize: forwardMotionSize,
            selectSize: selectSize, isHDR10PQ: recipeHDR10, isBGRA: recipeIsBGRA,
            precomputedMotionDetail: precomputed,
            selectPreviousLow: resolvedSelectPrev, selectCurrentLow: resolvedSelectCurr,
            selectLowSize: resolvedSelectLowSize)
    }

    /// Upscales VT's midpoint, restores unchanged source pixels, and optionally transfers native high-frequency
    /// detail or applies overshoot-clamped adaptive sharpening.
    func compose(
        previous: VideoFrame, current: VideoFrame, previousLow: CVReadOnlyPixelBuffer,
        currentLow: CVReadOnlyPixelBuffer, midpoint: CVReadOnlyPixelBuffer, phase: Float,
        motionField: MotionFields? = nil, sharpenStrength: Float? = nil, stabilizesSpatialDetail: Bool = false,
        lowSize: VideoSize? = nil,
        selectPreviousLow: CVReadOnlyPixelBuffer? = nil, selectCurrentLow: CVReadOnlyPixelBuffer? = nil,
        selectLowSize: VideoSize? = nil
    ) throws -> CVReadOnlyPixelBuffer {
        try autoreleasepool {
            let activeLow = lowSize ?? low
            guard let first = try reference(previous), let second = try reference(current) else {
                throw PipelineError(AppText("混合插帧不支持此源格式", "Hybrid interpolation does not support this source format."))
            }
            let lowA = try planes(previousLow, size: activeLow)
            let lowB = try planes(currentLow, size: activeLow)
            let lowMid = try planes(midpoint, size: activeLow)
            let resolvedSelectPrev =
                selectPreviousLow
                ?? (activeLow != selectSize && motionSize == selectSize
                    ? cachedMotionLow.first(where: { $0.source === previous.pixelBuffer })?.low : nil)
            let resolvedSelectCurr =
                selectCurrentLow
                ?? (activeLow != selectSize && motionSize == selectSize
                    ? cachedMotionLow.first(where: { $0.source === current.pixelBuffer })?.low : nil)
            let resolvedSelectSize = selectLowSize ?? motionSize
            let selectLowA: Planes
            let selectLowB: Planes
            if let resolvedSelectPrev, let resolvedSelectCurr,
                let mappedA = try? planes(resolvedSelectPrev, size: resolvedSelectSize),
                let mappedB = try? planes(resolvedSelectCurr, size: resolvedSelectSize)
            {
                selectLowA = mappedA
                selectLowB = mappedB
            } else {
                selectLowA = lowA
                selectLowB = lowB
            }
            var motionView: CVMetalTexture?
            var forwardMotionView: CVMetalTexture?
            if let motionField {
                try motionField.backward.withUnsafeBuffer { pixel in
                    guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_TwoComponent16Half else {
                        return
                    }
                    let size = VideoSize(
                        width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
                    motionView = try texture(pixel, format: .rg16Float, size: size)
                }
                if let forward = motionField.forward {
                    try forward.withUnsafeBuffer { pixel in
                        guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_TwoComponent16Half else {
                            return
                        }
                        let size = VideoSize(
                            width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
                        forwardMotionView = try texture(pixel, format: .rg16Float, size: size)
                    }
                }
            }
            let motionTexture = motionView.flatMap { CVMetalTextureGetTexture($0) }
            let forwardMotionTexture = forwardMotionView.flatMap { CVMetalTextureGetTexture($0) }
            let emitNV12 =
                outputsNV12 && first.chroma != nil && second.chroma != nil
                && input.width.isMultiple(of: 2) && input.height.isMultiple(of: 2)
            let isHDR10 = previous.pixelBuffer.withUnsafeBuffer { PixelConverter.isHDR10PQ($0) }
            let isSourceSRGB =
                !emitNV12 && !isHDR10 && previous.pixelBuffer.withUnsafeBuffer { PixelConverter.isSRGB($0) }
            let output = try resolveOutputPool(nv12: emitNV12).makeMutable()
            let motionDetail = motionTexture != nil ? resolveMotionDetailTexture() : nil
            try output.withUnsafeBuffer { raw in
                if isHDR10 {
                    PixelConverter.attachHDR10PQ(to: raw)
                } else if isSourceSRGB {
                    PixelConverter.attachSRGB(to: raw)
                } else {
                    PixelConverter.attach709(to: raw)
                }
                guard let command = queue.makeCommandBuffer() else {
                    throw PipelineError(AppText("无法编码混合插帧", "Could not encode hybrid interpolation."))
                }
                let hudDehalo = hudDehaloOverride ?? Self.hudDehaloEnabled
                let iconEnvelope = iconEnvelopeOverride ?? Self.iconEnvelopeEnabled
                let adaptiveCAS = adaptiveCASOverride ?? Self.adaptiveCASEnabled
                let strictFB = strictFBConsistencyOverride ?? Self.strictFBConsistencyEnabled
                let mvGridAlign = mvGridAlignOverride ?? Self.mvGridAlignEnabled
                let motionOOBGuard = motionOOBGuardOverride ?? Self.motionOOBGuardEnabled
                let shaderGatherOpt = shaderGatherOptOverride ?? Self.shaderGatherOptEnabled
                let staticContourGuard = staticContourGuardOverride ?? Self.staticContourGuardEnabled
                let haloSuppress = haloSuppressOverride ?? Self.haloSuppressEnabled
                let sampledMid = selectSize != activeLow
                let bilateralFlowRescue =
                    sampledMid && (bilateralFlowRescueOverride ?? Self.bilateralFlowRescueEnabled)
                let vtBorderGuard = vtBorderGuardOverride ?? Self.vtBorderGuardEnabled
                let identityLow =
                    (identityHybridSitingFixOverride ?? Self.identityHybridSitingFixEnabled) && input == activeLow
                let resolvedReferencePQ =
                    hdr10ReferencePQOverride ?? PreviewImageRenderer.hdr10ReferencePQEnabled
                let hdrBits =
                    isHDR10
                    ? PreviewImageRenderer.hdr10ShaderModeBits(referencePQ: resolvedReferencePQ) : 0
                let motionFlags =
                    hdrBits | (hudDehalo ? 8 : 0) | (Self.shaderSafeFiniteEnabled ? 16 : 0) | (strictFB ? 32 : 0)
                    | (mvGridAlign ? 64 : 0) | (motionOOBGuard ? 256 : 0)
                    | (staticContourGuard ? 512 : 0) | (bilateralFlowRescue ? 1024 : 0)
                var weights = SIMD4<Float>(
                    phase, restoresStaticPixels ? 1 : 0,
                    sharpenStrength ?? detailMode.sharpenStrength,
                    Float(
                        hdrBits | (hudDehalo ? 4 : 0) | (stabilizesSpatialDetail ? 8 : 0)
                            | (iconEnvelope ? 16 : 0) | (adaptiveCAS ? 32 : 0) | (identityLow ? 64 : 0)
                            | (motionOOBGuard ? 256 : 0) | (shaderGatherOpt ? 512 : 0)
                            | (staticContourGuard ? 1024 : 0) | (haloSuppress ? 2048 : 0)
                            | (bilateralFlowRescue ? 4096 : 0) | (vtBorderGuard ? 8192 : 0)))
                var motionParams = SIMD4<Float>(
                    1 / Float(motionSize.width), 1 / Float(motionSize.height),
                    Float(motionSize.width) / Float(forwardMotionSize.width),
                    Float(motionFlags))
                let useMotion = motionTexture != nil && motionDetail != nil
                if useMotion, let motionTexture, let motionDetail {
                    guard let select = command.makeComputeCommandEncoder() else {
                        throw PipelineError(AppText("无法编码运动筛选", "Could not encode motion selection."))
                    }
                    if sampledMid {
                        select.setComputePipelineState(
                            forwardMotionTexture != nil ? selectMotionBidirSampleMid : selectMotionSampleMid)
                    } else {
                        select.setComputePipelineState(forwardMotionTexture != nil ? selectMotionBidir : selectMotion)
                    }
                    select.setTexture(selectLowA.luma, index: 0)
                    select.setTexture(selectLowA.chroma, index: 1)
                    select.setTexture(selectLowB.luma, index: 2)
                    select.setTexture(selectLowB.chroma, index: 3)
                    select.setTexture(lowMid.luma, index: 4)
                    select.setTexture(motionTexture, index: 5)
                    select.setTexture(motionDetail, index: 6)
                    if let forwardMotionTexture { select.setTexture(forwardMotionTexture, index: 7) }
                    select.setBytes(&weights, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    select.setBytes(&motionParams, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                    select.dispatchThreads(
                        MTLSize(width: selectSize.width, height: selectSize.height, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                    select.endEncoding()
                }
                guard let merge = command.makeComputeCommandEncoder() else {
                    throw PipelineError(AppText("无法编码混合合成", "Could not encode hybrid composition."))
                }
                var retainedViews: [CVMetalTexture] = []
                if emitNV12, let aChroma = first.chroma, let bChroma = second.chroma {
                    let half = VideoSize(width: input.width / 2, height: input.height / 2)
                    let outYView = try texture(raw, format: .r8Unorm, size: input, plane: 0, usage: .shaderWrite)
                    let outUVView = try texture(raw, format: .rg8Unorm, size: half, plane: 1, usage: .shaderWrite)
                    guard let outY = CVMetalTextureGetTexture(outYView),
                        let outUV = CVMetalTextureGetTexture(outUVView)
                    else { throw PipelineError(AppText("无法映射混合插帧 NV12 输出", "Could not map the hybrid NV12 output.")) }
                    retainedViews = [outYView, outUVView]
                    if input.width == activeLow.width * 2 && input.height == activeLow.height * 2 {
                        merge.setComputePipelineState(useMotion ? mergeDetailNV12Out2x : mergeNV12Out2x)
                    } else {
                        merge.setComputePipelineState(useMotion ? mergeDetailNV12Out : mergeNV12Out)
                    }
                    merge.setTexture(first.image, index: 0)
                    merge.setTexture(second.image, index: 1)
                    merge.setTexture(aChroma, index: 2)
                    merge.setTexture(bChroma, index: 3)
                    merge.setTexture(lowA.luma, index: 4)
                    merge.setTexture(lowA.chroma, index: 5)
                    merge.setTexture(lowB.luma, index: 6)
                    merge.setTexture(lowB.chroma, index: 7)
                    merge.setTexture(lowMid.luma, index: 8)
                    merge.setTexture(lowMid.chroma, index: 9)
                    merge.setTexture(outY, index: 10)
                    merge.setTexture(outUV, index: 11)
                    if useMotion, let motionDetail { merge.setTexture(motionDetail, index: 12) }
                    var offsets = SIMD4<Float>(first.offset.x, first.offset.y, second.offset.x, second.offset.y)
                    merge.setBytes(&offsets, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    merge.setBytes(&weights, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                    merge.dispatchThreads(
                        MTLSize(width: half.width, height: half.height, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                } else {
                    let resultView = try texture(raw, format: .bgra8Unorm, size: input, usage: .shaderWrite)
                    guard let result = CVMetalTextureGetTexture(resultView) else {
                        throw PipelineError(AppText("无法编码混合插帧", "Could not encode hybrid interpolation."))
                    }
                    retainedViews = [resultView]
                    if first.chroma == nil {
                        merge.setComputePipelineState(useMotion ? mergeDetailBGRA : mergeBGRA)
                    } else {
                        merge.setComputePipelineState(useMotion ? mergeDetailNV12 : mergeNV12)
                    }
                    merge.setTexture(first.image, index: 0)
                    merge.setTexture(second.image, index: 1)
                    if let a = first.chroma, let b = second.chroma {
                        merge.setTexture(a, index: 2)
                        merge.setTexture(b, index: 3)
                    }
                    merge.setTexture(lowA.luma, index: 4)
                    merge.setTexture(lowA.chroma, index: 5)
                    merge.setTexture(lowB.luma, index: 6)
                    merge.setTexture(lowB.chroma, index: 7)
                    merge.setTexture(lowMid.luma, index: 8)
                    merge.setTexture(lowMid.chroma, index: 9)
                    merge.setTexture(result, index: 10)
                    if useMotion, let motionDetail { merge.setTexture(motionDetail, index: 11) }
                    var offsets = SIMD4<Float>(first.offset.x, first.offset.y, second.offset.x, second.offset.y)
                    merge.setBytes(&offsets, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    merge.setBytes(&weights, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                    merge.dispatchThreads(
                        MTLSize(width: input.width, height: input.height, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                }
                merge.endEncoding()
                withExtendedLifetime(
                    (
                        first, second, lowA, lowB, selectLowA, selectLowB, lowMid, motionView, forwardMotionView,
                        retainedViews
                    )
                ) {
                    command.commit()
                    command.waitUntilCompleted()
                }
                flushTextureCacheIfDue()
                if let error = command.error { throw error }
                guard command.status == .completed else {
                    throw PipelineError(AppText("混合插帧GPU没有完成", "GPU hybrid interpolation did not complete."))
                }
            }
            return CVReadOnlyPixelBuffer(output)
        }
    }

    private struct Source {
        let image: any MTLTexture
        let chroma: (any MTLTexture)?
        let offset: SIMD2<Float>
        let views: [CVMetalTexture]
    }

    private struct Planes {
        let luma: any MTLTexture
        let chroma: any MTLTexture
        let views: [CVMetalTexture]
    }

    private func reference(_ frame: VideoFrame) throws -> Source? {
        var source: Source?
        try frame.pixelBuffer.withUnsafeBuffer { pixel in
            let format = CVPixelBufferGetPixelFormatType(pixel)
            if format == kCVPixelFormatType_32BGRA {
                let view = try texture(pixel, format: .bgra8Unorm, size: input)
                guard let image = CVMetalTextureGetTexture(view) else { return }
                source = Source(image: image, chroma: nil, offset: .zero, views: [view])
                return
            }
            guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, CVPixelBufferGetPlaneCount(pixel) == 2,
                CVPixelBufferGetWidthOfPlane(pixel, 0) == input.width,
                CVPixelBufferGetHeightOfPlane(pixel, 0) == input.height
            else { return }
            let siting = PixelConverter.chromaSitingOffset(of: pixel) ?? .zero
            let luma = try texture(pixel, format: .r8Unorm, size: input)
            let chroma = try texture(
                pixel, format: .rg8Unorm, size: VideoSize(width: input.width / 2, height: input.height / 2), plane: 1)
            guard let lumaTexture = CVMetalTextureGetTexture(luma), let chromaTexture = CVMetalTextureGetTexture(chroma)
            else { return }
            source = Source(
                image: lumaTexture, chroma: chromaTexture,
                offset: siting / SIMD2(Float(input.width), Float(input.height)), views: [luma, chroma])
        }
        return source
    }

    private func planes(_ buffer: CVReadOnlyPixelBuffer, size: VideoSize) throws -> Planes {
        var result: Planes?
        try buffer.withUnsafeBuffer { pixel in
            let luma = try texture(pixel, format: .r8Unorm, size: size)
            let chroma = try texture(
                pixel, format: .rg8Unorm, size: VideoSize(width: size.width / 2, height: size.height / 2), plane: 1)
            guard let lumaTexture = CVMetalTextureGetTexture(luma), let chromaTexture = CVMetalTextureGetTexture(chroma)
            else { return }
            result = Planes(luma: lumaTexture, chroma: chromaTexture, views: [luma, chroma])
        }
        guard let result else {
            throw PipelineError(AppText("无法映射混合插帧的 420v 平面", "Could not map the hybrid 420v planes."))
        }
        return result
    }

    private func texture(
        _ pixel: CVPixelBuffer, format: MTLPixelFormat, size: VideoSize, plane: Int = 0,
        usage: MTLTextureUsage = .shaderRead
    ) throws -> CVMetalTexture {
        var result: CVMetalTexture?
        let attributes = [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary
        guard
            CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixel, attributes, format, size.width, size.height, plane, &result) == kCVReturnSuccess,
            let result, CVMetalTextureGetTexture(result) != nil
        else { throw PipelineError(AppText("无法映射混合插帧纹理", "Could not map the hybrid interpolation textures.")) }
        return result
    }

    private func flushTextureCacheIfDue() {
        guard PreviewImageRenderer.periodicTextureCacheFlushEnabled else { return }
        textureCacheFlushCounter &+= 1
        if textureCacheFlushCounter >= 60 {
            textureCacheFlushCounter = 0
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    /// Halves a 420v Rec.709 surface on the CPU using SIMD halving adds (ARM64 urhadd/uhadd), matching
    /// `shrinkLuma`/`shrinkChroma` across all six supported chroma sitings without a GPU round trip.
    /// When `fused` is true, large 4K -> 1080p surfaces execute luma and chroma inside one 4-strip parallel barrier.
    static func shrinkNV12HalfOnCPU(
        from source: CVReadOnlyPixelBuffer, sourceSize: VideoSize,
        to destination: borrowing CVMutablePixelBuffer, targetSize: VideoSize,
        fused: Bool = HybridInterpolator.fusedCPUShrinkEnabled
    ) -> Bool {
        source.withUnsafeBuffer { src in
            guard CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                CVPixelBufferGetPlaneCount(src) == 2,
                CVPixelBufferGetWidthOfPlane(src, 0) == sourceSize.width,
                CVPixelBufferGetHeightOfPlane(src, 0) == sourceSize.height,
                sourceSize.width == targetSize.width * 2, sourceSize.height == targetSize.height * 2,
                targetSize.width % 16 == 0, targetSize.width > 0, targetSize.height > 0,
                (targetSize.width / 2) * 2 % 16 == 0, targetSize.height % 2 == 0,
                let siting = PixelConverter.chromaSitingOffset(of: src),
                siting.x == 0 || siting.x == 0.5,
                siting.y == 0 || siting.y == 0.5 || siting.y == -0.5
            else { return false }
            return destination.withUnsafeBuffer { dst in
                guard CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess else { return false }
                defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
                guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return false }
                defer { CVPixelBufferUnlockBaseAddress(dst, []) }
                guard let srcY = CVPixelBufferGetBaseAddressOfPlane(src, 0),
                    let dstY = CVPixelBufferGetBaseAddressOfPlane(dst, 0),
                    let srcUV = CVPixelBufferGetBaseAddressOfPlane(src, 1),
                    let dstUV = CVPixelBufferGetBaseAddressOfPlane(dst, 1)
                else { return false }
                let srcYRow = CVPixelBufferGetBytesPerRowOfPlane(src, 0)
                let dstYRow = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
                let srcUVRow = CVPixelBufferGetBytesPerRowOfPlane(src, 1)
                let dstUVRow = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)
                let lowChromaBytes = targetSize.width
                let lowChromaHeight = targetSize.height / 2
                let srcChromaHeight = sourceSize.height / 2
                guard srcYRow >= sourceSize.width, dstYRow >= targetSize.width,
                    srcUVRow >= sourceSize.width, dstUVRow >= lowChromaBytes
                else { return false }

                if fused && targetSize.width * targetSize.height >= 1_000_000 {
                    let srcYAddr = Int(bitPattern: srcY)
                    let dstYAddr = Int(bitPattern: dstY)
                    let srcUVAddr = Int(bitPattern: srcUV)
                    let dstUVAddr = Int(bitPattern: dstUV)
                    let strips = 4
                    DispatchQueue.concurrentPerform(iterations: strips) { strip in
                        let startY = strip * targetSize.height / strips
                        let endY = (strip + 1) * targetSize.height / strips
                        if endY > startY,
                            let ySrc = UnsafeRawPointer(bitPattern: srcYAddr),
                            let yDst = UnsafeMutableRawPointer(bitPattern: dstYAddr)
                        {
                            Self.shrinkLumaRows(
                                from: ySrc, sourceRow: srcYRow, to: yDst, destinationRow: dstYRow,
                                width: targetSize.width, startY: startY, endY: endY)
                        }
                        let startUV = strip * lowChromaHeight / strips
                        let endUV = (strip + 1) * lowChromaHeight / strips
                        if endUV > startUV,
                            let uvSrc = UnsafeRawPointer(bitPattern: srcUVAddr),
                            let uvDst = UnsafeMutableRawPointer(bitPattern: dstUVAddr)
                        {
                            Self.shrinkChromaRows(
                                from: uvSrc, sourceRow: srcUVRow, sourceHeight: srcChromaHeight,
                                to: uvDst, destinationRow: dstUVRow, rowBytes: lowChromaBytes,
                                startY: startUV, endY: endUV, siting: siting)
                        }
                    }
                } else {
                    Self.shrinkLumaHalf(
                        from: srcY, sourceRow: srcYRow, to: dstY, destinationRow: dstYRow,
                        width: targetSize.width, height: targetSize.height)
                    Self.shrinkChromaHalf(
                        from: srcUV, sourceRow: srcUVRow, sourceHeight: srcChromaHeight,
                        to: dstUV, destinationRow: dstUVRow,
                        rowBytes: lowChromaBytes, height: lowChromaHeight, siting: siting)
                }
                CVPixelBufferFillExtendedPixels(dst)
                PixelConverter.attach709(to: dst)
                return true
            }
        }
    }

    @inline(__always)
    private static func urhadd(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>) -> SIMD16<UInt8> {
        (a | b) &- ((a ^ b) &>> 1)
    }

    @inline(__always)
    private static func uhadd(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>) -> SIMD16<UInt8> {
        (a & b) &+ ((a ^ b) &>> 1)
    }

    /// (3*a + 4*b + c) / 8 without widening, matching the +0.25 texel shift of left/top siting.
    @inline(__always)
    private static func weighted341(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>, _ c: SIMD16<UInt8>) -> SIMD16<UInt8> {
        uhadd(b, urhadd(a, urhadd(a, c)))
    }

    private static func shrinkLumaRows(
        from srcBase: UnsafeRawPointer, sourceRow: Int, to dstBase: UnsafeMutableRawPointer, destinationRow: Int,
        width: Int, startY: Int, endY: Int
    ) {
        for y in startY..<endY {
            let r0 = srcBase.advanced(by: (y * 2) * sourceRow)
            let r1 = srcBase.advanced(by: (y * 2 + 1) * sourceRow)
            let out = dstBase.advanced(by: y * destinationRow)
            var x = 0
            while x < width {
                let sx = x * 2
                let v0 = urhadd(
                    r0.loadUnaligned(fromByteOffset: sx, as: SIMD16<UInt8>.self),
                    r1.loadUnaligned(fromByteOffset: sx, as: SIMD16<UInt8>.self))
                let v1 = urhadd(
                    r0.loadUnaligned(fromByteOffset: sx + 16, as: SIMD16<UInt8>.self),
                    r1.loadUnaligned(fromByteOffset: sx + 16, as: SIMD16<UInt8>.self))
                let even = SIMD16<UInt8>(lowHalf: v0.evenHalf, highHalf: v1.evenHalf)
                let odd = SIMD16<UInt8>(lowHalf: v0.oddHalf, highHalf: v1.oddHalf)
                out.storeBytes(of: uhadd(even, odd), toByteOffset: x, as: SIMD16<UInt8>.self)
                x += 16
            }
        }
    }

    private static func shrinkLumaHalf(
        from src: UnsafeRawPointer, sourceRow: Int, to dst: UnsafeMutableRawPointer, destinationRow: Int,
        width: Int, height: Int
    ) {
        let srcAddr = Int(bitPattern: src)
        let dstAddr = Int(bitPattern: dst)
        let strips = width * height >= 1_000_000 ? 4 : 1
        let work: @Sendable (Int) -> Void = { strip in
            let startY = strip * height / strips
            let endY = (strip + 1) * height / strips
            guard endY > startY,
                let srcBase = UnsafeRawPointer(bitPattern: srcAddr),
                let dstBase = UnsafeMutableRawPointer(bitPattern: dstAddr)
            else { return }
            Self.shrinkLumaRows(
                from: srcBase, sourceRow: sourceRow, to: dstBase, destinationRow: destinationRow,
                width: width, startY: startY, endY: endY)
        }
        if strips > 1 {
            DispatchQueue.concurrentPerform(iterations: strips, execute: work)
        } else {
            work(0)
        }
    }

    private static func shrinkChromaRows(
        from srcBase: UnsafeRawPointer, sourceRow: Int, sourceHeight: Int,
        to dstBase: UnsafeMutableRawPointer, destinationRow: Int,
        rowBytes: Int, startY: Int, endY: Int, siting: SIMD2<Float>
    ) {
        let shiftRight = siting.x > 0
        let shiftDown = siting.y > 0
        let shiftUp = siting.y < 0
        for y in startY..<endY {
            let y0 = y * 2
            let y1 = y0 + 1
            let r0 = srcBase.advanced(by: y0 * sourceRow)
            let r1 = srcBase.advanced(by: y1 * sourceRow)
            let rExtra: UnsafeRawPointer?
            if shiftDown {
                rExtra = srcBase.advanced(by: min(y0 + 2, sourceHeight - 1) * sourceRow)
            } else if shiftUp {
                rExtra = srcBase.advanced(by: max(y0 - 1, 0) * sourceRow)
            } else {
                rExtra = nil
            }
            let out = dstBase.advanced(by: y * destinationRow)
            @inline(__always)
            func vertical(_ byteOffset: Int) -> SIMD16<UInt8> {
                let a = r0.loadUnaligned(fromByteOffset: byteOffset, as: SIMD16<UInt8>.self)
                let b = r1.loadUnaligned(fromByteOffset: byteOffset, as: SIMD16<UInt8>.self)
                guard let rExtra else { return urhadd(a, b) }
                let extra = rExtra.loadUnaligned(fromByteOffset: byteOffset, as: SIMD16<UInt8>.self)
                return shiftDown ? weighted341(a, b, extra) : weighted341(b, a, extra)
            }
            @inline(__always)
            func verticalPair(_ byteOffset: Int) -> UInt16 {
                let a = r0.loadUnaligned(fromByteOffset: byteOffset, as: SIMD2<UInt8>.self)
                let b = r1.loadUnaligned(fromByteOffset: byteOffset, as: SIMD2<UInt8>.self)
                let result: SIMD2<UInt8>
                if let rExtra {
                    let extra = rExtra.loadUnaligned(fromByteOffset: byteOffset, as: SIMD2<UInt8>.self)
                    let p0 = shiftDown ? a : b
                    let p1 = shiftDown ? b : a
                    let avg02 = (p0 | extra) &- ((p0 ^ extra) &>> 1)
                    let avg0 = (p0 | avg02) &- ((p0 ^ avg02) &>> 1)
                    result = (p1 & avg0) &+ ((p1 ^ avg0) &>> 1)
                } else {
                    result = (a | b) &- ((a ^ b) &>> 1)
                }
                return unsafeBitCast(result, to: UInt16.self)
            }
            var x = 0
            while x < rowBytes {
                let sx = x * 2
                let u0 = unsafeBitCast(vertical(sx), to: SIMD8<UInt16>.self)
                let u1 = unsafeBitCast(vertical(sx + 16), to: SIMD8<UInt16>.self)
                let p0Pairs = SIMD8<UInt16>(lowHalf: u0.evenHalf, highHalf: u1.evenHalf)
                let p1Pairs = SIMD8<UInt16>(lowHalf: u0.oddHalf, highHalf: u1.oddHalf)
                let p0 = unsafeBitCast(p0Pairs, to: SIMD16<UInt8>.self)
                let p1 = unsafeBitCast(p1Pairs, to: SIMD16<UInt8>.self)
                if !shiftRight {
                    out.storeBytes(of: uhadd(p0, p1), toByteOffset: x, as: SIMD16<UInt8>.self)
                } else {
                    let nextPair = x + 16 < rowBytes ? verticalPair(sx + 32) : p1Pairs[7]
                    let p2Pairs = SIMD8<UInt16>(
                        p0Pairs[1], p0Pairs[2], p0Pairs[3], p0Pairs[4],
                        p0Pairs[5], p0Pairs[6], p0Pairs[7], nextPair)
                    let p2 = unsafeBitCast(p2Pairs, to: SIMD16<UInt8>.self)
                    out.storeBytes(of: weighted341(p0, p1, p2), toByteOffset: x, as: SIMD16<UInt8>.self)
                }
                x += 16
            }
        }
    }

    private static func shrinkChromaHalf(
        from src: UnsafeRawPointer, sourceRow: Int, sourceHeight: Int,
        to dst: UnsafeMutableRawPointer, destinationRow: Int,
        rowBytes: Int, height: Int, siting: SIMD2<Float>
    ) {
        let srcAddr = Int(bitPattern: src)
        let dstAddr = Int(bitPattern: dst)
        let strips = rowBytes * height >= 500_000 ? 4 : 1
        let work: @Sendable (Int) -> Void = { strip in
            let startY = strip * height / strips
            let endY = (strip + 1) * height / strips
            guard endY > startY,
                let srcBase = UnsafeRawPointer(bitPattern: srcAddr),
                let dstBase = UnsafeMutableRawPointer(bitPattern: dstAddr)
            else { return }
            Self.shrinkChromaRows(
                from: srcBase, sourceRow: sourceRow, sourceHeight: sourceHeight,
                to: dstBase, destinationRow: destinationRow,
                rowBytes: rowBytes, startY: startY, endY: endY, siting: siting)
        }
        if strips > 1 {
            DispatchQueue.concurrentPerform(iterations: strips, execute: work)
        } else {
            work(0)
        }
    }
}
