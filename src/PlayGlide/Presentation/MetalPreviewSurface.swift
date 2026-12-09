import AppKit
import CoreFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import Darwin
import Dispatch
import Metal
import MetalFX
import QuartzCore
import SwiftUI
import Synchronization
import os

struct DeferredHybridUnavailableError: Error {}

/// Fit the complete window content to the actual drawable, removing only padding
/// added by the capture canvas. Browser controls and source-owned black bars remain content.
func fittedPreviewImage(_ image: CIImage, inputSize: VideoSize, contentRect: CGRect?, bounds: CGRect) -> CIImage {
    var content = image
    if let contentRect {
        let scale = CGAffineTransform(
            scaleX: image.extent.width / CGFloat(inputSize.width),
            y: image.extent.height / CGFloat(inputSize.height))
        let rect = contentRect.applying(scale)
            .offsetBy(dx: image.extent.minX, dy: image.extent.minY).intersection(image.extent)
        if !rect.isNull, !rect.isEmpty { content = image.cropped(to: rect) }
    }
    let source = content.extent
    let factor = min(bounds.width / source.width, bounds.height / source.height)
    let normalized = content.transformed(by: CGAffineTransform(translationX: -source.minX, y: -source.minY))
    let scaled: CIImage
    if factor < 0.9999 {
        scaled = normalized.applyingFilter(
            "CILanczosScaleTransform", parameters: [kCIInputScaleKey: factor, kCIInputAspectRatioKey: 1])
    } else {
        scaled = normalized.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
    }
    let target = CGRect(
        x: bounds.midX - source.width * factor / 2, y: bounds.midY - source.height * factor / 2,
        width: source.width * factor, height: source.height * factor)
    return scaled.transformed(by: CGAffineTransform(translationX: target.minX, y: target.minY)).cropped(to: target)
        .composited(over: CIImage(color: .black).cropped(to: bounds)).cropped(to: bounds)
}

/// Owned by one executor and Metal queue. Native 1:1/upscaled frames render directly to
/// framebufferOnly drawables via Metal without Core Image or intermediate 4K copies; downsampled
/// or non-standard color inputs use bounded private Core Image caches presented via a RenderPass.
final class PreviewImageRenderer {
    private struct Key: Equatable {
        let frame: UUID
        let generation: UUID
        let compare: Bool
        let size: VideoSize
        let format: UInt
        let hdrModeBits: Int
    }
    private struct OriginalKey: Equatable {
        let generation: UUID
        let sequence: Int64
        let buffer: ObjectIdentifier
        let content: CGRect?
        let canvas: VideoSize
        let format: UInt
        let isHDR10PQ: Bool
    }
    private struct SourceUniforms {
        var fitRect: SIMD4<Float>
        var fitMax: SIMD4<Float>
        var uvRect: SIMD4<Float>
        var clampRect: SIMD4<Float>
        var flags: SIMD4<Float>
    }
    private struct PreviewUniforms {
        var primary: SourceUniforms
        var original: SourceUniforms
        var split: SIMD4<Float>
        var post: SIMD4<Float>
    }
    private struct HybridPreviewUniforms {
        var primary: SourceUniforms
        var split: SIMD4<Float>
        var offsets: SIMD4<Float>
        var weights: SIMD4<Float>
        var post: SIMD4<Float>
    }
    private struct HybridPipelineKey: Hashable {
        let format: UInt
        let hasMotion: Bool
        let isBGRA: Bool
    }
    private struct SelectMotionKey: Hashable {
        let hasForwardMotion: Bool
        let sampleMid: Bool
    }
    private struct MetalSource {
        let primary: any MTLTexture
        let chroma: (any MTLTexture)?
        let views: [CVMetalTexture]
        let size: VideoSize
        let contentRect: CGRect?
        let isNV12: Bool
        let needsRec709ToSRGB: Bool
        var isHDR10PQ = false
        /// Normalized offset from chroma texel centers to the sample positions of the surface's 4:2:0 siting.
        var chromaOffset = SIMD2<Float>(0, 0)
    }
    private final class RetainedMetalTextures: @unchecked Sendable {
        let views: [CVMetalTexture]
        init(_ views: [CVMetalTexture]) { self.views = views }
    }
    private final class InFlightTextureCounter: Sendable {
        private let count = Mutex<Int>(0)
        var value: Int { count.withLock { $0 } }
        func increment(by delta: Int) { count.withLock { $0 += delta } }
        func decrement(by delta: Int) { count.withLock { $0 = max(0, $0 - delta) } }
    }

    static let hybridEdgeRefineEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_EDGE_REFINE"] != "0"
    static let hybridWindowAAEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_WINDOW_AA"] != "0"
    static let hdr10SoftBlackToeEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_HDR10_SOFT_TOE"] != "0"
    /// Strict ITU-R BT.2100 reference PQ decode without shadow gamma crush or chroma boost
    /// (`PLAYGLIDE_HDR10_REFERENCE_PQ=1`).
    static let hdr10ReferencePQEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_HDR10_REFERENCE_PQ"] == "1"
    static func hdr10ShaderModeBits(referencePQ: Bool) -> Int {
        if referencePQ { return 3 }
        return hdr10SoftBlackToeEnabled ? 2 : 1
    }
    /// Prewarm preview render and motion-selection Metal pipeline states off the display link callback
    /// (`PLAYGLIDE_PREWARM_PIPELINES=0` opts out for cold-start A/B comparison).
    static let prewarmPipelinesEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_PREWARM_PIPELINES"] != "0"
    /// Optional 5-tap overshoot-clamped RCAS applied symmetrically to original and midpoint frames
    /// (`PLAYGLIDE_GLOBAL_RCAS=0.0..1.0`; unset or `0` disables).
    static let globalRCASStrength: Float = {
        guard
            let raw = ProcessInfo.processInfo.environment["PLAYGLIDE_GLOBAL_RCAS"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty,
            let value = Float(raw), value.isFinite, value > 0
        else { return 0 }
        return min(1, value)
    }()
    /// Luma-guided 2×2 joint-bilateral 4:2:0 → 4:4:4 chroma upsampling to suppress color bleeding on
    /// saturated UI/text edges (`PLAYGLIDE_BILATERAL_CHROMA=1`).
    static let bilateralChromaEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_BILATERAL_CHROMA"] == "1"
    /// Gradient-preserving 2-tap symmetric luma debanding for 8-bit UVC HDR10 PQ inputs before YCbCr→RGB decode
    /// (`PLAYGLIDE_HDR10_DEBAND=0` opts out for A/B rollback). Strictly bypasses high-contrast text and micro-texture edges.
    static let hdr10DebandEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_HDR10_DEBAND"] != "0"
    /// Run HDR10 luma debanding before moving-detail injection and CAS/RCAS at full source pixel scale
    /// (`PLAYGLIDE_PRE_DETAIL_HDR_DEBAND=0` restores legacy post-RCAS `lowMidTex` debanding for A/B rollback).
    static let preDetailHDRDebandEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_PRE_DETAIL_HDR_DEBAND"] != "0"
    /// Opt-in full +/-1 LSB triangular PDF dither (`PLAYGLIDE_TPDF_FULL_2LSB=1`); default preserves the
    /// calibrated 0.5 LSB TPDF amplitude (`[-0.5, +0.5]` LSB) for 10-bit OLED quiet dark gradients.
    static let full2LSBDitherEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_TPDF_FULL_2LSB"] == "1"
    /// Periodically flush `CVMetalTextureCache` every 60 frames after command submission to prevent unbounded
    /// internal cache growth over multi-hour sessions (`PLAYGLIDE_PERIODIC_TEXTURE_CACHE_FLUSH=0` opts out).
    static let periodicTextureCacheFlushEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_PERIODIC_TEXTURE_CACHE_FLUSH"] != "0"

    private let device: any MTLDevice
    private let context: CIContext
    private let caching: Bool
    private let prefersDirectDownsampling: Bool
    private let spatialPrecision: SpatialUpscaler.Precision
    private let renderLibrary: (any MTLLibrary)?
    private(set) var loadedFromPrecompiledMetallib = false
    private let textureCache: CVMetalTextureCache?
    private var renderPipelines: [MTLPixelFormat: any MTLRenderPipelineState] = [:]
    private var hybridRenderPipelines: [HybridPipelineKey: any MTLRenderPipelineState] = [:]
    private var selectMotionPipelines: [SelectMotionKey: any MTLComputePipelineState] = [:]
    private var hybridMotionDetailTexture: (any MTLTexture)?
    private var hybridMotionDetailFrameID: UUID?
    private var hybridMotionDetailHasForward = false
    private(set) var selectMotionDispatches = 0
    private(set) var precomputedMotionUses = 0
    private(set) var pipelineCreations = 0
    private var spatial: SpatialUpscaler?
    var activeSpatialPixelFormat: MTLPixelFormat? { spatial?.activePixelFormat }
    private var texture: (any MTLTexture)?
    private var key: Key?
    private var writer: (any MTLCommandBuffer)?
    private var originalTexture: (any MTLTexture)?
    private var originalKey: OriginalKey?
    private var originalWriter: (any MTLCommandBuffer)?
    private var textureCacheFlushCounter = 0
    private(set) var directRenders = 0
    private(set) var fullRenders = 0
    private(set) var cacheHits = 0
    private(set) var originalRenders = 0
    private(set) var originalCacheHits = 0
    private(set) var spatialUpscales = 0
    private(set) var deferredHybridFallbacks = 0
    private(set) var deferredHybridFallbackFailures = 0
    private let inFlightTextureCounter = InFlightTextureCounter()
    var inFlightTextureViewCount: Int { inFlightTextureCounter.value }
    private(set) var lastRetainedTextureViewCount = 0
    /// Test hook to inject CVMetalTexture mapping failures without altering production behavior.
    var failTextureMapping: ((CVPixelBuffer, Int) -> Bool)?
    /// Optional overrides for deterministic GPU tests without mutating process environment variables.
    var spatialDeferredComposeOverride: Bool?
    var spatialMovingDetailOverride: Bool?
    var iconEnvelopeOverride: Bool?
    var hudDehaloOverride: Bool?
    var adaptiveCASOverride: Bool?
    var globalRCASOverride: Float?
    var bilateralChromaOverride: Bool?
    var hdr10ReferencePQOverride: Bool?
    var hdr10DebandOverride: Bool?
    var preDetailHDRDebandOverride: Bool?
    var strictFBConsistencyOverride: Bool?
    var identityHybridSitingFixOverride: Bool?
    var mvGridAlignOverride: Bool?
    var motionOOBGuardOverride: Bool?
    var full2LSBDitherOverride: Bool?
    var shaderGatherOptOverride: Bool?
    var staticContourGuardOverride: Bool?
    var haloSuppressOverride: Bool?
    var bilateralFlowRescueOverride: Bool?
    var vtBorderGuardOverride: Bool?
    private var resolvedReferencePQ: Bool { hdr10ReferencePQOverride ?? Self.hdr10ReferencePQEnabled }
    /// The frame whose MetalFX output is still in the upscaler's output texture.
    private var spatialKey: Key?
    private var reusedSpatialOutput = false

    private static let logger = Logger(subsystem: "com.eliosxie.PlayGlide", category: "PreviewImageRenderer")
    private(set) var shaderLoadErrorDescription: String?

    init(
        device: any MTLDevice, context: CIContext, caching: Bool = true, prefersDirectDownsampling: Bool = true,
        spatialPrecision: SpatialUpscaler.Precision = SpatialUpscaler.configuredPrecision
    ) {
        self.device = device
        self.context = context
        self.caching = caching
        self.prefersDirectDownsampling = prefersDirectDownsampling
        self.spatialPrecision = spatialPrecision
        do {
            let loaded = try MetalLibraryLoader.loadLibrary(
                device: device,
                requiredFunctions: [
                    "previewVertex", "previewFragment", "previewSelectMotion", "previewHybridFragment",
                    "previewHybridBGRAFragment",
                ],
                shaderFile: "PreviewShaders.metal")
            renderLibrary = loaded.library
            loadedFromPrecompiledMetallib = loaded.precompiled
            shaderLoadErrorDescription = nil
        } catch {
            renderLibrary = nil
            loadedFromPrecompiledMetallib = false
            shaderLoadErrorDescription = String(describing: error)
            let message = error.localizedDescription
            Self.logger.error("Failed to load PreviewShaders Metal library: \(message, privacy: .public)")
        }
        var cache: CVMetalTextureCache?
        let attributes = [kCVMetalTextureCacheMaximumTextureAgeKey as String: 1.0] as CFDictionary
        if CVMetalTextureCacheCreate(nil, attributes, device, nil, &cache) == kCVReturnSuccess {
            textureCache = cache
        } else {
            textureCache = nil
        }
    }

    func reset() {
        texture = nil
        key = nil
        writer = nil
        originalTexture = nil
        originalKey = nil
        originalWriter = nil
        spatial = nil
        spatialKey = nil
        hybridMotionDetailTexture = nil
        hybridMotionDetailFrameID = nil
        textureCacheFlushCounter = 0
        if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
    }

    func flushTextureCacheIfDue() {
        guard Self.periodicTextureCacheFlushEnabled, let textureCache else { return }
        textureCacheFlushCounter &+= 1
        if textureCacheFlushCounter >= 60 {
            textureCacheFlushCounter = 0
            CVMetalTextureCacheFlush(textureCache, 0)
        }
    }

    private func retainTextureViews(_ views: [CVMetalTexture], untilCompleted command: any MTLCommandBuffer) {
        lastRetainedTextureViewCount = views.count
        guard !views.isEmpty else { return }
        let count = views.count
        let counter = inFlightTextureCounter
        counter.increment(by: count)
        let retained = RetainedMetalTextures(views)
        command.addCompletedHandler { _ in
            withExtendedLifetime(retained) {}
            counter.decrement(by: count)
        }
    }

    @discardableResult
    func encode(
        _ frame: PresentationFrame, compare: Bool, pqOutput: Bool = false, linearEDROutput: Bool = false,
        to destination: any MTLTexture,
        command: any MTLCommandBuffer
    ) throws -> Bool {
        let size = VideoSize(width: destination.width, height: destination.height)
        let isHDR10Input =
            frame.hybridRecipe?.isHDR10PQ
            ?? frame.video.pixelBuffer.withUnsafeBuffer { PixelConverter.isHDR10PQ($0) }
        let hdrBits = isHDR10Input ? Self.hdr10ShaderModeBits(referencePQ: resolvedReferencePQ) : 0
        let next = Key(
            frame: frame.id, generation: frame.generation, compare: compare, size: size,
            format: destination.pixelFormat.rawValue, hdrModeBits: hdrBits)
        var pendingViews: [CVMetalTexture] = []
        if let recipe = frame.hybridRecipe {
            if !frame.spatial,
                try encodeDeferredHybrid(
                    frame, recipe: recipe, compare: compare, pqOutput: pqOutput, linearEDROutput: linearEDROutput,
                    to: destination, size: size,
                    command: command, retainedViews: &pendingViews)
            {
                retainTextureViews(pendingViews, untilCompleted: command)
                key = nil
                writer = nil
                directRenders += 1
                fullRenders += 1
                return false
            }
            if frame.spatial, spatialDeferredComposeOverride ?? HybridInterpolator.spatialDeferredComposeEnabled,
                try encodeDeferredHybridSpatial(
                    frame, recipe: recipe, compare: compare, pqOutput: pqOutput, linearEDROutput: linearEDROutput,
                    to: destination, command: command,
                    retainedViews: &pendingViews)
            {
                retainTextureViews(pendingViews, untilCompleted: command)
                key = nil
                writer = nil
                directRenders += 1
                if reusedSpatialOutput { cacheHits += 1 } else { fullRenders += 1 }
                return reusedSpatialOutput
            }
            if HybridInterpolator.deferredFallbackMidpointEnabled {
                if try encodeDeferredHybridFallback(
                    frame, recipe: recipe, compare: compare, pqOutput: pqOutput, linearEDROutput: linearEDROutput,
                    to: destination, size: size,
                    command: command, retainedViews: &pendingViews)
                {
                    retainTextureViews(pendingViews, untilCompleted: command)
                    key = nil
                    writer = nil
                    deferredHybridFallbacks += 1
                    directRenders += 1
                    if reusedSpatialOutput { cacheHits += 1 } else { fullRenders += 1 }
                    return reusedSpatialOutput
                }
                deferredHybridFallbackFailures += 1
                throw DeferredHybridUnavailableError()
            }
        }
        let downsampling = requiresCoreImageDownsampling(frame, compare: compare, output: size)
        if !downsampling,
            try encodeDirectMetal(
                frame, compare: compare, pqOutput: pqOutput, linearEDROutput: linearEDROutput,
                to: destination, size: size, command: command,
                retainedViews: &pendingViews)
        {
            retainTextureViews(pendingViews, untilCompleted: command)
            key = nil
            writer = nil
            directRenders += 1
            // A redraw of the same frame reads the previous MetalFX output instead of upscaling again.
            if reusedSpatialOutput { cacheHits += 1 } else { fullRenders += 1 }
            return reusedSpatialOutput
        }
        lastRetainedTextureViewCount = 0
        let reusable =
            writer.map { $0.status == .committed || $0.status == .scheduled || $0.status == .completed } ?? false
        if caching, key == next, reusable, let texture {
            try presentCachedTexture(
                texture, isHDR10PQ: isHDR10Input, pqOutput: pqOutput, linearEDROutput: linearEDROutput,
                to: destination, command: command)
            cacheHits += 1
            return true
        }
        key = nil
        writer = nil
        var completed = false
        defer {
            if !completed {
                key = nil
                writer = nil
                originalKey = nil
                originalWriter = nil
            }
        }
        let ciFormat: MTLPixelFormat =
            (isHDR10Input || destination.pixelFormat == .bgr10a2Unorm || destination.pixelFormat == .rgba16Float)
            ? .rgba16Float : destination.pixelFormat
        let ciColorSpace = isHDR10Input ? PixelConverter.itur2100PQ : PixelConverter.sRGB
        let intermediate: (any MTLTexture)?
        if caching, size.pixels <= InputPreset.uhd4K.size.pixels {
            if texture?.width != size.width || texture?.height != size.height
                || texture?.pixelFormat != ciFormat
            {
                texture = makeIntermediateTexture(size: size, format: ciFormat)
            }
            intermediate = texture
        } else {
            texture = nil
            intermediate =
                !isHDR10Input && !pqOutput && !linearEDROutput && destination.usage.contains(.shaderWrite)
                    && destination.pixelFormat == ciFormat
                ? nil : makeIntermediateTexture(size: size, format: ciFormat)
        }
        let target = intermediate ?? destination
        let video = frame.video
        var image = video.pixelBuffer.withUnsafeBuffer { CIImage(cvPixelBuffer: $0) }
        if frame.spatial {
            if spatial == nil { spatial = SpatialUpscaler(device: device, precision: spatialPrecision) }
            guard let spatial else {
                throw PipelineError(AppText("Spatial 资源不可用", "MetalFX Spatial resources are unavailable."))
            }
            // The Core Image path overwrites the shared MetalFX output.
            spatialKey = nil
            image = try spatial.encode(
                image, input: video.size, output: frame.outputSize, context: context, command: command,
                hdr10PQ: isHDR10Input)
        }
        let bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        let fitted = fittedPreviewImage(image, inputSize: video.size, contentRect: video.contentRect, bounds: bounds)
        if compare {
            let left = CGRect(x: bounds.minX, y: bounds.minY, width: floor(bounds.width / 2), height: bounds.height)
            let right = CGRect(x: left.maxX, y: bounds.minY, width: bounds.maxX - left.maxX, height: bounds.height)
            let content = video.contentRect?.size ?? CGSize(width: video.size.width, height: video.size.height)
            let splitDownsampling =
                content.width * image.extent.width / CGFloat(video.size.width) > bounds.width + 0.01
                || content.height * image.extent.height / CGFloat(video.size.height) > bounds.height + 0.01
            if splitDownsampling {
                try encodeOriginal(
                    frame, bounds: bounds, left: left, colorSpace: ciColorSpace, isHDR10PQ: isHDR10Input,
                    to: target, command: command)
                // Restrict the destination before Core Image plans expensive Lanczos intermediates.
                // Both halves retain full-canvas coordinates; the scene is never squeezed or duplicated.
                try render(
                    fitted, region: right, to: target, at: right.origin, colorSpace: ciColorSpace, command: command)
            } else {
                // At native size there are no downsampling intermediates to save. A fused
                // composite is cheaper than two render tasks and an extra cached-half copy.
                let original = frame.original
                let originalImage = original.pixelBuffer.withUnsafeBuffer { CIImage(cvPixelBuffer: $0) }
                let fittedOriginal = fittedPreviewImage(
                    originalImage, inputSize: original.size, contentRect: original.contentRect, bounds: bounds)
                let combined = fittedOriginal.cropped(to: left).composited(over: fitted).cropped(to: bounds)
                try render(combined, region: bounds, to: target, at: .zero, colorSpace: ciColorSpace, command: command)
            }
        } else {
            try render(fitted, region: bounds, to: target, at: .zero, colorSpace: ciColorSpace, command: command)
        }
        if let intermediate {
            try presentCachedTexture(
                intermediate, isHDR10PQ: isHDR10Input, pqOutput: pqOutput, linearEDROutput: linearEDROutput,
                to: destination, command: command)
            if texture != nil {
                key = next
                writer = command
            }
        }
        completed = true
        fullRenders += 1
        return false
    }

    private func requiresCoreImageDownsampling(_ frame: PresentationFrame, compare: Bool, output: VideoSize) -> Bool {
        // Direct Metal uses a 4-tap bilinear supersample (4×4 texel footprint) down to 0.35×, avoiding
        // 60 fps Core Image Lanczos GPU/CPU overhead in windowed 4K playback; smaller thumbnails keep Lanczos.
        let threshold: CGFloat = prefersDirectDownsampling ? 0.35 : 0.9999
        let videoContent =
            frame.video.contentRect?.size ?? CGSize(width: frame.video.size.width, height: frame.video.size.height)
        let effectiveWidth =
            frame.spatial
            ? videoContent.width * CGFloat(frame.outputSize.width) / CGFloat(frame.video.size.width)
            : videoContent.width
        let effectiveHeight =
            frame.spatial
            ? videoContent.height * CGFloat(frame.outputSize.height) / CGFloat(frame.video.size.height)
            : videoContent.height
        let videoFactor = min(CGFloat(output.width) / effectiveWidth, CGFloat(output.height) / effectiveHeight)
        if videoFactor < threshold { return true }
        if compare {
            let originalContent =
                frame.original.contentRect?.size
                ?? CGSize(width: frame.original.size.width, height: frame.original.size.height)
            let originalFactor = min(
                CGFloat(output.width) / originalContent.width, CGFloat(output.height) / originalContent.height)
            if originalFactor < threshold { return true }
        }
        return false
    }

    private func encodeDeferredHybridFallback(
        _ frame: PresentationFrame, recipe: HybridPreviewRecipe, compare: Bool, pqOutput: Bool,
        linearEDROutput: Bool = false,
        to destination: any MTLTexture, size: VideoSize, command: any MTLCommandBuffer,
        retainedViews: inout [CVMetalTexture]
    ) throws -> Bool {
        let scaledRect: CGRect?
        if let rect = frame.video.contentRect, recipe.inputSize.width > 0, recipe.inputSize.height > 0 {
            let scaleX = CGFloat(recipe.lowSize.width) / CGFloat(recipe.inputSize.width)
            let scaleY = CGFloat(recipe.lowSize.height) / CGFloat(recipe.inputSize.height)
            scaledRect = CGRect(
                x: rect.minX * scaleX, y: rect.minY * scaleY,
                width: rect.width * scaleX, height: rect.height * scaleY)
        } else {
            scaledRect = nil
        }
        let midpointVideo = VideoFrame(
            pixelBuffer: recipe.midpoint, presentationTime: frame.video.presentationTime,
            duration: frame.video.duration, sequence: frame.video.sequence, arrivalTime: frame.video.arrivalTime,
            contentRect: scaledRect, windowStamp: frame.video.windowStamp)
        let fallbackFrame = PresentationFrame(
            generation: frame.generation, video: midpointVideo, original: frame.original, generated: frame.generated,
            outputSize: frame.outputSize, spatial: frame.spatial, presentationDelay: frame.presentationDelay,
            displayIntervalHint: frame.displayIntervalHint, readyTime: frame.readyTime, timing: frame.timing,
            timelineRevision: frame.timelineRevision)
        return try encodeDirectMetal(
            fallbackFrame, compare: compare, pqOutput: pqOutput, linearEDROutput: linearEDROutput,
            hdr10Override: recipe.isHDR10PQ,
            to: destination, size: size, command: command, retainedViews: &retainedViews)
    }

    private func encodeDirectMetal(
        _ frame: PresentationFrame, compare: Bool, pqOutput: Bool, linearEDROutput: Bool = false,
        hdr10Override: Bool? = nil,
        to destination: any MTLTexture, size: VideoSize, command: any MTLCommandBuffer,
        retainedViews: inout [CVMetalTexture]
    ) throws -> Bool {
        reusedSpatialOutput = false
        guard let pipeline = try renderPipeline(for: destination.pixelFormat) else { return false }
        guard let rawVideo = metalSource(for: frame.video, hdr10Override: hdr10Override) else { return false }
        let originalSource: MetalSource?
        if compare {
            guard let mappedOriginal = metalSource(for: frame.original) else { return false }
            originalSource = mappedOriginal
        } else {
            originalSource = nil
        }

        let primarySource: MetalSource
        if frame.spatial {
            if spatial == nil { spatial = SpatialUpscaler(device: device, precision: spatialPrecision) }
            guard let spatial else {
                throw PipelineError(AppText("Spatial 资源不可用", "MetalFX Spatial resources are unavailable."))
            }
            let resources = try spatial.prepare(input: frame.video.size, output: frame.outputSize)
            // Earlier command buffers on this serial queue wrote the output; Metal orders the read after them.
            let spatialHDRBits = rawVideo.isHDR10PQ ? Self.hdr10ShaderModeBits(referencePQ: resolvedReferencePQ) : 0
            let spatialNext = Key(
                frame: frame.id, generation: frame.generation, compare: false, size: frame.outputSize,
                format: resources.output.pixelFormat.rawValue, hdrModeBits: spatialHDRBits)
            reusedSpatialOutput = spatialKey == spatialNext
            if !reusedSpatialOutput {
                spatialKey = nil
                guard let inputPipeline = try renderPipeline(for: resources.input.pixelFormat) else { return false }
                // Convert source pixels into perceptual sRGB for MetalFX without invoking Core Image.
                let fullSource = MetalSource(
                    primary: rawVideo.primary, chroma: rawVideo.chroma, views: rawVideo.views,
                    size: rawVideo.size, contentRect: nil, isNV12: rawVideo.isNV12,
                    needsRec709ToSRGB: rawVideo.needsRec709ToSRGB, isHDR10PQ: rawVideo.isHDR10PQ,
                    chromaOffset: rawVideo.chromaOffset)
                try drawPass(
                    pipeline: inputPipeline, primary: fullSource, original: nil, compare: false,
                    pqOutput: rawVideo.isHDR10PQ,
                    suppressDither: spatialPrecision != .unorm8, suppressRCAS: true, suppressDeband: false,
                    to: resources.input, command: command)
                resources.scaler.encode(commandBuffer: command)
                spatialKey = spatialNext
                spatialUpscales += 1
            }
            let scaledContent: CGRect?
            if let rect = frame.video.contentRect {
                let scaleX = CGFloat(frame.outputSize.width) / CGFloat(frame.video.size.width)
                let scaleY = CGFloat(frame.outputSize.height) / CGFloat(frame.video.size.height)
                scaledContent = CGRect(
                    x: rect.minX * scaleX, y: rect.minY * scaleY,
                    width: rect.width * scaleX, height: rect.height * scaleY)
            } else {
                scaledContent = nil
            }
            primarySource = MetalSource(
                primary: resources.output, chroma: nil, views: [],
                size: frame.outputSize, contentRect: scaledContent, isNV12: false, needsRec709ToSRGB: false,
                isHDR10PQ: rawVideo.isHDR10PQ)
        } else {
            primarySource = rawVideo
        }

        try drawPass(
            pipeline: pipeline, primary: primarySource, original: originalSource, compare: compare, pqOutput: pqOutput,
            linearEDROutput: linearEDROutput,
            to: destination, command: command)
        if !frame.spatial || !reusedSpatialOutput {
            retainedViews.append(contentsOf: rawVideo.views)
        }
        if let originalSource {
            retainedViews.append(contentsOf: originalSource.views)
        }
        return true
    }

    private func metalSource(for frame: VideoFrame, hdr10Override: Bool? = nil) -> MetalSource? {
        guard let textureCache else { return nil }
        var result: MetalSource?
        frame.pixelBuffer.withUnsafeBuffer { pixel in
            guard CVPixelBufferGetIOSurface(pixel) != nil else { return }
            let pixelFormat = CVPixelBufferGetPixelFormatType(pixel)
            if pixelFormat == kCVPixelFormatType_32BGRA {
                let needsRec709: Bool
                let isHDR10 = hdr10Override ?? PixelConverter.isHDR10PQ(pixel)
                if isHDR10 {
                    needsRec709 = false
                } else if let colorSpace = CVBufferCopyAttachment(pixel, kCVImageBufferCGColorSpaceKey, nil) {
                    if CFEqual(colorSpace, PixelConverter.rec709) {
                        needsRec709 = true
                    } else if CFEqual(colorSpace, PixelConverter.sRGB) {
                        needsRec709 = false
                    } else {
                        return
                    }
                } else if let transfer = CVBufferCopyAttachment(pixel, kCVImageBufferTransferFunctionKey, nil)
                    as? String
                {
                    if transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String {
                        needsRec709 = true
                    } else if transfer == kCVImageBufferTransferFunction_sRGB as String {
                        needsRec709 = false
                    } else {
                        return
                    }
                } else {
                    needsRec709 = false
                }
                guard
                    let view = mapTexture(
                        pixel, cache: textureCache, format: .bgra8Unorm, width: frame.size.width,
                        height: frame.size.height, plane: 0),
                    let tex = CVMetalTextureGetTexture(view)
                else { return }
                result = MetalSource(
                    primary: tex, chroma: nil, views: [view], size: frame.size, contentRect: frame.contentRect,
                    isNV12: false, needsRec709ToSRGB: needsRec709, isHDR10PQ: isHDR10)
            } else if pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
                let isHDR10 = hdr10Override ?? PixelConverter.isHDR10PQ(pixel)
                let matrix = CVBufferCopyAttachment(pixel, kCVImageBufferYCbCrMatrixKey, nil) as? String
                let validColor: Bool
                if isHDR10 {
                    validColor =
                        matrix == nil
                        || matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String
                        || matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
                } else if let colorSpace = CVBufferCopyAttachment(pixel, kCVImageBufferCGColorSpaceKey, nil),
                    CFEqual(colorSpace, PixelConverter.rec709),
                    matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
                {
                    validColor = true
                } else {
                    validColor = false
                }
                guard CVPixelBufferGetPlaneCount(pixel) == 2,
                    validColor,
                    ((CVBufferCopyAttachment(pixel, kCVImageBufferFieldCountKey, nil) as? NSNumber)?.intValue ?? 1)
                        == 1,
                    let siting = PixelConverter.chromaSitingOffset(of: pixel)
                else { return }
                let chromaWidth = frame.size.width / 2
                let chromaHeight = frame.size.height / 2
                guard frame.size.width.isMultiple(of: 2), frame.size.height.isMultiple(of: 2),
                    CVPixelBufferGetWidthOfPlane(pixel, 0) == frame.size.width,
                    CVPixelBufferGetHeightOfPlane(pixel, 0) == frame.size.height,
                    CVPixelBufferGetWidthOfPlane(pixel, 1) == chromaWidth,
                    CVPixelBufferGetHeightOfPlane(pixel, 1) == chromaHeight,
                    let lumaView = mapTexture(
                        pixel, cache: textureCache, format: .r8Unorm, width: frame.size.width,
                        height: frame.size.height, plane: 0),
                    let chromaView = mapTexture(
                        pixel, cache: textureCache, format: .rg8Unorm, width: chromaWidth, height: chromaHeight,
                        plane: 1),
                    let luma = CVMetalTextureGetTexture(lumaView),
                    let chroma = CVMetalTextureGetTexture(chromaView)
                else { return }
                result = MetalSource(
                    primary: luma, chroma: chroma, views: [lumaView, chromaView], size: frame.size,
                    contentRect: frame.contentRect, isNV12: true, needsRec709ToSRGB: !isHDR10,
                    isHDR10PQ: isHDR10,
                    chromaOffset: siting / SIMD2(Float(frame.size.width), Float(frame.size.height)))
            }
        }
        return result
    }

    private func mapTexture(
        _ pixel: CVPixelBuffer, cache: CVMetalTextureCache, format: MTLPixelFormat, width: Int, height: Int, plane: Int
    ) -> CVMetalTexture? {
        if failTextureMapping?(pixel, plane) == true { return nil }
        var view: CVMetalTexture?
        let attributes = [kCVMetalTextureUsage as String: MTLTextureUsage.shaderRead.rawValue] as CFDictionary
        guard
            CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixel, attributes, format, width, height, plane, &view) == kCVReturnSuccess
        else { return nil }
        return view
    }

    private func sourceUniforms(
        for source: MetalSource, outputSize: VideoSize, pqOutput: Bool = false, linearEDROutput: Bool = false
    ) -> SourceUniforms {
        let full = CGRect(x: 0, y: 0, width: source.size.width, height: source.size.height)
        let crop: CGRect
        if let rect = source.contentRect?.intersection(full), !rect.isNull, !rect.isEmpty {
            crop = rect
        } else {
            crop = full
        }
        let outW = Double(outputSize.width)
        let outH = Double(outputSize.height)
        let factor = min(outW / crop.width, outH / crop.height)
        let fitW = crop.width * factor
        let fitH = crop.height * factor
        let fitX = (outW - fitW) * 0.5
        let fitY = (outH - fitH) * 0.5

        // Convert Core Image bottom-left contentRect to Metal top-left normalized UV coordinates.
        let srcW = Double(source.size.width)
        let srcH = Double(source.size.height)
        let uMin = crop.minX / srcW
        let uSpan = crop.width / srcW
        let vMin = (srcH - crop.maxY) / srcH
        let vSpan = crop.height / srcH
        let insetU = min(0.5 / Double(source.primary.width), uSpan * 0.5)
        let insetV = min(0.5 / Double(source.primary.height), vSpan * 0.5)
        let downscaling = factor < 0.9999
        let sampleOffsetU = downscaling ? Float(0.25 * uSpan / fitW) : 0
        let sampleOffsetV = downscaling ? Float(0.25 * vSpan / fitH) : 0
        let colorMode: Float
        if source.isHDR10PQ {
            if linearEDROutput {
                colorMode = 5
            } else {
                colorMode = pqOutput ? 0 : 4
            }
        } else if linearEDROutput {
            colorMode = source.needsRec709ToSRGB ? 7 : 6
        } else if pqOutput {
            colorMode = source.needsRec709ToSRGB ? 3 : 2
        } else {
            colorMode = source.needsRec709ToSRGB ? 1 : 0
        }
        return SourceUniforms(
            fitRect: SIMD4<Float>(Float(fitX), Float(fitY), Float(1.0 / fitW), Float(1.0 / fitH)),
            fitMax: SIMD4<Float>(Float(fitX + fitW), Float(fitY + fitH), sampleOffsetU, sampleOffsetV),
            uvRect: SIMD4<Float>(Float(uMin), Float(vMin), Float(uSpan), Float(vSpan)),
            clampRect: SIMD4<Float>(
                Float(uMin + insetU), Float(vMin + insetV), Float(uMin + uSpan - insetU), Float(vMin + vSpan - insetV)),
            flags: SIMD4<Float>(
                source.isNV12
                    ? (source.isHDR10PQ ? Float(Self.hdr10ShaderModeBits(referencePQ: resolvedReferencePQ) + 1) : 1)
                    : (source.isHDR10PQ ? -1 : 0),
                colorMode,
                source.chromaOffset.x, source.chromaOffset.y))
    }

    private func drawPass(
        pipeline: any MTLRenderPipelineState, primary: MetalSource, original: MetalSource?, compare: Bool,
        pqOutput: Bool, linearEDROutput: Bool = false, suppressDither: Bool = false, suppressRCAS: Bool = false,
        suppressDeband: Bool = false,
        to destination: any MTLTexture, command: any MTLCommandBuffer
    ) throws {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = destination
        descriptor.colorAttachments[0].loadAction = .dontCare
        descriptor.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else {
            throw PipelineError(AppText("无法编码 Metal 预览渲染", "Could not encode Metal preview rendering."))
        }
        let outputSize = VideoSize(width: destination.width, height: destination.height)
        let primaryUniforms = sourceUniforms(
            for: primary, outputSize: outputSize, pqOutput: pqOutput, linearEDROutput: linearEDROutput)
        let originalUniforms =
            original.map {
                sourceUniforms(for: $0, outputSize: outputSize, pqOutput: pqOutput, linearEDROutput: linearEDROutput)
            } ?? primaryUniforms
        let ditherScale: Float
        let usesDither =
            !suppressDither
            && (pqOutput || primary.needsRec709ToSRGB || primary.isHDR10PQ
                || (compare && ((original?.needsRec709ToSRGB ?? false) || (original?.isHDR10PQ ?? false))))
        if usesDither {
            if destination.pixelFormat == .bgra8Unorm {
                ditherScale = Float(1.0 / 255.0)
            } else if destination.pixelFormat == .bgr10a2Unorm || destination.pixelFormat == .rgb10a2Unorm {
                ditherScale = Float(1.0 / 1023.0)
            } else {
                ditherScale = 0
            }
        } else {
            ditherScale = 0
        }
        let rcasStrength = suppressRCAS ? 0 : min(1, max(0, globalRCASOverride ?? Self.globalRCASStrength))
        let bilateralChroma = bilateralChromaOverride ?? Self.bilateralChromaEnabled
        let hdr10Deband = !suppressDeband && (hdr10DebandOverride ?? Self.hdr10DebandEnabled)
        let preDetailHDRDeband = preDetailHDRDebandOverride ?? Self.preDetailHDRDebandEnabled
        let full2LSBDither = full2LSBDitherOverride ?? Self.full2LSBDitherEnabled
        let shaderGatherOpt = shaderGatherOptOverride ?? HybridInterpolator.shaderGatherOptEnabled
        let postFlags: Float = Float(
            (bilateralChroma ? 1 : 0) | (hdr10Deband ? 2 : 0) | (preDetailHDRDeband ? 4 : 0)
                | (full2LSBDither ? 8 : 0) | (shaderGatherOpt ? 16 : 0))
        var uniforms = PreviewUniforms(
            primary: primaryUniforms, original: originalUniforms,
            split: SIMD4<Float>(compare ? 1 : 0, floor(Float(destination.width) * 0.5), ditherScale, 0),
            post: SIMD4<Float>(rcasStrength, postFlags, 0, 0))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(primary.primary, index: 0)
        encoder.setFragmentTexture(primary.chroma ?? primary.primary, index: 1)
        encoder.setFragmentTexture(original?.primary ?? primary.primary, index: 2)
        encoder.setFragmentTexture(original?.chroma ?? original?.primary ?? primary.primary, index: 3)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PreviewUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    private func presentCachedTexture(
        _ source: any MTLTexture, isHDR10PQ: Bool = false, pqOutput: Bool, linearEDROutput: Bool = false,
        to destination: any MTLTexture, command: any MTLCommandBuffer
    ) throws {
        if let pipeline = try renderPipeline(for: destination.pixelFormat) {
            let cached = MetalSource(
                primary: source, chroma: nil, views: [],
                size: VideoSize(width: source.width, height: source.height), contentRect: nil,
                isNV12: false, needsRec709ToSRGB: false, isHDR10PQ: isHDR10PQ)
            try drawPass(
                pipeline: pipeline, primary: cached, original: nil, compare: false, pqOutput: pqOutput,
                linearEDROutput: linearEDROutput,
                to: destination, command: command)
            return
        }
        try copy(source, to: destination, command: command)
    }

    private func encodeDeferredHybridSpatial(
        _ frame: PresentationFrame, recipe: HybridPreviewRecipe, compare: Bool, pqOutput: Bool,
        linearEDROutput: Bool = false,
        to destination: any MTLTexture, command: any MTLCommandBuffer, retainedViews: inout [CVMetalTexture]
    ) throws -> Bool {
        reusedSpatialOutput = false
        guard let pipeline = try renderPipeline(for: destination.pixelFormat) else { return false }
        let originalSource: MetalSource?
        if compare {
            guard let mappedOriginal = metalSource(for: frame.original) else { return false }
            originalSource = mappedOriginal
        } else {
            originalSource = nil
        }
        if spatial == nil { spatial = SpatialUpscaler(device: device, precision: spatialPrecision) }
        guard let spatial else {
            throw PipelineError(AppText("Spatial 资源不可用", "MetalFX Spatial resources are unavailable."))
        }
        let resources = try spatial.prepare(input: recipe.inputSize, output: frame.outputSize)
        let spatialHDRBits = recipe.isHDR10PQ ? Self.hdr10ShaderModeBits(referencePQ: resolvedReferencePQ) : 0
        let spatialNext = Key(
            frame: frame.id, generation: frame.generation, compare: false, size: frame.outputSize,
            format: resources.output.pixelFormat.rawValue, hdrModeBits: spatialHDRBits)
        reusedSpatialOutput = spatialKey == spatialNext
        var spatialInputViews: [CVMetalTexture] = []
        if !reusedSpatialOutput {
            spatialKey = nil
            guard
                try encodeDeferredHybrid(
                    frame, recipe: recipe, compare: false, pqOutput: recipe.isHDR10PQ, to: resources.input,
                    size: recipe.inputSize, ignoreContentRect: true, suppressDither: spatialPrecision != .unorm8,
                    suppressRCAS: true, suppressDeband: false, command: command, retainedViews: &spatialInputViews)
            else { return false }
            resources.scaler.encode(commandBuffer: command)
            spatialKey = spatialNext
            spatialUpscales += 1
        }
        let scaledContent: CGRect?
        if let rect = frame.video.contentRect {
            let scaleX = CGFloat(frame.outputSize.width) / CGFloat(recipe.inputSize.width)
            let scaleY = CGFloat(frame.outputSize.height) / CGFloat(recipe.inputSize.height)
            scaledContent = CGRect(
                x: rect.minX * scaleX, y: rect.minY * scaleY,
                width: rect.width * scaleX, height: rect.height * scaleY)
        } else {
            scaledContent = nil
        }
        let primarySource = MetalSource(
            primary: resources.output, chroma: nil, views: [],
            size: frame.outputSize, contentRect: scaledContent, isNV12: false, needsRec709ToSRGB: false,
            isHDR10PQ: recipe.isHDR10PQ)
        try drawPass(
            pipeline: pipeline, primary: primarySource, original: originalSource, compare: compare, pqOutput: pqOutput,
            linearEDROutput: linearEDROutput,
            to: destination, command: command)
        retainedViews.append(contentsOf: spatialInputViews)
        if let originalSource {
            retainedViews.append(contentsOf: originalSource.views)
        }
        return true
    }

    private func encodeDeferredHybrid(
        _ frame: PresentationFrame, recipe: HybridPreviewRecipe, compare: Bool, pqOutput: Bool,
        linearEDROutput: Bool = false,
        to destination: any MTLTexture, size: VideoSize, ignoreContentRect: Bool = false,
        suppressDither: Bool = false, suppressRCAS: Bool = false, suppressDeband: Bool = false,
        command: any MTLCommandBuffer,
        retainedViews: inout [CVMetalTexture]
    ) throws -> Bool {
        guard let textureCache else { return false }
        let contentRect = ignoreContentRect ? nil : frame.video.contentRect
        let prevVideo = VideoFrame(
            pixelBuffer: recipe.previous, presentationTime: frame.video.presentationTime,
            duration: frame.video.duration, sequence: frame.video.sequence, arrivalTime: frame.video.arrivalTime,
            contentRect: contentRect)
        let currVideo = VideoFrame(
            pixelBuffer: recipe.current, presentationTime: frame.video.presentationTime,
            duration: frame.video.duration, sequence: frame.video.sequence, arrivalTime: frame.video.arrivalTime,
            contentRect: contentRect)
        guard let srcA = metalSource(for: prevVideo), let srcB = metalSource(for: currVideo) else { return false }
        if recipe.isBGRA {
            guard !srcA.isNV12, !srcB.isNV12 else { return false }
        } else {
            guard srcA.chroma != nil, srcB.chroma != nil else { return false }
        }
        func mapNV12Planes(_ buffer: CVReadOnlyPixelBuffer, size: VideoSize) -> (
            luma: any MTLTexture, chroma: any MTLTexture, views: [CVMetalTexture]
        )? {
            var mapped: (any MTLTexture, any MTLTexture, [CVMetalTexture])?
            buffer.withUnsafeBuffer { pixel in
                let half = VideoSize(width: size.width / 2, height: size.height / 2)
                guard
                    let yView = mapTexture(
                        pixel, cache: textureCache, format: .r8Unorm, width: size.width, height: size.height, plane: 0),
                    let uvView = mapTexture(
                        pixel, cache: textureCache, format: .rg8Unorm, width: half.width, height: half.height, plane: 1),
                    let yTex = CVMetalTextureGetTexture(yView),
                    let uvTex = CVMetalTextureGetTexture(uvView)
                else { return }
                mapped = (yTex, uvTex, [yView, uvView])
            }
            return mapped
        }
        guard let lowA = mapNV12Planes(recipe.previousLow, size: recipe.lowSize),
            let lowB = mapNV12Planes(recipe.currentLow, size: recipe.lowSize),
            let lowMid = mapNV12Planes(recipe.midpoint, size: recipe.lowSize)
        else { return false }
        var retainedSelectViews = false
        var motionView: CVMetalTexture?
        var forwardMotionView: CVMetalTexture?
        var activeMotionDetailTexture: (any MTLTexture)?
        var useMotion = false
        if !recipe.isBGRA, let precomputed = recipe.precomputedMotionDetail,
            precomputed.isValid(forDevice: device.registryID)
        {
            command.encodeWaitForEvent(precomputed.event, value: precomputed.signalValue)
            command.addCompletedHandler { _ in withExtendedLifetime(precomputed) {} }
            activeMotionDetailTexture = precomputed.texture
            precomputedMotionUses += 1
            useMotion = true
        } else if !recipe.isBGRA {
            if let backward = recipe.motionBackward {
                backward.withUnsafeBuffer { pixel in
                    guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_TwoComponent16Half else {
                        return
                    }
                    let w = CVPixelBufferGetWidth(pixel)
                    let h = CVPixelBufferGetHeight(pixel)
                    motionView = mapTexture(
                        pixel, cache: textureCache, format: .rg16Float, width: w, height: h, plane: 0)
                }
            }
            if let forward = recipe.motionForward {
                forward.withUnsafeBuffer { pixel in
                    guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_TwoComponent16Half else {
                        return
                    }
                    let w = CVPixelBufferGetWidth(pixel)
                    let h = CVPixelBufferGetHeight(pixel)
                    forwardMotionView = mapTexture(
                        pixel, cache: textureCache, format: .rg16Float, width: w, height: h, plane: 0)
                }
            }
            let motionTexture = motionView.flatMap { CVMetalTextureGetTexture($0) }
            let forwardMotionTexture = forwardMotionView.flatMap { CVMetalTextureGetTexture($0) }
            if let motionTexture {
                if hybridMotionDetailTexture?.width != recipe.selectSize.width
                    || hybridMotionDetailTexture?.height != recipe.selectSize.height
                {
                    let desc = MTLTextureDescriptor.texture2DDescriptor(
                        pixelFormat: .rgba16Float, width: recipe.selectSize.width, height: recipe.selectSize.height,
                        mipmapped: false)
                    desc.storageMode = .private
                    desc.usage = [.shaderRead, .shaderWrite]
                    hybridMotionDetailTexture = device.makeTexture(descriptor: desc)
                    hybridMotionDetailFrameID = nil
                }
                let hasForward = forwardMotionTexture != nil
                if FrameMailbox.fastPathEnabled, hybridMotionDetailTexture != nil,
                    hybridMotionDetailFrameID == frame.id, hybridMotionDetailHasForward == hasForward
                {
                    activeMotionDetailTexture = hybridMotionDetailTexture
                    useMotion = true
                } else if let detailTex = hybridMotionDetailTexture,
                    (try hybridRenderPipeline(for: destination.pixelFormat, hasMotion: true)) != nil,
                    let selectPipeline = try selectMotionPipeline(
                        hasForwardMotion: hasForward, sampleMid: recipe.selectSize != recipe.lowSize),
                    let select = command.makeComputeCommandEncoder()
                {
                    let hdrBits = recipe.isHDR10PQ ? Self.hdr10ShaderModeBits(referencePQ: resolvedReferencePQ) : 0
                    let hudDehalo = hudDehaloOverride ?? HybridInterpolator.hudDehaloEnabled
                    let strictFB = strictFBConsistencyOverride ?? HybridInterpolator.strictFBConsistencyEnabled
                    let mvGridAlign = mvGridAlignOverride ?? HybridInterpolator.mvGridAlignEnabled
                    let motionOOBGuard = motionOOBGuardOverride ?? HybridInterpolator.motionOOBGuardEnabled
                    let staticContourGuard =
                        staticContourGuardOverride ?? HybridInterpolator.staticContourGuardEnabled
                    let sampleMid = recipe.selectSize != recipe.lowSize
                    let bilateralFlowRescue =
                        sampleMid && (bilateralFlowRescueOverride ?? HybridInterpolator.bilateralFlowRescueEnabled)
                    let motionFlags =
                        hdrBits | (hudDehalo ? 8 : 0)
                        | (HybridInterpolator.shaderSafeFiniteEnabled ? 16 : 0)
                        | (strictFB ? 32 : 0)
                        | (mvGridAlign ? 64 : 0)
                        | (motionOOBGuard ? 256 : 0)
                        | (staticContourGuard ? 512 : 0)
                        | (bilateralFlowRescue ? 1024 : 0)
                    var weights = SIMD4<Float>(
                        recipe.phase, recipe.restoresStaticPixels ? 1 : 0,
                        recipe.sharpenStrength * Float(EnhanceStore.current.generatedSharpenScale),
                        Float(recipe.motionSize.width))
                    var motionParams = SIMD4<Float>(
                        1 / Float(recipe.motionSize.width), 1 / Float(recipe.motionSize.height),
                        Float(recipe.motionSize.width) / Float(recipe.forwardMotionSize.width),
                        Float(motionFlags))
                    let selectLowA: (luma: any MTLTexture, chroma: any MTLTexture, views: [CVMetalTexture])
                    let selectLowB: (luma: any MTLTexture, chroma: any MTLTexture, views: [CVMetalTexture])
                    if let sp = recipe.selectPreviousLow, let sc = recipe.selectCurrentLow,
                        let ss = recipe.selectLowSize,
                        let mappedA = mapNV12Planes(sp, size: ss),
                        let mappedB = mapNV12Planes(sc, size: ss)
                    {
                        selectLowA = mappedA
                        selectLowB = mappedB
                        retainedViews.append(contentsOf: mappedA.views)
                        retainedViews.append(contentsOf: mappedB.views)
                    } else {
                        selectLowA = lowA
                        selectLowB = lowB
                    }
                    select.setComputePipelineState(selectPipeline)
                    select.setTexture(selectLowA.luma, index: 0)
                    select.setTexture(selectLowA.chroma, index: 1)
                    select.setTexture(selectLowB.luma, index: 2)
                    select.setTexture(selectLowB.chroma, index: 3)
                    select.setTexture(lowMid.luma, index: 4)
                    select.setTexture(motionTexture, index: 5)
                    select.setTexture(detailTex, index: 6)
                    if let forwardMotionTexture { select.setTexture(forwardMotionTexture, index: 7) }
                    select.setBytes(&weights, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    select.setBytes(&motionParams, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                    select.dispatchThreads(
                        MTLSize(width: recipe.selectSize.width, height: recipe.selectSize.height, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                    select.endEncoding()
                    retainedViews.append(contentsOf: lowA.views)
                    retainedViews.append(contentsOf: lowB.views)
                    retainedViews.append(contentsOf: lowMid.views)
                    if let motionView { retainedViews.append(motionView) }
                    if let forwardMotionView { retainedViews.append(forwardMotionView) }
                    retainedSelectViews = true
                    hybridMotionDetailFrameID = frame.id
                    hybridMotionDetailHasForward = hasForward
                    selectMotionDispatches += 1
                    activeMotionDetailTexture = detailTex
                    useMotion = true
                }
            }
        }
        guard
            let pipeline = try hybridRenderPipeline(
                for: destination.pixelFormat, hasMotion: useMotion, isBGRA: recipe.isBGRA)
        else {
            return false
        }
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = destination
        descriptor.colorAttachments[0].loadAction = .dontCare
        descriptor.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else {
            throw PipelineError(AppText("无法编码融合混合预览渲染", "Could not encode fused hybrid preview rendering."))
        }
        let primaryUniforms = sourceUniforms(
            for: srcA, outputSize: size, pqOutput: pqOutput, linearEDROutput: linearEDROutput)
        let ditherScale: Float
        if !suppressDither && (pqOutput || srcA.needsRec709ToSRGB || srcA.isHDR10PQ) {
            if destination.pixelFormat == .bgra8Unorm {
                ditherScale = Float(1.0 / 255.0)
            } else if destination.pixelFormat == .bgr10a2Unorm || destination.pixelFormat == .rgb10a2Unorm {
                ditherScale = Float(1.0 / 1023.0)
            } else {
                ditherScale = 0
            }
        } else {
            ditherScale = 0
        }
        let stabilizesSpatialDetail =
            (spatialMovingDetailOverride ?? HybridInterpolator.spatialMovingDetailEnabled) && frame.spatial
        let iconEnvelope = iconEnvelopeOverride ?? HybridInterpolator.iconEnvelopeEnabled
        let hudDehalo = hudDehaloOverride ?? HybridInterpolator.hudDehaloEnabled
        let adaptiveCAS = adaptiveCASOverride ?? HybridInterpolator.adaptiveCASEnabled
        let rcasStrength = suppressRCAS ? 0 : min(1, max(0, globalRCASOverride ?? Self.globalRCASStrength))
        let bilateralChroma = bilateralChromaOverride ?? Self.bilateralChromaEnabled
        let hdr10Deband = !suppressDeband && (hdr10DebandOverride ?? Self.hdr10DebandEnabled)
        let preDetailHDRDeband = preDetailHDRDebandOverride ?? Self.preDetailHDRDebandEnabled
        let full2LSBDither = full2LSBDitherOverride ?? Self.full2LSBDitherEnabled
        let shaderGatherOpt = shaderGatherOptOverride ?? HybridInterpolator.shaderGatherOptEnabled
        let postFlags: Float = Float(
            (bilateralChroma ? 1 : 0) | (hdr10Deband ? 2 : 0) | (preDetailHDRDeband ? 4 : 0)
                | (full2LSBDither ? 8 : 0) | (shaderGatherOpt ? 16 : 0))
        let motionOOBGuard = motionOOBGuardOverride ?? HybridInterpolator.motionOOBGuardEnabled
        let staticContourGuard = staticContourGuardOverride ?? HybridInterpolator.staticContourGuardEnabled
        let haloSuppress = haloSuppressOverride ?? HybridInterpolator.haloSuppressEnabled
        let bilateralFlowRescue =
            (recipe.selectSize != recipe.lowSize)
            && (bilateralFlowRescueOverride ?? HybridInterpolator.bilateralFlowRescueEnabled)
        let vtBorderGuard = vtBorderGuardOverride ?? HybridInterpolator.vtBorderGuardEnabled
        let identityLow =
            (identityHybridSitingFixOverride ?? HybridInterpolator.identityHybridSitingFixEnabled)
            && recipe.lowSize == recipe.inputSize
        let qualityFlags =
            (Self.hybridEdgeRefineEnabled ? 1 : 0) | (hudDehalo ? 4 : 0)
            | (stabilizesSpatialDetail ? 8 : 0) | (iconEnvelope ? 16 : 0) | (adaptiveCAS ? 32 : 0)
            | (identityLow ? 64 : 0) | (motionOOBGuard ? 256 : 0)
            | (shaderGatherOpt ? 512 : 0) | (staticContourGuard ? 1024 : 0) | (haloSuppress ? 2048 : 0)
            | (bilateralFlowRescue ? 4096 : 0) | (vtBorderGuard ? 8192 : 0)
        var uniforms = HybridPreviewUniforms(
            primary: primaryUniforms,
            split: SIMD4<Float>(
                compare ? 1 : 0, floor(Float(destination.width) * 0.5), ditherScale,
                Self.hybridWindowAAEnabled ? 1 : 0),
            offsets: SIMD4<Float>(srcA.chromaOffset.x, srcA.chromaOffset.y, srcB.chromaOffset.x, srcB.chromaOffset.y),
            weights: SIMD4<Float>(
                recipe.phase, recipe.restoresStaticPixels ? 1 : 0,
                        recipe.sharpenStrength * Float(EnhanceStore.current.generatedSharpenScale),
                Float(qualityFlags)),
            post: SIMD4<Float>(rcasStrength, postFlags, 0, 0))
        encoder.setRenderPipelineState(pipeline)
        if recipe.isBGRA {
            encoder.setFragmentTexture(srcA.primary, index: 0)
            encoder.setFragmentTexture(srcB.primary, index: 1)
            encoder.setFragmentTexture(lowA.luma, index: 2)
            encoder.setFragmentTexture(lowA.chroma, index: 3)
            encoder.setFragmentTexture(lowB.luma, index: 4)
            encoder.setFragmentTexture(lowB.chroma, index: 5)
            encoder.setFragmentTexture(lowMid.luma, index: 6)
            encoder.setFragmentTexture(lowMid.chroma, index: 7)
        } else {
            guard let aChroma = srcA.chroma, let bChroma = srcB.chroma else { return false }
            encoder.setFragmentTexture(srcA.primary, index: 0)
            encoder.setFragmentTexture(aChroma, index: 1)
            encoder.setFragmentTexture(srcB.primary, index: 2)
            encoder.setFragmentTexture(bChroma, index: 3)
            encoder.setFragmentTexture(lowA.luma, index: 4)
            encoder.setFragmentTexture(lowA.chroma, index: 5)
            encoder.setFragmentTexture(lowB.luma, index: 6)
            encoder.setFragmentTexture(lowB.chroma, index: 7)
            encoder.setFragmentTexture(lowMid.luma, index: 8)
            encoder.setFragmentTexture(lowMid.chroma, index: 9)
            if useMotion, let detailTex = activeMotionDetailTexture {
                encoder.setFragmentTexture(detailTex, index: 10)
            }
        }
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<HybridPreviewUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        retainedViews.append(contentsOf: srcA.views)
        retainedViews.append(contentsOf: srcB.views)
        if !retainedSelectViews {
            retainedViews.append(contentsOf: lowA.views)
            retainedViews.append(contentsOf: lowB.views)
            retainedViews.append(contentsOf: lowMid.views)
            if let motionView { retainedViews.append(motionView) }
            if let forwardMotionView { retainedViews.append(forwardMotionView) }
        }
        return true
    }

    /// Pre-creates preview render and deferred-hybrid compute pipeline states off the display callback,
    /// populating the existing caches so the first presented frame avoids synchronous pipeline compilation.
    func prewarmPipelines(pixelFormats: [MTLPixelFormat] = [.bgr10a2Unorm, .bgra8Unorm]) {
        var seen: Set<UInt> = []
        for format in pixelFormats where seen.insert(format.rawValue).inserted {
            _ = try? renderPipeline(for: format)
            _ = try? hybridRenderPipeline(for: format, hasMotion: false)
            _ = try? hybridRenderPipeline(for: format, hasMotion: true)
        }
        for hasForward in [false, true] {
            for sampleMid in [false, true] {
                _ = try? selectMotionPipeline(hasForwardMotion: hasForward, sampleMid: sampleMid)
            }
        }
    }

    private func selectMotionPipeline(hasForwardMotion: Bool, sampleMid: Bool) throws -> (any MTLComputePipelineState)?
    {
        let key = SelectMotionKey(hasForwardMotion: hasForwardMotion, sampleMid: sampleMid)
        if let existing = selectMotionPipelines[key] { return existing }
        guard let renderLibrary else { return nil }
        let constants = MTLFunctionConstantValues()
        var hasMotion = true
        var hasFwd = hasForwardMotion
        var sampleMidFlag = sampleMid
        constants.setConstantValue(&hasMotion, type: .bool, index: 0)
        constants.setConstantValue(&hasFwd, type: .bool, index: 1)
        constants.setConstantValue(&sampleMidFlag, type: .bool, index: 2)
        let function = try renderLibrary.makeFunction(name: "previewSelectMotion", constantValues: constants)
        let pipeline = try device.makeComputePipelineState(function: function)
        selectMotionPipelines[key] = pipeline
        pipelineCreations += 1
        return pipeline
    }

    private func hybridRenderPipeline(
        for pixelFormat: MTLPixelFormat, hasMotion: Bool, isBGRA: Bool = false
    ) throws -> (
        any MTLRenderPipelineState
    )? {
        let resolvedMotion = isBGRA ? false : hasMotion
        let key = HybridPipelineKey(format: pixelFormat.rawValue, hasMotion: resolvedMotion, isBGRA: isBGRA)
        if let existing = hybridRenderPipelines[key] { return existing }
        guard let renderLibrary,
            let vertex = renderLibrary.makeFunction(name: "previewVertex")
        else { return nil }
        let fragment: any MTLFunction
        if isBGRA {
            guard let bgraFragment = renderLibrary.makeFunction(name: "previewHybridBGRAFragment") else {
                return nil
            }
            fragment = bgraFragment
        } else {
            let constants = MTLFunctionConstantValues()
            var motion = resolvedMotion
            var fwd = false
            var sampleMid = false
            constants.setConstantValue(&motion, type: .bool, index: 0)
            constants.setConstantValue(&fwd, type: .bool, index: 1)
            constants.setConstantValue(&sampleMid, type: .bool, index: 2)
            fragment = try renderLibrary.makeFunction(name: "previewHybridFragment", constantValues: constants)
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        hybridRenderPipelines[key] = pipeline
        pipelineCreations += 1
        return pipeline
    }

    private func renderPipeline(for pixelFormat: MTLPixelFormat) throws -> (any MTLRenderPipelineState)? {
        if let existing = renderPipelines[pixelFormat] { return existing }
        guard let renderLibrary,
            let vertex = renderLibrary.makeFunction(name: "previewVertex"),
            let fragment = renderLibrary.makeFunction(name: "previewFragment")
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        renderPipelines[pixelFormat] = pipeline
        pipelineCreations += 1
        return pipeline
    }

    private func makeIntermediateTexture(size: VideoSize, format: MTLPixelFormat) -> (any MTLTexture)? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: size.width, height: size.height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
        return device.makeTexture(descriptor: descriptor)
    }

    private func encodeOriginal(
        _ frame: PresentationFrame, bounds: CGRect, left: CGRect, colorSpace: CGColorSpace, isHDR10PQ: Bool,
        to target: any MTLTexture, command: any MTLCommandBuffer
    ) throws {
        guard left.width > 0 else { return }
        let original = frame.original
        let size = VideoSize(width: target.width, height: target.height)
        let next = OriginalKey(
            generation: frame.generation, sequence: original.sequence,
            buffer: original.pixelBuffer.withUnsafeBuffer { ObjectIdentifier($0) }, content: original.contentRect,
            canvas: size, format: target.pixelFormat.rawValue, isHDR10PQ: isHDR10PQ)
        let reusable =
            originalWriter.map {
                $0.status == .committed || $0.status == .scheduled || $0.status == .completed
            } ?? false
        if caching, originalKey == next, reusable, let originalTexture {
            try copy(originalTexture, to: target, command: command)
            originalCacheHits += 1
            return
        }
        originalKey = nil
        originalWriter = nil
        if caching, size.pixels <= InputPreset.uhd4K.size.pixels {
            if originalTexture?.width != Int(left.width) || originalTexture?.height != size.height
                || originalTexture?.pixelFormat != target.pixelFormat
            {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: target.pixelFormat, width: Int(left.width), height: size.height, mipmapped: false)
                descriptor.storageMode = .private
                descriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
                originalTexture = device.makeTexture(descriptor: descriptor)
            }
        } else {
            originalTexture = nil
        }
        let image = original.pixelBuffer.withUnsafeBuffer { CIImage(cvPixelBuffer: $0) }
        let fitted = fittedPreviewImage(
            image, inputSize: original.size, contentRect: original.contentRect, bounds: bounds)
        try render(
            fitted, region: left, to: originalTexture ?? target, at: .zero, colorSpace: colorSpace, command: command)
        if let originalTexture {
            try copy(originalTexture, to: target, command: command)
            originalKey = next
            originalWriter = command
        }
        originalRenders += 1
    }

    private func render(
        _ image: CIImage, region: CGRect, to target: any MTLTexture, at point: CGPoint,
        colorSpace: CGColorSpace = PixelConverter.sRGB, command: any MTLCommandBuffer
    ) throws {
        guard !region.isEmpty else { return }
        let destination = CIRenderDestination(mtlTexture: target, commandBuffer: command)
        destination.colorSpace = colorSpace
        // Store the image's upper row at Metal row zero, for private and drawable textures alike.
        destination.isFlipped = true
        _ = try context.startTask(toRender: image, from: region, to: destination, at: point)
    }

    private func copy(_ source: any MTLTexture, to destination: any MTLTexture, command: any MTLCommandBuffer) throws {
        guard let blit = command.makeBlitCommandEncoder() else {
            throw PipelineError(AppText("无法提交预览缓存", "Could not submit the preview cache."))
        }
        blit.copy(
            from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: source.width, height: source.height, depth: 1),
            to: destination, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
    }
}

enum PreviewSurfaceSizing {
    /// On a scaled HiDPI monitor (e.g. a 3840×2160 4K OLED set to "Looks like 2560×1440", producing a
    /// 5120×2880 virtual backing), rendering fullscreen video at the oversampled backing forces
    /// `3840 → 5120 → 3840` double resampling and 1.78× drawable fillrate. Cap immersive drawables to
    /// the physical panel resolution when aspects match so 4K frames map 1:1 to physical pixels.
    static let prefersNativeFullscreenDrawable =
        ProcessInfo.processInfo.environment["PLAYGLIDE_NATIVE_FULLSCREEN_DRAWABLE"] != "0"

    static func drawableSize(
        backing: VideoSize, nativePhysical: VideoSize?, immersive: Bool,
        prefersNative: Bool = prefersNativeFullscreenDrawable
    ) -> VideoSize {
        guard prefersNative, immersive, let native = nativePhysical,
            backing.width > 0, backing.height > 0, native.width > 0, native.height > 0
        else { return backing }
        guard backing.width > native.width || backing.height > native.height else { return backing }
        let backingAspect = Double(backing.width) / Double(backing.height)
        let nativeAspect = Double(native.width) / Double(native.height)
        guard abs(backingAspect - nativeAspect) / max(backingAspect, nativeAspect) <= 0.02 else {
            return backing
        }
        return native
    }
}

enum PreviewContainerPolicy {
    /// Keep a unified 10-bit `itur_2100_PQ` EDR container when the display already runs macOS HDR
    /// (`maximumExtendedDynamicRangeColorComponentValue > 1.0`), avoiding DP 1.4 DSC sRGB <-> PQ
    /// mode-switch blackouts (`PLAYGLIDE_UNIFIED_EDR_CONTAINER=0` disables).
    static let unifiedEDRContainerEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_UNIFIED_EDR_CONTAINER"] == "1"
    static let defaultPreviewPixelFormat: MTLPixelFormat =
        ProcessInfo.processInfo.environment["PLAYGLIDE_PREVIEW_10BIT"] == "0" ? .bgra8Unorm : .bgr10a2Unorm

    static func prefersPQContainer(
        hdr10Input: Bool,
        displayEDRHeadroom: CGFloat,
        unifiedEnabled: Bool = unifiedEDRContainerEnabled
    ) -> Bool {
        if hdr10Input { return true }
        guard unifiedEnabled, displayEDRHeadroom.isFinite else { return false }
        return displayEDRHeadroom > 1.001
    }

    /// Selects Apple's documented `.rgba16Float` + `extendedLinearITUR_2020` EDR container for windowed
    /// HDR/EDR compositing (avoiding the macOS 27 WindowServer blackout of `.bgr10a2Unorm` `itur_2100_PQ`
    /// layers on external HDR displays), while keeping `.bgr10a2Unorm` + `itur_2100_PQ` in fullscreen to
    /// preserve 1-refresh (8.33 ms @ 120 Hz) Apple Silicon Direct-to-Display scanout.
    static func containerState(
        hdr10Input: Bool,
        displayEDRHeadroom: CGFloat,
        immersive: Bool,
        referencePQ: Bool,
        unifiedEnabled: Bool = unifiedEDRContainerEnabled
    ) -> PreviewLayerContainerState {
        if !hdr10Input, EnhanceStore.current.wantsSDRBoost {
            return PreviewLayerContainerState(
                pqActive: false, linearEDR: true, referencePQ: referencePQ, sdrBoost: true)
        }
        let wantsEDR = prefersPQContainer(
            hdr10Input: hdr10Input, displayEDRHeadroom: displayEDRHeadroom, unifiedEnabled: unifiedEnabled)
        guard wantsEDR else {
            return PreviewLayerContainerState(pqActive: false, linearEDR: false, referencePQ: referencePQ)
        }
        return PreviewLayerContainerState(pqActive: true, linearEDR: !immersive, referencePQ: referencePQ)
    }
}

struct MetalPreviewSurface: NSViewRepresentable {
    let mailbox: FrameMailbox
    let active: Bool
    let outputFrameDuration: Double
    let presentationMode: PresentationMode
    let prefersLateSelection: Bool
    var immersive = false
    var roundedCorners = false
    var hdr10Active = false
    var hdrDisplayStyle: HDRDisplayStyle = .defaultStyle
    var onPointerMove: (@MainActor (Bool, Bool) -> Void)?
    var onDisplayIDChange: (@MainActor (Int?) -> Void)?
    var onDisplayEDRHeadroomChange: (@MainActor (Double) -> Void)?
    func makeCoordinator() -> PreviewCoordinator { PreviewCoordinator(mailbox: mailbox) }
    func makeNSView(context: Context) -> MetalPreviewView {
        let view = MetalPreviewView(frame: .zero)
        view.onDrawableSizeChange = { [mailbox, weak coordinator = context.coordinator] size in
            mailbox.setPreviewPixelSize(size)
            coordinator?.setDrawableSize(size)
        }
        view.onScreenChange = { [weak view, weak coordinator = context.coordinator] maximumFPS in
            coordinator?.setScreenCapabilities(
                maximumFPS: maximumFPS, supportsVariableRefreshRate: view?.supportsVariableRefreshRate ?? false)
        }
        view.onDisplayEDRChange = {
            [weak coordinator = context.coordinator, onDisplayEDRHeadroomChange] containerHeadroom, uiHeadroom in
            coordinator?.setDisplayEDRHeadroom(containerHeadroom)
            onDisplayEDRHeadroomChange?(Double(uiHeadroom))
        }
        view.onDisplayIDChange = onDisplayIDChange
        view.reportDisplayIDIfNeeded()
        view.reportEDRHeadroomIfNeeded()
        updateNSView(view, context: context)
        return view
    }
    func updateNSView(_ view: MetalPreviewView, context: Context) {
        if !context.coordinator.attached, let layer = view.layer as? CAMetalLayer {
            context.coordinator.attach(layer, containerController: view.containerController)
        }
        view.onPointerMove = onPointerMove
        view.onDisplayIDChange = onDisplayIDChange
        view.onDisplayEDRChange = {
            [weak coordinator = context.coordinator, onDisplayEDRHeadroomChange] containerHeadroom, uiHeadroom in
            coordinator?.setDisplayEDRHeadroom(containerHeadroom)
            onDisplayEDRHeadroomChange?(Double(uiHeadroom))
        }
        view.setRoundedCorners(roundedCorners)
        view.setHDRDisplayStyle(hdrDisplayStyle)
        view.setHDR10Active(hdr10Active)
        view.setImmersive(immersive)
        context.coordinator.update(
            active: active, interval: outputFrameDuration,
            maximumFPS: view.maximumFPS, supportsVariableRefreshRate: view.supportsVariableRefreshRate,
            presentationMode: presentationMode,
            prefersLateSelection: prefersLateSelection, immersive: immersive,
            displayEDRHeadroom: view.displayEDRHeadroom, hdrDisplayStyle: hdrDisplayStyle)
    }
    static func dismantleNSView(_ nsView: MetalPreviewView, coordinator: PreviewCoordinator) {
        nsView.onScreenChange = nil
        nsView.onDisplayEDRChange = nil
        let displayChange = nsView.onDisplayIDChange
        nsView.onDisplayIDChange = nil
        displayChange?(nil)
        nsView.stopObservingWindow()
        coordinator.stop()
    }
}

struct SystemDisplayHDRDescriptor: Equatable, Sendable {
    let displayID: Int
    let hasHDRModes: Bool
    let preferHDRModes: Bool
    let canToggleHDR: Bool
}

@MainActor
final class SystemDisplayHDRController {
    static let shared = SystemDisplayHDRController()

    /// Restrict automatic HDR toggling to the exact display hosting the preview window
    /// (`PLAYGLIDE_STRICT_HDR_DISPLAY=0` restores legacy first-HDR-display fallback for A/B).
    nonisolated static let strictDisplayMatchingEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_STRICT_HDR_DISPLAY"] != "0"
    static let persistedManagedDisplayIDsKey = "com.eliosxie.PlayGlide.managedHDRDisplayIDs.v1"

    private(set) var managedDisplayIDs: Set<Int> = []
    private var bundleLoaded = false
    private let strictDisplayMatching: Bool
    private let persistence: UserDefaults?
    private var hasRestoredOrphanedDisplays = false
    private var terminationSignalSources: [any DispatchSourceSignal] = []
    private var listDisplays: (@MainActor () -> [SystemDisplayHDRDescriptor])?
    private var setPreferHDRModes: (@MainActor (Int, Bool) -> Void)?
    private var fallbackDisplayID: (@MainActor () -> Int?)?

    private init() {
        self.strictDisplayMatching = Self.strictDisplayMatchingEnabled
        self.persistence = .standard
        restoreOrphanedManagedDisplays()
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                SystemDisplayHDRController.shared.restoreManagedDisplays()
            }
        }
        installTerminationSignalSources()
    }

    init(
        strictDisplayMatching: Bool = SystemDisplayHDRController.strictDisplayMatchingEnabled,
        persistence: UserDefaults? = nil,
        listDisplays: @escaping @MainActor () -> [SystemDisplayHDRDescriptor],
        setPreferHDRModes: @escaping @MainActor (Int, Bool) -> Void,
        fallbackDisplayID: @escaping @MainActor () -> Int? = { nil }
    ) {
        self.strictDisplayMatching = strictDisplayMatching
        self.persistence = persistence
        self.listDisplays = listDisplays
        self.setPreferHDRModes = setPreferHDRModes
        self.fallbackDisplayID = fallbackDisplayID
        restoreOrphanedManagedDisplays()
    }

    func restoreOrphanedManagedDisplays() {
        guard !hasRestoredOrphanedDisplays else { return }
        hasRestoredOrphanedDisplays = true
        guard let persistence,
            let stored = persistence.array(forKey: Self.persistedManagedDisplayIDsKey) as? [Int],
            !stored.isEmpty
        else { return }
        managedDisplayIDs.formUnion(stored)
        restoreManagedDisplays()
    }

    private func installTerminationSignalSources() {
        // Dispatch signal sources observe delivery without overriding the default signal
        // disposition, so SIG_IGN is required before attaching the source
        // (`man 3 dispatch_source_create`, `MacOSX.sdk/usr/include/dispatch/source.h`).
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    SystemDisplayHDRController.shared.cancelTerminationSignalSources()
                    SystemDisplayHDRController.shared.restoreManagedDisplays()
                    NSApplication.shared.terminate(nil)
                }
                signal(sig, SIG_DFL)
                raise(sig)
            }
            source.resume()
            terminationSignalSources.append(source)
        }
    }

    private func cancelTerminationSignalSources() {
        for source in terminationSignalSources {
            source.cancel()
        }
        terminationSignalSources.removeAll()
    }

    private func persistManagedDisplayIDs() {
        guard let persistence else { return }
        if managedDisplayIDs.isEmpty {
            persistence.removeObject(forKey: Self.persistedManagedDisplayIDsKey)
        } else {
            persistence.set(managedDisplayIDs.sorted(), forKey: Self.persistedManagedDisplayIDsKey)
        }
    }

    func update(hdrSessionActive: Bool, policy: SystemHDRPolicy, immersive: Bool, displayID: Int? = nil) {
        guard policy != .manual else {
            restoreManagedDisplays()
            return
        }
        let shouldEnable = hdrSessionActive && (policy == .session || (policy == .fullscreen && immersive))
        if shouldEnable {
            enableHDR(on: displayID)
        } else {
            restoreManagedDisplays()
        }
    }

    private static func safeValue<T>(forKey key: String, on object: NSObject) -> T? {
        guard object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key) as? T
    }

    private func loadMonitorPanel() -> [NSObject] {
        if !bundleLoaded {
            bundleLoaded =
                Bundle(path: "/System/Library/PrivateFrameworks/MonitorPanel.framework")?.load() ?? false
        }
        guard bundleLoaded,
            let cls = NSClassFromString("MPDisplayMgr") as? NSObject.Type
        else { return [] }
        let manager = cls.init()
        return Self.safeValue(forKey: "displays", on: manager) ?? []
    }

    private func currentDisplays() -> [SystemDisplayHDRDescriptor] {
        if let listDisplays { return listDisplays() }
        let setSelector = NSSelectorFromString("setPreferHDRModes:")
        return loadMonitorPanel().compactMap { display in
            guard let id: Int = Self.safeValue(forKey: "displayID", on: display) else { return nil }
            let hasHDRModes: Bool = Self.safeValue(forKey: "hasHDRModes", on: display) ?? false
            let preferHDRModes: Bool = Self.safeValue(forKey: "preferHDRModes", on: display) ?? false
            return SystemDisplayHDRDescriptor(
                displayID: id,
                hasHDRModes: hasHDRModes,
                preferHDRModes: preferHDRModes,
                canToggleHDR: display.responds(to: setSelector)
            )
        }
    }

    private func applyPreferHDRModes(_ enabled: Bool, to displayID: Int) {
        if let setPreferHDRModes {
            setPreferHDRModes(displayID, enabled)
            return
        }
        let setSelector = NSSelectorFromString("setPreferHDRModes:")
        guard
            let target = loadMonitorPanel().first(where: {
                (Self.safeValue(forKey: "displayID", on: $0) as Int?) == displayID
                    && (Self.safeValue(forKey: "hasHDRModes", on: $0) as Bool?) == true
                    && $0.responds(to: setSelector)
            })
        else { return }
        target.setValue(enabled, forKey: "preferHDRModes")
    }

    private func activeScreenDisplayID() -> Int? {
        if let fallbackDisplayID { return fallbackDisplayID() }
        let window =
            NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible })
        let screen = window?.screen ?? NSScreen.main
        return (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue
    }

    private func enableHDR(on previewDisplayID: Int?) {
        if strictDisplayMatching, let previewDisplayID, managedDisplayIDs == [previewDisplayID] {
            return
        }
        let displays = currentDisplays()
        let target: SystemDisplayHDRDescriptor?
        if strictDisplayMatching {
            guard let previewDisplayID else {
                restoreManagedDisplays(excluding: nil, using: displays)
                return
            }
            restoreManagedDisplays(excluding: previewDisplayID, using: displays)
            target = displays.first(where: {
                $0.displayID == previewDisplayID && $0.hasHDRModes && $0.canToggleHDR
            })
        } else {
            let preferredID = previewDisplayID ?? activeScreenDisplayID()
            let candidate =
                displays.first(where: {
                    $0.displayID == preferredID && $0.hasHDRModes && $0.canToggleHDR
                })
                ?? displays.first(where: { $0.hasHDRModes && $0.canToggleHDR })
            restoreManagedDisplays(excluding: candidate?.displayID, using: displays)
            target = candidate
        }
        guard let target else { return }
        if !target.preferHDRModes {
            managedDisplayIDs.insert(target.displayID)
            persistManagedDisplayIDs()
            applyPreferHDRModes(true, to: target.displayID)
        }
    }

    func restoreManagedDisplays() {
        restoreManagedDisplays(excluding: nil, using: nil)
    }

    private func restoreManagedDisplays(excluding keepID: Int?, using cachedDisplays: [SystemDisplayHDRDescriptor]?) {
        guard !managedDisplayIDs.isEmpty else { return }
        let toRestore = keepID.map { managedDisplayIDs.subtracting([$0]) } ?? managedDisplayIDs
        guard !toRestore.isEmpty else { return }
        let displays = cachedDisplays ?? currentDisplays()
        for display in displays where toRestore.contains(display.displayID) {
            if display.hasHDRModes && display.canToggleHDR && display.preferHDRModes {
                applyPreferHDRModes(false, to: display.displayID)
            }
        }
        managedDisplayIDs.subtract(toRestore)
        persistManagedDisplayIDs()
    }
}

struct PreviewLayerContainerState: Sendable, Equatable {
    var pqActive = false
    var linearEDR = false
    var referencePQ = PreviewImageRenderer.hdr10ReferencePQEnabled
    /// Lumora: SDR source expanded into an extended-range linear drawable (no HDR10 metadata).
    var sdrBoost = false

    static func needsLayerUpdate(from current: Self, to target: Self) -> Bool {
        current.pqActive != target.pqActive
            || current.linearEDR != target.linearEDR
            || current.sdrBoost != target.sdrBoost
            || (target.pqActive && current.referencePQ != target.referencePQ)
    }
}

/// Single thread-safe source of truth for `CAMetalLayer` HDR/SDR color-container properties.
/// Main-thread `CATransaction` mutations update `applied`, while the background presentation thread
/// always encodes the already-allocated `CAMetalDrawable` against `applied` and schedules main-thread
/// transitions asynchronously so container and drawable encoding never mismatch on a transition frame.
final class PreviewLayerContainerController: Sendable {
    private struct State: Sendable {
        var applied: PreviewLayerContainerState
        var pending: PreviewLayerContainerState?
    }

    private let state: Mutex<State>

    init(initial: PreviewLayerContainerState = PreviewLayerContainerState()) {
        state = Mutex(State(applied: initial, pending: nil))
    }

    var appliedState: PreviewLayerContainerState { state.withLock(\.applied) }

    @MainActor
    func applyOnMainThread(
        _ target: PreviewLayerContainerState, to layer: CAMetalLayer, authoritative: Bool = true
    ) {
        let resolvedTarget = state.withLock { state -> PreviewLayerContainerState? in
            // Authoritative main-thread UI/view switches (e.g. fullscreen toggle) override any stale
            // background `pending` state; background coalesced dispatches converge to `pending ?? target`.
            let desired = authoritative ? target : (state.pending ?? target)
            let changed = PreviewLayerContainerState.needsLayerUpdate(from: state.applied, to: desired)
            state.pending = nil
            if !changed { state.applied = desired }
            return changed ? desired : nil
        }
        guard let desired = resolvedTarget else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let defaultPixelFormat = PreviewContainerPolicy.defaultPreviewPixelFormat
        let targetPixelFormat: MTLPixelFormat = desired.linearEDR ? .rgba16Float : defaultPixelFormat
        if layer.pixelFormat != targetPixelFormat {
            layer.pixelFormat = targetPixelFormat
        }
        let wantsEDR = desired.pqActive || desired.linearEDR
        layer.wantsExtendedDynamicRangeContent = wantsEDR
        if #available(macOS 26.0, *) {
            layer.preferredDynamicRange = wantsEDR ? .high : .standard
            layer.contentsHeadroom = wantsEDR ? (desired.referencePQ ? 10.0 : 5.0) : 0
        }
        if desired.sdrBoost {
            if #available(macOS 26.0, *) {
                layer.contentsHeadroom = 5.0
            }
            layer.colorspace = EnhanceStore.current.resolvedExtendedLinearColorSpace
            layer.edrMetadata = nil
        } else if desired.linearEDR {
            layer.colorspace = PixelConverter.extendedLinearITUR2020
            layer.edrMetadata = MetalPreviewView.makeHDR10EDRMetadata(referencePQ: desired.referencePQ)
        } else if desired.pqActive {
            layer.colorspace = PixelConverter.itur2100PQ
            layer.edrMetadata = MetalPreviewView.makeHDR10EDRMetadata(referencePQ: desired.referencePQ)
        } else {
            layer.colorspace = EnhanceStore.current.resolvedColorSpace
            layer.edrMetadata = nil
        }
        CATransaction.commit()
        state.withLock { $0.applied = desired }
    }

    func resolveDrawableEncoding(
        desired: PreviewLayerContainerState,
        scheduleMainApply: (PreviewLayerContainerState) -> Void
    ) -> PreviewLayerContainerState {
        let (activeForDrawable, toSchedule) = state.withLock {
            state -> (PreviewLayerContainerState, PreviewLayerContainerState?) in
            let applied = state.applied
            let effectiveTarget = state.pending ?? applied
            if PreviewLayerContainerState.needsLayerUpdate(from: effectiveTarget, to: desired) {
                state.pending = desired
                return (applied, desired)
            }
            return (applied, nil)
        }
        if let toSchedule {
            scheduleMainApply(toSchedule)
        }
        return activeForDrawable
    }

    /// Commits a scheduled container transition in deterministic unit tests without requiring a live `CAMetalLayer`.
    func commitPendingForTesting(_ target: PreviewLayerContainerState, authoritative: Bool = false) {
        state.withLock { state in
            let desired = authoritative ? target : (state.pending ?? target)
            state.applied = desired
            state.pending = nil
        }
    }
}

@MainActor
final class MetalPreviewView: NSView {
    static let windowedCornerRadius: CGFloat = 14

    /// HDR10 mastering peak luminance aligned to display style: 1000-nit SMPTE ST 2086 reference peak
    /// in `.reference` mode and 500-nit enhanced mapping in `.enhanced` mode.
    nonisolated static func hdr10EDRPeakLuminance(referencePQ: Bool) -> Float {
        referencePQ ? 1000.0 : 500.0
    }

    /// HDR10 mastering metadata with 100-nit reference diffuse white.
    /// Required by macOS WindowServer for `itur_2100_PQ` layers so values > 100 nits (PQ > 0.508)
    /// tone-map smoothly into active EDR headroom instead of hard-clipping at 100 nits.
    nonisolated static func makeHDR10EDRMetadata(
        referencePQ: Bool = PreviewImageRenderer.hdr10ReferencePQEnabled
    ) -> CAEDRMetadata {
        CAEDRMetadata.hdr10(
            minLuminance: referencePQ ? 0.0001 : 0.0005,
            maxLuminance: hdr10EDRPeakLuminance(referencePQ: referencePQ),
            opticalOutputScale: 100.0)
    }

    var onDrawableSizeChange: ((VideoSize) -> Void)?
    var onScreenChange: (@MainActor (Float) -> Void)?
    var onDisplayEDRChange: (@MainActor (CGFloat, CGFloat) -> Void)?
    var onDisplayIDChange: (@MainActor (Int?) -> Void)?
    var onPointerMove: (@MainActor (Bool, Bool) -> Void)?
    var displayID: Int? {
        (window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue
    }
    var maximumFPS: Float {
        let rate = window?.screen?.maximumFramesPerSecond ?? 120
        return rate > 0 ? Float(rate) : 60
    }
    var supportsVariableRefreshRate: Bool {
        guard let screen = window?.screen else { return false }
        return (screen.maximumRefreshInterval - screen.minimumRefreshInterval) > 0.0005
    }
    var displayEDRHeadroom: CGFloat {
        window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0
    }
    /// Reports active or display-mode-enabled EDR headroom so windowed HDR on external monitors
    /// (where `maximumExtendedDynamicRangeColorComponentValue` can report `1.0` while
    /// `maximumPotentialExtendedDynamicRangeColorComponentValue` is `> 1.0`) is recognized as HDR.
    var effectiveDisplayEDRHeadroom: CGFloat {
        guard let screen = window?.screen else { return 1.0 }
        return max(
            screen.maximumExtendedDynamicRangeColorComponentValue,
            screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
    }
    let containerController = PreviewLayerContainerController()
    private var pointerTrackingArea: NSTrackingArea?
    private var lastPointerLocation: NSPoint?
    private var hasReportedDisplayID = false
    private var lastReportedDisplayID: Int?
    private var lastReportedContainerEDRHeadroom: CGFloat?
    private var lastReportedUIEDRHeadroom: CGFloat?
    private var immersive = false
    private var hdr10Active = false
    private var hdrDisplayStyle: HDRDisplayStyle = .defaultStyle
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(enhanceColorSpaceChanged(_:)), name: EnhanceStore.colorSpaceChanged, object: nil)
    }
    @objc private func enhanceColorSpaceChanged(_ note: Notification) {
        guard let metalLayer = layer as? CAMetalLayer else { return }
        let boosted = metalLayer.wantsExtendedDynamicRangeContent && metalLayer.edrMetadata == nil
            && metalLayer.pixelFormat == .rgba16Float
        guard boosted || !metalLayer.wantsExtendedDynamicRangeContent else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.colorspace =
            boosted
            ? EnhanceStore.current.resolvedExtendedLinearColorSpace : EnhanceStore.current.resolvedColorSpace
        CATransaction.commit()
    }
    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { true }
    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = MTLCreateSystemDefaultDevice()
        layer.pixelFormat = PreviewContainerPolicy.defaultPreviewPixelFormat
        // All preview outputs write via MTLRenderCommandEncoder, allowing lossless TBDR
        // framebuffer compression and Apple Silicon fullscreen Direct-to-Display scanout.
        layer.framebufferOnly = true
        layer.colorspace = EnhanceStore.current.resolvedColorSpace
        layer.displaySyncEnabled = true
        // Windowed macOS can retain a drawable across several display intervals.
        // Keep the native triple-buffer pool; bound app queueing separately.
        layer.maximumDrawableCount = 3
        layer.isOpaque = true
        return layer
    }
    func setRoundedCorners(_ rounded: Bool) {
        guard let layer else { return }
        let radius = rounded ? Self.windowedCornerRadius : 0
        guard layer.cornerRadius != radius || layer.masksToBounds != rounded else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.cornerRadius = radius
        layer.masksToBounds = rounded
        CATransaction.commit()
    }
    func setImmersive(_ value: Bool) {
        guard immersive != value else { return }
        immersive = value
        lastPointerLocation = value ? window?.mouseLocationOutsideOfEventStream : nil
        syncLayerColorContainer()
        resizeSurface()
    }
    func setHDRDisplayStyle(_ style: HDRDisplayStyle) {
        guard hdrDisplayStyle != style else { return }
        hdrDisplayStyle = style
        syncLayerColorContainer()
    }
    func setHDR10Active(_ value: Bool) {
        guard hdr10Active != value else { return }
        hdr10Active = value
        syncLayerColorContainer()
    }
    func reportDisplayIDIfNeeded() {
        let current = displayID
        guard !hasReportedDisplayID || lastReportedDisplayID != current else { return }
        hasReportedDisplayID = true
        lastReportedDisplayID = current
        onDisplayIDChange?(current)
    }
    func reportEDRHeadroomIfNeeded() {
        let container = displayEDRHeadroom
        let ui = effectiveDisplayEDRHeadroom
        if let lastContainer = lastReportedContainerEDRHeadroom,
            let lastUI = lastReportedUIEDRHeadroom,
            abs(lastContainer - container) <= 0.005,
            abs(lastUI - ui) <= 0.005
        {
            return
        }
        lastReportedContainerEDRHeadroom = container
        lastReportedUIEDRHeadroom = ui
        onDisplayEDRChange?(container, ui)
    }
    private func syncLayerColorContainer() {
        guard let layer = layer as? CAMetalLayer else { return }
        let headroom = displayEDRHeadroom
        let refPQ = hdrDisplayStyle == .reference
        let desired = PreviewContainerPolicy.containerState(
            hdr10Input: hdr10Active, displayEDRHeadroom: headroom, immersive: immersive, referencePQ: refPQ)
        containerController.applyOnMainThread(desired, to: layer, authoritative: true)
        reportEDRHeadroomIfNeeded()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTrackingArea { removeTrackingArea(pointerTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTrackingArea = area
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard immersive else { return }
        let location = event.locationInWindow
        if let last = lastPointerLocation, hypot(location.x - last.x, location.y - last.y) < 3.0 {
            // macOS unhides the cursor on any micro-movement; reschedule auto-hide without flashing chrome.
            onPointerMove?(false, false)
            return
        }
        lastPointerLocation = location
        let localPoint = convert(location, from: nil)
        let nearTopChrome = localPoint.y >= bounds.height - 88
        onPointerMove?(nearTopChrome, true)
    }
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard immersive else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        let nearTopChrome = localPoint.y >= bounds.height - 88
        onPointerMove?(nearTopChrome, true)
    }
    override func layout() {
        super.layout()
        resizeSurface()
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        stopObservingWindow()
        if newWindow == nil {
            hasReportedDisplayID = false
            lastReportedDisplayID = nil
            onDisplayIDChange?(nil)
        }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            // AppKit's 15-second NSPersistentUIManager state-restoration flush snapshots restorable
            // windows, which forces macOS WindowServer out of fullscreen Direct-to-Display scanout
            // (+1 refresh / +8.33 ms permanent latency on external 120 Hz displays).
            if window.isRestorable { window.isRestorable = false }
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowDidChangeScreen(_:)), name: NSWindow.didChangeScreenNotification,
                object: window)
            NotificationCenter.default.addObserver(
                self, selector: #selector(screenParametersDidChange(_:)),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(screenParametersDidChange(_:)),
                name: NSScreen.colorSpaceDidChangeNotification, object: nil)
        }
        reportDisplayIDIfNeeded()
        onScreenChange?(maximumFPS)
        syncLayerColorContainer()
        resizeSurface()
    }
    fileprivate func stopObservingWindow() {
        NotificationCenter.default.removeObserver(
            self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.removeObserver(
            self, name: NSScreen.colorSpaceDidChangeNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: window)
    }
    @objc private func windowDidChangeScreen(_ notification: Notification) {
        reportDisplayIDIfNeeded()
        onScreenChange?(maximumFPS)
        syncLayerColorContainer()
        resizeSurface()
    }
    @objc private func screenParametersDidChange(_ notification: Notification) {
        reportDisplayIDIfNeeded()
        onScreenChange?(maximumFPS)
        syncLayerColorContainer()
        resizeSurface()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onScreenChange?(maximumFPS)
        syncLayerColorContainer()
        resizeSurface()
    }
    private static func nativePhysicalSize(of screen: NSScreen?) -> VideoSize? {
        guard let screen,
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return nil }
        let displayID = CGDirectDisplayID(number.uint32Value)
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode], !modes.isEmpty else {
            return nil
        }
        let nativeFlag: UInt32 = 0x0200_0000  // kDisplayModeNativeFlag
        if let native = modes.filter({ ($0.ioFlags & nativeFlag) != 0 })
            .max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }),
            native.pixelWidth > 0, native.pixelHeight > 0
        {
            return VideoSize(width: native.pixelWidth, height: native.pixelHeight)
        }
        if let oneX = modes.filter({ $0.pixelWidth == $0.width && $0.pixelHeight == $0.height })
            .max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }),
            oneX.pixelWidth > 0, oneX.pixelHeight > 0
        {
            return VideoSize(width: oneX.pixelWidth, height: oneX.pixelHeight)
        }
        return nil
    }
    private func resizeSurface() {
        guard let layer = layer as? CAMetalLayer else { return }
        let scale = window?.backingScaleFactor ?? 1
        if layer.contentsScale != scale { layer.contentsScale = scale }
        let backing = convertToBacking(bounds).size
        let backingSize = VideoSize(width: Int(backing.width.rounded()), height: Int(backing.height.rounded()))
        let size = PreviewSurfaceSizing.drawableSize(
            backing: backingSize, nativePhysical: Self.nativePhysicalSize(of: window?.screen), immersive: immersive)
        let targetSize = CGSize(width: size.width, height: size.height)
        if layer.drawableSize != targetSize { layer.drawableSize = targetSize }
        onDrawableSizeChange?(size)
    }
}

@MainActor
final class PreviewCoordinator {
    private let mailbox: FrameMailbox
    private var worker: PreviewWorker?
    var attached: Bool { worker != nil }
    init(mailbox: FrameMailbox) { self.mailbox = mailbox }
    func attach(
        _ layer: CAMetalLayer, containerController: PreviewLayerContainerController = PreviewLayerContainerController()
    ) {
        worker = PreviewWorker(layer: layer, mailbox: mailbox, containerController: containerController)
    }
    func setDrawableSize(_ size: VideoSize) { worker?.setDrawableSize(size) }
    func setMaximumFPS(_ rate: Float) { worker?.setMaximumFPS(rate) }
    func setScreenCapabilities(maximumFPS: Float, supportsVariableRefreshRate: Bool) {
        worker?.setScreenCapabilities(
            maximumFPS: maximumFPS, supportsVariableRefreshRate: supportsVariableRefreshRate)
    }
    func setDisplayEDRHeadroom(_ headroom: CGFloat) { worker?.setDisplayEDRHeadroom(headroom) }
    func update(
        active: Bool, interval: Double, maximumFPS: Float, supportsVariableRefreshRate: Bool = true,
        presentationMode: PresentationMode,
        prefersLateSelection: Bool, immersive: Bool = false, displayEDRHeadroom: CGFloat = 1.0,
        hdrDisplayStyle: HDRDisplayStyle = .defaultStyle
    ) {
        worker?.update(
            active: active, interval: interval, maximumFPS: maximumFPS,
            supportsVariableRefreshRate: supportsVariableRefreshRate, presentationMode: presentationMode,
            prefersLateSelection: prefersLateSelection, immersive: immersive,
            displayEDRHeadroom: displayEDRHeadroom, hdrDisplayStyle: hdrDisplayStyle)
    }
    func stop() {
        worker?.stop()
        worker = nil
    }
    deinit { worker?.stop() }
}

/// Core Animation's Metal surface is shared with the view for sizing, while drawable
/// acquisition/rendering belongs to one worker run loop. No pixel buffer uses unchecked Sendable.
private final class DisplaySurface: @unchecked Sendable {
    let layer: CAMetalLayer
    let link: CAMetalDisplayLink

    @MainActor init(_ layer: CAMetalLayer) {
        self.layer = layer
        link = CAMetalDisplayLink(metalLayer: layer)
    }
}

/// Zero-polling version-0 `CFRunLoopSource` wakeup bridge for `PreviewWorker`, replacing 50 ms timer polling
/// so control/display-link updates apply in sub-millisecond latency with zero idle wakeups.
final class PreviewRunLoopSignal: Sendable {
    private final class Target: @unchecked Sendable {
        let runLoop: CFRunLoop
        let source: CFRunLoopSource
        init(runLoop: CFRunLoop, source: CFRunLoopSource) {
            self.runLoop = runLoop
            self.source = source
        }
    }
    private struct State: Sendable {
        var target: Target?
        var pendingWake = false
    }

    private let state = Mutex(State())

    func attachToCurrentRunLoop() {
        let runLoop = CFRunLoopGetCurrent()!
        var context = CFRunLoopSourceContext()
        context.version = 0
        context.perform = { _ in
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        guard let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) else { return }
        CFRunLoopAddSource(runLoop, source, .defaultMode)
        let shouldSignal = state.withLock { state -> Bool in
            state.target = Target(runLoop: runLoop, source: source)
            let pending = state.pendingWake
            state.pendingWake = false
            return pending
        }
        if shouldSignal {
            CFRunLoopSourceSignal(source)
            CFRunLoopWakeUp(runLoop)
        }
    }

    func detachFromCurrentRunLoop() {
        let detached = state.withLock { state -> Target? in
            let current = state.target
            state.target = nil
            state.pendingWake = false
            return current
        }
        if let detached {
            CFRunLoopRemoveSource(detached.runLoop, detached.source, .defaultMode)
            CFRunLoopSourceInvalidate(detached.source)
        }
    }

    func wake() {
        let target = state.withLock { state -> Target? in
            guard let target = state.target else {
                state.pendingWake = true
                return nil
            }
            return target
        }
        if let target {
            CFRunLoopSourceSignal(target.source)
            CFRunLoopWakeUp(target.runLoop)
        }
    }

    func wait(timeout seconds: CFTimeInterval = 3600) {
        _ = CFRunLoopRunInMode(.defaultMode, seconds, false)
    }
}

private final class PreviewWorker: Sendable {
    private struct Control: Sendable {
        var active = false
        var immersive = false
        var displayEDRHeadroom: CGFloat = 1.0
        var hdrDisplayStyle: HDRDisplayStyle = .defaultStyle
        var timing = PreviewDisplayTiming()
        var drawableSize = VideoSize(width: 0, height: 0)
        var revision: UInt64 = 1
        var stopped = false
    }
    private final class ControlBox: Sendable {
        let state = Mutex(Control())
    }
    private let control = ControlBox()
    private let signal = PreviewRunLoopSignal()
    @MainActor init(
        layer: CAMetalLayer, mailbox: FrameMailbox,
        containerController: PreviewLayerContainerController = PreviewLayerContainerController()
    ) {
        let surface = DisplaySurface(layer)
        let control = control
        let signal = signal
        let size = layer.drawableSize
        control.state.withLock {
            $0.drawableSize = VideoSize(width: Int(size.width.rounded()), height: Int(size.height.rounded()))
        }
        let thread = Thread {
            let renderer = PreviewRenderer(
                surface: surface, mailbox: mailbox, containerController: containerController
            ) {
                control.state.withLock(\.drawableSize)
            }
            signal.attachToCurrentRunLoop()
            renderer.install()
            var appliedRevision: UInt64 = 0
            while true {
                let settings = control.state.withLock { $0 }
                if settings.stopped { break }
                if settings.revision != appliedRevision {
                    appliedRevision = settings.revision
                    renderer.configure(
                        active: settings.active, frameRateRange: settings.timing.frameRateRange,
                        maximumFPS: settings.timing.maximumFPS, lateSelection: settings.timing.lateSelection,
                        immersive: settings.immersive, displayEDRHeadroom: settings.displayEDRHeadroom,
                        hdrDisplayStyle: settings.hdrDisplayStyle)
                }
                signal.wait()
            }
            renderer.shutdown()
            signal.detachFromCurrentRunLoop()
        }
        thread.name = "PlayGlide.video.presentation"
        thread.qualityOfService = .userInteractive
        thread.start()
    }
    func update(
        active: Bool, interval: Double, maximumFPS: Float, supportsVariableRefreshRate: Bool = true,
        presentationMode: PresentationMode,
        prefersLateSelection: Bool, immersive: Bool = false, displayEDRHeadroom: CGFloat = 1.0,
        hdrDisplayStyle: HDRDisplayStyle = .defaultStyle
    ) {
        let nextTiming = PreviewDisplayTiming(
            outputInterval: interval, mode: presentationMode, prefersLateSelection: prefersLateSelection,
            maximumFPS: maximumFPS, supportsVariableRefreshRate: supportsVariableRefreshRate)
        let changed = control.state.withLock { state -> Bool in
            let sameEffectiveTiming =
                state.timing.frameRateRange == nextTiming.frameRateRange
                && state.timing.lateSelection == nextTiming.lateSelection
                && state.timing.maximumFPS == nextTiming.maximumFPS
                && state.timing.supportsVariableRefreshRate == nextTiming.supportsVariableRefreshRate
            guard
                state.active != active || state.immersive != immersive
                    || abs(state.displayEDRHeadroom - displayEDRHeadroom) > 0.001
                    || state.hdrDisplayStyle != hdrDisplayStyle || !sameEffectiveTiming
            else { return false }
            state.active = active
            state.immersive = immersive
            state.displayEDRHeadroom = displayEDRHeadroom
            state.hdrDisplayStyle = hdrDisplayStyle
            state.timing = nextTiming
            state.revision &+= 1
            return true
        }
        if changed { signal.wake() }
    }
    func setMaximumFPS(_ rate: Float) {
        let changed = control.state.withLock { state -> Bool in
            guard state.timing.maximumFPS != rate else { return false }
            state.timing.maximumFPS = rate
            state.revision &+= 1
            return true
        }
        if changed { signal.wake() }
    }
    func setScreenCapabilities(maximumFPS rate: Float, supportsVariableRefreshRate vrr: Bool) {
        let changed = control.state.withLock { state -> Bool in
            guard state.timing.maximumFPS != rate || state.timing.supportsVariableRefreshRate != vrr else {
                return false
            }
            state.timing.maximumFPS = rate
            state.timing.supportsVariableRefreshRate = vrr
            state.revision &+= 1
            return true
        }
        if changed { signal.wake() }
    }
    func setDisplayEDRHeadroom(_ headroom: CGFloat) {
        let changed = control.state.withLock { state -> Bool in
            guard abs(state.displayEDRHeadroom - headroom) > 0.001 else { return false }
            state.displayEDRHeadroom = headroom
            state.revision &+= 1
            return true
        }
        if changed { signal.wake() }
    }
    func setDrawableSize(_ size: VideoSize) { control.state.withLock { $0.drawableSize = size } }
    func stop() {
        control.state.withLock {
            $0.stopped = true
            $0.revision &+= 1
        }
        signal.wake()
    }
}

/// Constructed, configured, called and destroyed on the presentation thread's run loop.
private final class PreviewRenderer: NSObject, CAMetalDisplayLinkDelegate {
    private let queue: (any MTLCommandQueue)?
    private let mailbox: FrameMailbox
    private let surface: DisplaySurface
    private let containerController: PreviewLayerContainerController
    private let currentDrawableSize: @Sendable () -> VideoSize
    private final class GPUExecutionTracker: Sendable {
        private let peak = Mutex<Double>(0)
        func record(_ seconds: Double) {
            peak.withLock { $0 = max($0, seconds) }
        }
        func drain() -> Double {
            peak.withLock { value in
                let current = value
                value = 0
                return current
            }
        }
    }
    private var displayClock = DisplayClock()
    private var selectionBudget = DrawableSelectionBudget()
    private let latestGPUExecution = GPUExecutionTracker()
    private var scanoutRecovery = ScanoutLatencyRecovery()
    private let wakesOnFrameReadiness = ProcessInfo.processInfo.environment["PLAYGLIDE_PREVIEW_READY_WAKE"] != "0"
    private let advancesLateSelectionHorizon = ProcessInfo.processInfo.environment["PLAYGLIDE_LATE_ADVANCE"] != "0"
    private let usesNominalLateAdvance = ProcessInfo.processInfo.environment["PLAYGLIDE_LATE_ADVANCE_NOMINAL"] != "0"
    private let logsDisplayLeadTransitions = ProcessInfo.processInfo.environment["PLAYGLIDE_DISPLAY_LEAD_LOG"] == "1"
    private let recoversElevatedLead = ProcessInfo.processInfo.environment["PLAYGLIDE_LEAD_RECOVER"] != "0"
    private struct RenderedPresentationState: Equatable {
        let frameID: UUID
        let compare: Bool
        let drawableSize: VideoSize
        let hdr10: Bool
        let pqOutput: Bool
        let linearEDR: Bool
        let referencePQ: Bool
    }
    private let skipsRedundantRedraw = ProcessInfo.processInfo.environment["PLAYGLIDE_SKIP_REDUNDANT_REDRAW"] != "0"
    private var lastRenderedState: RenderedPresentationState?
    private var recentCallbacks: [String] = []
    private var lastLoggedLead: Double?
    private var lateSelection = false
    private var immersive = false
    private var displayEDRHeadroom: CGFloat = 1.0
    private var referencePQ = PreviewImageRenderer.hdr10ReferencePQEnabled
    private let vrrHarmonicPacingEnabled = PreviewDisplayTiming.vrrHarmonicPacingEnabled
    private let imageRenderer: PreviewImageRenderer?
    private let enhancePass: EnhancePass?
    private var lastGeneratedFrameAt: Double = 0
    private var requestedFrameRateRange: PreviewFrameRateRange?
    private var maximumFPS: Float = 0
    private var active = false

    init(
        surface: DisplaySurface, mailbox: FrameMailbox, containerController: PreviewLayerContainerController,
        currentDrawableSize: @escaping @Sendable () -> VideoSize
    ) {
        self.surface = surface
        self.mailbox = mailbox
        self.containerController = containerController
        self.currentDrawableSize = currentDrawableSize
        let device = surface.layer.device
        let queue = device?.makeCommandQueue()
        self.queue = queue
        // Share the presentation command queue so Core Image and Metal encode on one serial timeline.
        let context = queue.map { CIContext(mtlCommandQueue: $0, options: [.cacheIntermediates: false]) }
        imageRenderer = device.flatMap { device in context.map { PreviewImageRenderer(device: device, context: $0) } }
        enhancePass = device.map { EnhancePass(device: $0) }
        super.init()
    }
    func install() {
        if PreviewImageRenderer.prewarmPipelinesEnabled {
            imageRenderer?.prewarmPipelines(pixelFormats: [surface.layer.pixelFormat, .rgba16Float, .bgra8Unorm])
        }
        let link = surface.link
        link.delegate = self
        link.preferredFrameLatency = 1
        link.isPaused = true
        link.add(to: .current, forMode: .common)
    }
    func configure(
        active: Bool, frameRateRange: PreviewFrameRateRange, maximumFPS: Float, lateSelection: Bool, immersive: Bool,
        displayEDRHeadroom: CGFloat = 1.0, hdrDisplayStyle: HDRDisplayStyle = .defaultStyle
    ) {
        self.lateSelection = lateSelection
        self.displayEDRHeadroom = displayEDRHeadroom
        let wantsRefPQ = hdrDisplayStyle == .reference
        if self.referencePQ != wantsRefPQ {
            self.referencePQ = wantsRefPQ
            imageRenderer?.hdr10ReferencePQOverride = wantsRefPQ
            lastRenderedState = nil
        }
        if self.immersive != immersive {
            self.immersive = immersive
            scanoutRecovery.reset()
        }
        if self.maximumFPS != maximumFPS {
            displayClock = DisplayClock()
            selectionBudget = DrawableSelectionBudget()
            scanoutRecovery.reset()
        }
        if requestedFrameRateRange != frameRateRange || self.maximumFPS != maximumFPS {
            surface.link.preferredFrameRateRange = CAFrameRateRange(
                minimum: frameRateRange.minimum, maximum: frameRateRange.maximum,
                preferred: frameRateRange.preferred)
            requestedFrameRateRange = frameRateRange
            self.maximumFPS = maximumFPS
        }
        if self.active != active {
            self.active = active
            surface.link.isPaused = !active
            if !active {
                displayClock = DisplayClock()
                selectionBudget = DrawableSelectionBudget()
                scanoutRecovery.reset()
                lastRenderedState = nil
                imageRenderer?.reset()
                let idleContainer = PreviewContainerPolicy.containerState(
                    hdr10Input: false, displayEDRHeadroom: displayEDRHeadroom, immersive: immersive,
                    referencePQ: referencePQ)
                _ = containerController.resolveDrawableEncoding(desired: idleContainer) { target in
                    let surface = self.surface
                    let controller = self.containerController
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            controller.applyOnMainThread(target, to: surface.layer)
                        }
                    }
                }
            }
        }
    }
    func shutdown() {
        surface.link.invalidate()
        imageRenderer?.reset()
    }
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        autoreleasepool { render(at: update.targetPresentationTimestamp, displayUpdate: update) }
    }

    private func render(at targetTime: Double, displayUpdate: CAMetalDisplayLink.Update) {
        let started = mediaHostTime()
        let rawLead = (targetTime - started) * 1000
        let rawSlack = (displayUpdate.targetTimestamp - started) * 1000
        let scanoutLag = targetTime - displayUpdate.targetTimestamp
        let scanoutLagMs = scanoutLag * 1000
        if logsDisplayLeadTransitions {
            if let prev = lastLoggedLead, abs(rawLead - prev) > 3.5 {
                let history = recentCallbacks.joined(separator: "\n  ")
                print(
                    String(
                        format:
                            "PLAYGLIDE_LEAD_JUMP t=%.4f prevLead=%.2fms newLead=%.2fms slack=%.2fms scanLag=%.2fms\n  %@",
                        started, prev, rawLead, rawSlack, scanoutLagMs, history))
                fflush(stdout)
            }
            lastLoggedLead = rawLead
        }
        func logCB(_ tag: String, extra: String = "") {
            guard logsDisplayLeadTransitions else { return }
            let entry = String(
                format: "t=%.4f lead=%.2f slack=%.2f end-dl=%.2f %@ %@",
                started, rawLead, rawSlack, (mediaHostTime() - displayUpdate.targetTimestamp) * 1000, tag, extra)
            recentCallbacks.append(entry)
            if recentCallbacks.count > 8 { recentCallbacks.removeFirst() }
        }
        guard
            displayClock.isFreshScanoutSlot(
                target: targetTime, now: started, submissionDeadline: displayUpdate.targetTimestamp)
        else {
            logCB("stale")
            return
        }
        // Even a busy renderer received this refresh; its next callback still spans one period.
        let refresh = displayClock.observeRefresh(target: targetTime)
        if recoversElevatedLead,
            scanoutRecovery.observe(
                immersive: immersive, refreshInterval: refresh, scanoutLag: scanoutLag, now: started)
        {
            if logsDisplayLeadTransitions {
                print(String(format: "PLAYGLIDE_LEAD_RECOVER t=%.4f scanLag=%.2fms", started, scanoutLagMs))
                fflush(stdout)
            }
            surface.link.isPaused = true
            surface.link.preferredFrameLatency = 1
            surface.link.isPaused = false
            displayClock = DisplayClock()
            return
        }
        let selection: (sourceTime: Double, generation: UUID?)?
        if lateSelection {
            let gpuDuration = latestGPUExecution.drain()
            if gpuDuration > 0 {
                selectionBudget.recordGPUExecution(seconds: gpuDuration)
            }
            let submissionDeadline = displayUpdate.targetTimestamp
            let delay = selectionBudget.selectionDelay(
                now: started, deadline: submissionDeadline,
                refreshInterval: vrrHarmonicPacingEnabled ? refresh : nil)
            let advance: Double
            if !advancesLateSelectionHorizon {
                advance = 0
            } else if usesNominalLateAdvance {
                advance = selectionBudget.nominalSelectionAdvance(refreshInterval: refresh, fallbackDelay: delay)
            } else {
                advance = selectionBudget.selectionAdvance(delay: delay, refreshInterval: refresh)
            }
            let sourceTime = displayClock.sourceTime(target: targetTime, now: started) + advance
            let remaining = max(0, started + delay - mediaHostTime())
            if wakesOnFrameReadiness {
                guard
                    let generation = mailbox.waitForReadyPreviewFrame(
                        at: sourceTime, refreshInterval: refresh, until: .now() + remaining)
                else {
                    logCB("inactiveWait")
                    return
                }
                selection = (sourceTime, generation)
            } else {
                guard mailbox.isActive else { return }
                if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
                selection = (sourceTime, nil)
            }
        } else {
            selection = nil
        }
        let callbackTime = selection == nil ? started : mediaHostTime()
        guard let queue, let imageRenderer else { return }
        let expectedSize = currentDrawableSize()
        guard expectedSize.width > 0, expectedSize.height > 0 else { return }
        // Live pairs use capture host-time anchors. Account for the system's scanout
        // lead before comparing deadlines, or a future timestamp discards valid frames.
        let now = mediaHostTime()
        let clockSample = selection == nil ? now : started
        let sourceTime = selection?.sourceTime ?? displayClock.sourceTime(target: targetTime, now: clockSample)
        let allowRedundantRedraw = selection == nil || now + 0.0007 < displayUpdate.targetTimestamp
        let frame: PresentationFrame
        let compare: Bool
        switch mailbox.acquireAndSelectPreviewFrame(
            at: callbackTime, target: targetTime, now: sourceTime,
            refreshInterval: refresh, displayLead: max(0, targetTime - clockSample),
            allowRedundantRedraw: allowRedundantRedraw, generation: selection?.generation)
        {
        case .gpuBusy:
            logCB("gpuBusy")
            return
        case .noFrame:
            logCB(
                "noFrame",
                extra:
                    "allowRedraw=\(allowRedundantRedraw) waitMs=\(String(format: "%.2f", (callbackTime - started) * 1000))"
            )
            return
        case .selected(let selectedFrame, let showOriginal):
            frame = selectedFrame
            compare = showOriginal
        }
        let wantsHDR10 =
            frame.hybridRecipe?.isHDR10PQ ?? frame.video.pixelBuffer.withUnsafeBuffer { PixelConverter.isHDR10PQ($0) }
        let desiredContainer = PreviewContainerPolicy.containerState(
            hdr10Input: wantsHDR10, displayEDRHeadroom: displayEDRHeadroom,
            immersive: immersive, referencePQ: referencePQ)
        // Encode this already-allocated drawable against the currently applied layer container and
        // dispatch any container transition asynchronously onto the main thread in a non-animated CATransaction.
        let drawableContainer = containerController.resolveDrawableEncoding(desired: desiredContainer) { target in
            let surface = self.surface
            let controller = self.containerController
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    controller.applyOnMainThread(target, to: surface.layer, authoritative: false)
                }
            }
        }
        let expectedRenderState = RenderedPresentationState(
            frameID: frame.id, compare: compare, drawableSize: expectedSize, hdr10: wantsHDR10,
            pqOutput: drawableContainer.pqActive, linearEDR: drawableContainer.linearEDR,
            referencePQ: drawableContainer.referencePQ)
        if skipsRedundantRedraw, !frame.presentation.needsSubmission, lastRenderedState == expectedRenderState,
            !PreviewLayerContainerState.needsLayerUpdate(from: drawableContainer, to: desiredContainer)
        {
            logCB("skipRedundant")
            mailbox.releaseGPU()
            return
        }
        let drawable = displayUpdate.drawable
        let texture = drawable.texture
        let actualSize = VideoSize(width: texture.width, height: texture.height)
        guard actualSize.width > 0, actualSize.height > 0 else {
            mailbox.releaseGPU()
            return
        }
        // Match the actual allocated drawable pixel format so pre-transition .rgba16Float or UNORM drawables
        // are always encoded in their exact backing color space without clipping or washed-out gamma.
        let effectiveLinearEDR = texture.pixelFormat == .rgba16Float
        let effectivePQ = effectiveLinearEDR ? false : drawableContainer.pqActive
        let actualRenderState = RenderedPresentationState(
            frameID: frame.id, compare: compare, drawableSize: actualSize, hdr10: wantsHDR10,
            pqOutput: effectivePQ, linearEDR: effectiveLinearEDR, referencePQ: drawableContainer.referencePQ)
        let encodingStarted = mediaHostTime()
        guard let command = queue.makeCommandBuffer() else {
            mailbox.releaseGPU()
            return
        }
        do {
            imageRenderer.hdr10ReferencePQOverride = drawableContainer.referencePQ
            let fallbacksBefore = imageRenderer.deferredHybridFallbacks
            var enhanceParams = EnhanceStore.current
            // The stabilizer only matters while frame generation is mixing real and generated frames.
            if frame.generated { lastGeneratedFrameAt = mediaHostTime() }
            if mediaHostTime() - lastGeneratedFrameAt > 0.5 { enhanceParams.fgStabilize = 0 }
            let sdrBoostActive = drawableContainer.sdrBoost && effectiveLinearEDR && !wantsHDR10
            let neuralSize = enhancePass?.neuralSourceSize(for: frame, params: enhanceParams)
            let needsEnhance = sdrBoostActive || neuralSize != nil || !enhanceParams.isPassIdentity
            let enhanceTarget: (any MTLTexture)? =
                needsEnhance ? enhancePass?.intermediateTexture(matching: texture, size: neuralSize) : nil
            let rendersSDRIntoTarget = enhanceTarget != nil && sdrBoostActive
            let reused = try imageRenderer.encode(
                frame, compare: compare, pqOutput: rendersSDRIntoTarget ? false : effectivePQ,
                linearEDROutput: rendersSDRIntoTarget ? false : effectiveLinearEDR,
                to: enhanceTarget ?? texture, command: command)
            if let enhanceTarget, let enhancePass {
                let containerMode = rendersSDRIntoTarget ? 3 : (effectiveLinearEDR ? 2 : (effectivePQ ? 1 : 0))
                enhancePass.encode(
                    source: enhanceTarget, destination: texture, containerMode: containerMode,
                    params: enhanceParams, neural: neuralSize != nil, headroom: Float(displayEDRHeadroom),
                    generated: frame.generated, command: command)
            }
            let fallbackDelta = imageRenderer.deferredHybridFallbacks - fallbacksBefore
            if fallbackDelta > 0 {
                mailbox.mutate(frame.generation) { $0.deferredHybridFallbacks += fallbackDelta }
            }
            let mailbox = mailbox
            let submittedAt = mediaHostTime()
            guard
                let submission = mailbox.preparePreviewSubmission(
                    frame, at: submittedAt, encodingStarted: encodingStarted, reused: reused)
            else {
                // Core Image attaches completion work to the command buffer; commit without presenting so it drains.
                command.addCompletedHandler { _ in
                    withExtendedLifetime(frame) {}
                    mailbox.releaseGPU()
                }
                command.commit()
                return
            }
            let attempt = submission.attempt
            if let attempt {
                let frameMetadata = frame.metadata
                drawable.addPresentedHandler { presented in
                    mailbox.recordPresentation(
                        frameMetadata, at: presented.presentedTime, submittedAt: submittedAt, attempt: attempt,
                        drawable: actualSize, target: targetTime, targetPresentation: targetTime)
                }
            }
            let latestGPUExecution = self.latestGPUExecution
            let completedFrameID = frame.id
            command.addCompletedHandler { completed in
                withExtendedLifetime(frame) {}
                let gpuDuration =
                    completed.gpuEndTime > completed.gpuStartTime
                    ? completed.gpuEndTime - completed.gpuStartTime : 0
                if gpuDuration > 0 {
                    latestGPUExecution.record(gpuDuration)
                }
                mailbox.completeGPU(
                    generation: frame.generation, submittedAt: submittedAt, completedAt: mediaHostTime(),
                    gpuDuration: gpuDuration, error: completed.error, frameID: completedFrameID)
            }
            // Schedule presentation through the command buffer so WindowServer never races ahead of GPU scheduling.
            command.present(drawable)
            command.commit()
            imageRenderer.flushTextureCacheIfDue()
            lastRenderedState = actualRenderState
            logCB(
                "commit",
                extra: String(
                    format: "wait=%.2f enc=%.2f sz=%dx%d gen=%@",
                    (callbackTime - started) * 1000, (mediaHostTime() - callbackTime) * 1000,
                    actualSize.width, actualSize.height, frame.generated ? "1" : "0"))
            if lateSelection {
                selectionBudget.recordEncoding(seconds: mediaHostTime() - callbackTime)
            }
        } catch is DeferredHybridUnavailableError {
            lastRenderedState = nil
            mailbox.mutate(frame.generation) {
                $0.deferredHybridFallbackFailures += 1
                $0.unpresented += 1
            }
            mailbox.releaseGPU()
        } catch {
            let mailbox = mailbox
            lastRenderedState = nil
            imageRenderer.reset()
            if command.status == .notEnqueued {
                command.addCompletedHandler { _ in
                    withExtendedLifetime(frame) {}
                    mailbox.releaseGPU()
                }
                command.commit()
            } else {
                mailbox.releaseGPU()
            }
            mailbox.mutate(frame.generation) { $0.error = AppText(error: error) }
        }
    }
}

// MARK: - PlayGlide Plus: picture enhancement (sharpening, anti-aliasing, color space, color grading)

enum EnhanceLevels: Int, Codable, Sendable, CaseIterable {
    case auto = 0
    case expand = 1
    case compress = 2
}

enum EnhanceColorSpace: Int, Codable, Sendable, CaseIterable {
    case standard = 0
    case displayP3 = 1
    case adobeRGB = 2
    case vivid = 3
}

enum EnhanceUpscaler: Int, Codable, Sendable, CaseIterable {
    case system = 0
    case fsrcnnx8 = 1
    case fsrcnnx16 = 2

    var downloadURL: URL? {
        switch self {
        case .system: return nil
        case .fsrcnnx8:
            return URL(string: "https://github.com/igv/FSRCNN-TensorFlow/releases/download/1.1/FSRCNNX_x2_8-0-4-1.glsl")
        case .fsrcnnx16:
            return URL(string: "https://github.com/igv/FSRCNN-TensorFlow/releases/download/1.1/FSRCNNX_x2_16-0-4-1.glsl")
        }
    }
}

struct EnhanceParams: Codable, Sendable, Equatable {
    var sharpen: Double = 0.5
    var antiAlias: Double = 0.2
    var exposure: Double = 0
    var brightness: Double = 0
    var contrast: Double = 1
    var gamma: Double = 1
    var saturation: Double = 1
    var vibrance: Double = 0
    var temperature: Double = 0
    var tint: Double = 0
    var shadows: Double = 0
    var highlights: Double = 0
    var levels: EnhanceLevels = .auto
    var colorSpace: EnhanceColorSpace = .displayP3
    var enabled: Bool = true
    var upscaler: EnhanceUpscaler = .system
    var deband: Double = 0
    var hdrBoost: Double = 0
    /// Lumora: evens out real vs generated frames so frame generation does not shimmer (0 = off, 1 = max).
    var fgStabilize: Double = 0.5

    /// Sharpening multiplier for interpolated frames (VT midpoints are softer and noisier than real frames).
    var generatedSharpenScale: Double { enabled ? max(0, 1 - fgStabilize) : 1 }

    /// Super Sampling presets (sharpen, antiAlias): Off, Low, Medium, High, Ultra.
    /// Sharpen 0.5 equals the strongest setting of the first build; 1.0 is twice as strong.
    static let superSamplingPresets: [(Double, Double)] = [(0, 0), (0.2, 0.15), (0.35, 0.2), (0.5, 0.2), (0.75, 0.3)]

    /// True when the extra shader pass would change nothing, so it can be skipped entirely.
    var isPassIdentity: Bool {
        !enabled
            || (sharpen < 0.001 && antiAlias < 0.001 && abs(exposure) < 0.001 && abs(brightness) < 0.001
                && abs(contrast - 1) < 0.001 && abs(gamma - 1) < 0.001 && abs(saturation - 1) < 0.001
                && abs(vibrance) < 0.001 && abs(temperature) < 0.001 && abs(tint) < 0.001
                && abs(shadows) < 0.001 && abs(highlights) < 0.001 && levels == .auto && colorSpace != .vivid
                && deband < 0.001 && fgStabilize < 0.001)
    }

    var wantsSDRBoost: Bool { enabled && hdrBoost > 0.001 }

    var resolvedColorSpace: CGColorSpace {
        guard enabled else { return CGColorSpace(name: CGColorSpace.sRGB)! }
        switch colorSpace {
        case .standard: return CGColorSpace(name: CGColorSpace.sRGB)!
        case .displayP3, .vivid: return CGColorSpace(name: CGColorSpace.displayP3)!
        case .adobeRGB: return CGColorSpace(name: CGColorSpace.adobeRGB1998)!
        }
    }

    /// Extended-range linear variant used by the SDR -> HDR brightness expansion (1.0 = SDR white).
    var resolvedExtendedLinearColorSpace: CGColorSpace {
        switch colorSpace {
        case .standard: return CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        case .displayP3, .vivid, .adobeRGB: return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        }
    }
}

extension EnhanceParams {
    /// Tolerant decoding: settings saved by older builds keep working when new fields are added.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EnhanceParams()
        self = d
        sharpen = (try? c.decodeIfPresent(Double.self, forKey: .sharpen)) ?? d.sharpen
        antiAlias = (try? c.decodeIfPresent(Double.self, forKey: .antiAlias)) ?? d.antiAlias
        exposure = (try? c.decodeIfPresent(Double.self, forKey: .exposure)) ?? d.exposure
        brightness = (try? c.decodeIfPresent(Double.self, forKey: .brightness)) ?? d.brightness
        contrast = (try? c.decodeIfPresent(Double.self, forKey: .contrast)) ?? d.contrast
        gamma = (try? c.decodeIfPresent(Double.self, forKey: .gamma)) ?? d.gamma
        saturation = (try? c.decodeIfPresent(Double.self, forKey: .saturation)) ?? d.saturation
        vibrance = (try? c.decodeIfPresent(Double.self, forKey: .vibrance)) ?? d.vibrance
        temperature = (try? c.decodeIfPresent(Double.self, forKey: .temperature)) ?? d.temperature
        tint = (try? c.decodeIfPresent(Double.self, forKey: .tint)) ?? d.tint
        shadows = (try? c.decodeIfPresent(Double.self, forKey: .shadows)) ?? d.shadows
        highlights = (try? c.decodeIfPresent(Double.self, forKey: .highlights)) ?? d.highlights
        levels = (try? c.decodeIfPresent(EnhanceLevels.self, forKey: .levels)) ?? d.levels
        colorSpace = (try? c.decodeIfPresent(EnhanceColorSpace.self, forKey: .colorSpace)) ?? d.colorSpace
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled
        upscaler = (try? c.decodeIfPresent(EnhanceUpscaler.self, forKey: .upscaler)) ?? d.upscaler
        deband = (try? c.decodeIfPresent(Double.self, forKey: .deband)) ?? d.deband
        hdrBoost = (try? c.decodeIfPresent(Double.self, forKey: .hdrBoost)) ?? d.hdrBoost
        fgStabilize = (try? c.decodeIfPresent(Double.self, forKey: .fgStabilize)) ?? d.fgStabilize
    }
}

enum EnhanceStore {
    static let defaultsKey = "Lumora.enhance.v3"
    static let colorSpaceChanged = Notification.Name("PlayGlidePlusEnhanceColorSpaceChanged")
    private static let state = Mutex<EnhanceParams>(loadFromDefaults())

    static func loadFromDefaults() -> EnhanceParams {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
            var decoded = try? JSONDecoder().decode(EnhanceParams.self, from: data)
        else { return EnhanceParams() }
        // Lumora: neural FSRCNNX upscaling and debanding were removed from the UI.
        decoded.upscaler = .system
        decoded.deband = 0
        return decoded
    }

    static var current: EnhanceParams { state.withLock { $0 } }

    static func update(_ params: EnhanceParams) {
        state.withLock { $0 = params }
        if let data = try? JSONEncoder().encode(params) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

@MainActor
@Observable
final class EnhanceModel {
    static let shared = EnhanceModel()

    private var storage: EnhanceParams

    var params: EnhanceParams {
        get { storage }
        set {
            let old = storage
            guard newValue != old else { return }
            storage = newValue
            EnhanceStore.update(newValue)
            if newValue.colorSpace != old.colorSpace || newValue.enabled != old.enabled {
                NotificationCenter.default.post(name: EnhanceStore.colorSpaceChanged, object: nil)
            }
            if newValue.enabled, newValue.upscaler != .system {
                NeuralModelStore.shared.request(newValue.upscaler)
            }
        }
    }

    private init() {
        storage = EnhanceStore.current
        if storage.enabled, storage.upscaler != .system {
            NeuralModelStore.shared.request(storage.upscaler)
        }
    }

    func reset() {
        params = EnhanceParams()
    }

    func applySuperSamplingPreset(_ level: Int) {
        let presets = EnhanceParams.superSamplingPresets
        let preset = presets[max(0, min(presets.count - 1, level))]
        params.sharpen = preset.0
        params.antiAlias = preset.1
    }
}

// MARK: - Neural upscaling (FSRCNNX mpv user shaders, converted to Metal at runtime)

struct NeuralError: Error, CustomStringConvertible {
    let description: String
}

struct NeuralPassSpec: Sendable {
    let function: String
    let binds: [String]
    let save: String
    let isAggregation: Bool
}

/// Converts igv's FSRCNNX mpv GLSL hook shaders into Metal compute kernels.
enum NeuralShaderConverter {
    static func convert(_ glsl: String) throws -> (source: String, passes: [NeuralPassSpec]) {
        var specs: [NeuralPassSpec] = []
        var kernels = ""
        let chunks = glsl.components(separatedBy: "//!HOOK").dropFirst()
        guard !chunks.isEmpty else { throw NeuralError(description: "в файле модели нет проходов") }
        let floatRegex = try NSRegularExpression(pattern: "(?<![\\w.])(\\d+\\.\\d+)(?![\\w.])")
        let returnRegex = try NSRegularExpression(pattern: "return\\s+([^;]+);")
        let typeRenames: [(NSRegularExpression, String)] = [
            (try NSRegularExpression(pattern: "\\bivec2\\b"), "int2"),
            (try NSRegularExpression(pattern: "\\bvec4\\b"), "float4"),
            (try NSRegularExpression(pattern: "\\bvec2\\b"), "float2"),
            (try NSRegularExpression(pattern: "\\bmat4\\b"), "float4x4"),
        ]
        for (index, chunk) in chunks.enumerated() {
            var binds: [String] = []
            var save = ""
            var aggregation = false
            var bodyLines: [String] = []
            var inBody = false
            for line in chunk.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if inBody {
                    bodyLines.append(line)
                } else if trimmed.hasPrefix("//!BIND ") {
                    binds.append(String(trimmed.dropFirst(8)).trimmingCharacters(in: .whitespaces))
                } else if trimmed.hasPrefix("//!SAVE ") {
                    save = String(trimmed.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                } else if trimmed.hasPrefix("//!WIDTH") {
                    aggregation = true
                } else if trimmed.hasPrefix("vec4 hook()") {
                    inBody = true
                }
            }
            guard inBody, let firstBind = binds.first else {
                throw NeuralError(description: "не удалось разобрать проход \(index)")
            }
            let function = "nn_pass_\(index)"
            if aggregation {
                kernels += """

                    kernel void \(function)(
                        texture2d<half, access::read> \(firstBind) [[texture(0)]],
                        texture2d<half, access::write> OUTPUT [[texture(1)]],
                        uint2 gid [[thread_position_in_grid]])
                    {
                        if (gid.x >= OUTPUT.get_width() || gid.y >= OUTPUT.get_height()) return;
                        uint2 s = min(gid / 2u, uint2(\(firstBind).get_width() - 1u, \(firstBind).get_height() - 1u));
                        uint2 idx = gid % 2u;
                        half4 r = \(firstBind).read(s);
                        half v = r[idx.x * 2u + idx.y];
                        OUTPUT.write(half4(v, v, v, 1.0h), gid);
                    }

                    """
                specs.append(NeuralPassSpec(function: function, binds: [firstBind], save: "", isAggregation: true))
                continue
            }
            guard !save.isEmpty else { throw NeuralError(description: "проход \(index) без SAVE") }
            var body = bodyLines.joined(separator: "\n")
            body = floatRegex.stringByReplacingMatches(
                in: body, range: NSRange(body.startIndex..., in: body), withTemplate: "$1f")
            body = body.replacingOccurrences(of: "mat4x4(", with: "nn_m4(").replacingOccurrences(of: "mat4(", with: "nn_m4(")
            for (pattern, replacement) in typeRenames {
                body = pattern.stringByReplacingMatches(
                    in: body, range: NSRange(body.startIndex..., in: body), withTemplate: replacement)
            }
            body = body.replacingOccurrences(of: "_texOff(0)", with: "_texOff(float2(0.0f))")
            body = returnRegex.stringByReplacingMatches(
                in: body, range: NSRange(body.startIndex..., in: body),
                withTemplate: "{ OUTPUT.write(half4($1), gid); return; }")
            var header = "\nkernel void \(function)(\n"
            for (slot, name) in binds.enumerated() {
                header += "    texture2d<half, access::read> \(name) [[texture(\(slot))]],\n"
            }
            header += "    texture2d<half, access::write> OUTPUT [[texture(\(binds.count))]],\n"
            header += "    uint2 gid [[thread_position_in_grid]])\n{\n"
            header += "    if (gid.x >= OUTPUT.get_width() || gid.y >= OUTPUT.get_height()) return;\n"
            header += "    int2 nnMax = int2(int(OUTPUT.get_width()) - 1, int(OUTPUT.get_height()) - 1);\n"
            var undefs = ""
            for name in binds {
                let read = "\(name).read(uint2(clamp(int2(gid) + int2(o), int2(0), nnMax)))"
                if name == "LUMA" {
                    header += "#define \(name)_texOff(o) float(\(read).x)\n"
                } else {
                    header += "#define \(name)_texOff(o) float4(\(read))\n"
                }
                undefs += "#undef \(name)_texOff\n"
            }
            kernels += header + body + "\n" + undefs + "}\n"
            specs.append(NeuralPassSpec(function: function, binds: binds, save: save, isAggregation: false))
        }
        guard specs.last?.isAggregation == true else {
            throw NeuralError(description: "в модели нет финального прохода")
        }
        let prelude = """
            #include <metal_stdlib>
            using namespace metal;
            static inline float4x4 nn_m4(
                float a0, float a1, float a2, float a3, float a4, float a5, float a6, float a7,
                float a8, float a9, float a10, float a11, float a12, float a13, float a14, float a15) {
                return float4x4(float4(a0, a1, a2, a3), float4(a4, a5, a6, a7),
                                float4(a8, a9, a10, a11), float4(a12, a13, a14, a15));
            }

            """
        return (prelude + kernels, specs)
    }
}

/// Downloads (once), converts and compiles the selected neural upscaler off the render thread.
final class NeuralModelStore: @unchecked Sendable {
    static let shared = NeuralModelStore()

    private enum LoadState {
        case downloading
        case compiling
        case ready
        case failed(String)
    }

    private let lock = NSLock()
    private var states: [Int: LoadState] = [:]
    private var libraries: [Int: any MTLLibrary] = [:]
    private var specs: [Int: [NeuralPassSpec]] = [:]
    private let device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()

    func statusText(for model: EnhanceUpscaler) -> String {
        guard model != .system else { return "" }
        lock.lock()
        defer { lock.unlock() }
        switch states[model.rawValue] {
        case .none: return "Модель ещё не загружена"
        case .downloading?: return "Скачиваю модель…"
        case .compiling?: return "Готовлю модель для видеокарты…"
        case .ready?: return "Нейросеть активна"
        case .failed(let message)?: return "Ошибка: \(message)"
        }
    }

    func compiled(_ model: EnhanceUpscaler) -> (library: any MTLLibrary, passes: [NeuralPassSpec])? {
        lock.lock()
        defer { lock.unlock() }
        guard let library = libraries[model.rawValue], let passes = specs[model.rawValue] else { return nil }
        return (library, passes)
    }

    func request(_ model: EnhanceUpscaler) {
        guard let url = model.downloadURL else { return }
        lock.lock()
        let alreadyStarted = states[model.rawValue] != nil
        if !alreadyStarted { states[model.rawValue] = .downloading }
        lock.unlock()
        guard !alreadyStarted else { return }
        let cacheURL = Self.cacheURL(for: model)
        if let cached = try? String(contentsOf: cacheURL, encoding: .utf8), cached.contains("//!HOOK") {
            compile(model, cached)
            return
        }
        let task = URLSession.shared.dataTask(with: url) { [self] data, _, error in
            guard let data, let text = String(data: data, encoding: .utf8), text.contains("//!HOOK") else {
                setState(model, .failed(error?.localizedDescription ?? "не удалось скачать модель"))
                return
            }
            try? FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL)
            compile(model, text)
        }
        task.resume()
    }

    private static func cacheURL(for model: EnhanceUpscaler) -> URL {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Lumora", isDirectory: true)
            .appendingPathComponent("fsrcnnx-\(model.rawValue).glsl")
    }

    private func setState(_ model: EnhanceUpscaler, _ state: LoadState) {
        lock.lock()
        states[model.rawValue] = state
        lock.unlock()
    }

    private func compile(_ model: EnhanceUpscaler, _ text: String) {
        setState(model, .compiling)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let converted = try NeuralShaderConverter.convert(text)
                guard let device else { throw NeuralError(description: "нет Metal-устройства") }
                let library = try device.makeLibrary(source: converted.source, options: nil)
                lock.lock()
                libraries[model.rawValue] = library
                specs[model.rawValue] = converted.passes
                states[model.rawValue] = .ready
                lock.unlock()
            } catch {
                print("Lumora: neural model failed: \(error)")
                setState(model, .failed(String(describing: error).prefix(160).description))
            }
        }
    }
}

private struct EnhanceUniforms {
    var a: SIMD4<Float>  // sharpen, antiAlias, containerMode, bt2020 luma
    var b: SIMD4<Float>  // exposure EV, brightness, contrast, gamma
    var c: SIMD4<Float>  // saturation, vibrance, temperature, tint
    var d: SIMD4<Float>  // shadows, highlights, levels, vivid
    var e: SIMD4<Float>  // output texel in source uv (x, y), fit origin (x, y) in destination pixels
    var f: SIMD4<Float>  // fit size (w, h), neural (0/1), deband
    var g: SIMD4<Float>  // hdr boost, display EDR headroom, 0, 0
}

/// Full-screen post pass: optional neural luma upscale, debanding, FXAA-style edge anti-aliasing,
/// contrast-adaptive sharpening, color grading and SDR -> HDR brightness expansion, executed on the
/// finished preview image right before presentation.
final class EnhancePass {
    private let device: any MTLDevice
    private var library: (any MTLLibrary)?
    private var failed = false
    private var pipelines: [UInt: any MTLRenderPipelineState] = [:]
    private var lumaPipeline: (any MTLComputePipelineState)?
    private var intermediate: (any MTLTexture)?
    private var sourceIntermediate: (any MTLTexture)?

    private var neuralModel: EnhanceUpscaler = .system
    private var neuralPipelines: [String: any MTLComputePipelineState] = [:]
    private var neuralPasses: [NeuralPassSpec] = []
    private var neuralTextures: [String: any MTLTexture] = [:]
    private var neuralSize = VideoSize(width: 0, height: 0)
    private var neuralFailed: Set<Int> = []

    init(device: any MTLDevice) {
        self.device = device
    }

    private func ensureLibrary() -> (any MTLLibrary)? {
        if let library { return library }
        guard !failed else { return nil }
        do {
            library = try device.makeLibrary(source: EnhancePass.shaderSource, options: nil)
        } catch {
            print("Lumora: enhance library failed: \(error)")
            failed = true
        }
        return library
    }

    /// Returns a scratch texture the regular renderer can draw into, or nil when the pass is unavailable.
    /// With `size` (neural mode) the scratch texture has the capture resolution instead of the drawable's.
    func intermediateTexture(matching target: any MTLTexture, size: VideoSize? = nil) -> (any MTLTexture)? {
        guard !failed, pipeline(for: target.pixelFormat) != nil else { return nil }
        let width = size?.width ?? target.width
        let height = size?.height ?? target.height
        let cached = size == nil ? intermediate : sourceIntermediate
        if let existing = cached, existing.width == width, existing.height == height,
            existing.pixelFormat == target.pixelFormat
        {
            return existing
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: target.pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let texture = device.makeTexture(descriptor: descriptor)
        if size == nil { intermediate = texture } else { sourceIntermediate = texture }
        return texture
    }

    /// Capture-resolution size to render at when the neural upscaler can run for this frame, else nil.
    func neuralSourceSize(for frame: PresentationFrame, params: EnhanceParams) -> VideoSize? {
        guard params.enabled, params.upscaler != .system, !frame.spatial,
            !neuralFailed.contains(params.upscaler.rawValue)
        else { return nil }
        let size = frame.video.size
        guard size.width >= 64, size.height >= 64, size.height <= 1600 else { return nil }
        guard prepareNeural(params.upscaler) else { return nil }
        return size
    }

    private func prepareNeural(_ model: EnhanceUpscaler) -> Bool {
        if neuralModel == model, !neuralPipelines.isEmpty { return true }
        NeuralModelStore.shared.request(model)
        guard let compiled = NeuralModelStore.shared.compiled(model) else { return false }
        do {
            var built: [String: any MTLComputePipelineState] = [:]
            for pass in compiled.passes {
                guard let function = compiled.library.makeFunction(name: pass.function) else {
                    throw NeuralError(description: "нет функции \(pass.function)")
                }
                built[pass.function] = try device.makeComputePipelineState(function: function)
            }
            if lumaPipeline == nil, let library = ensureLibrary(),
                let function = library.makeFunction(name: "plusExtractLuma")
            {
                lumaPipeline = try device.makeComputePipelineState(function: function)
            }
            guard lumaPipeline != nil else { throw NeuralError(description: "нет luma-пайплайна") }
            neuralPipelines = built
            neuralPasses = compiled.passes
            neuralModel = model
            neuralTextures = [:]
            neuralSize = VideoSize(width: 0, height: 0)
            return true
        } catch {
            print("Lumora: neural pipelines failed: \(error)")
            neuralFailed.insert(model.rawValue)
            return false
        }
    }

    private func neuralTexture(_ name: String, width: Int, height: Int, format: MTLPixelFormat) -> (any MTLTexture)? {
        if let existing = neuralTextures[name] { return existing }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let texture = device.makeTexture(descriptor: descriptor)
        neuralTextures[name] = texture
        return texture
    }

    /// Runs the FSRCNNX network on the capture-resolution image and returns a 2x luma texture.
    private func encodeNeural(
        source: any MTLTexture, containerMode: Int, bt2020: Bool, command: any MTLCommandBuffer
    ) -> (any MTLTexture)? {
        guard let lumaPipeline, !neuralPasses.isEmpty else { return nil }
        let width = source.width
        let height = source.height
        if neuralSize.width != width || neuralSize.height != height {
            neuralTextures = [:]
            neuralSize = VideoSize(width: width, height: height)
        }
        guard let luma = neuralTexture("LUMA", width: width, height: height, format: .r16Float),
            let output = neuralTexture("OUTPUT@2x", width: width * 2, height: height * 2, format: .r16Float),
            let encoder = command.makeComputeCommandEncoder()
        else { return nil }
        let group = MTLSize(width: 16, height: 16, depth: 1)
        var lumaParams = SIMD4<Float>(Float(containerMode), bt2020 ? 1 : 0, 0, 0)
        encoder.setComputePipelineState(lumaPipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(luma, index: 1)
        encoder.setBytes(&lumaParams, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: group)
        for pass in neuralPasses {
            guard let state = neuralPipelines[pass.function] else {
                encoder.endEncoding()
                return nil
            }
            encoder.setComputePipelineState(state)
            for (slot, name) in pass.binds.enumerated() {
                let texture: (any MTLTexture)? =
                    name == "LUMA" ? luma : neuralTexture(name, width: width, height: height, format: .rgba16Float)
                encoder.setTexture(texture, index: slot)
            }
            let target: (any MTLTexture)?
            if pass.isAggregation {
                target = output
            } else {
                target = neuralTexture(pass.save, width: width, height: height, format: .rgba16Float)
            }
            guard let target else {
                encoder.endEncoding()
                return nil
            }
            encoder.setTexture(target, index: pass.binds.count)
            encoder.dispatchThreads(
                MTLSize(width: target.width, height: target.height, depth: 1), threadsPerThreadgroup: group)
        }
        encoder.endEncoding()
        return output
    }

    private func pipeline(for format: MTLPixelFormat) -> (any MTLRenderPipelineState)? {
        if let cached = pipelines[format.rawValue] { return cached }
        guard let library = ensureLibrary() else { return nil }
        do {
            guard let vertex = library.makeFunction(name: "plusEnhanceVertex"),
                let fragment = library.makeFunction(name: "plusEnhanceFragment")
            else {
                failed = true
                return nil
            }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = format
            let state = try device.makeRenderPipelineState(descriptor: descriptor)
            pipelines[format.rawValue] = state
            return state
        } catch {
            print("Lumora: enhance pipeline failed: \(error)")
            failed = true
            return nil
        }
    }

    /// Encodes source -> destination. containerMode: 0 = SDR gamma-encoded, 1 = BT.2020 PQ, 2 = linear EDR,
    /// 3 = SDR source expanded into an extended-range linear (EDR) drawable.
    @discardableResult
    func encode(
        source: any MTLTexture, destination: any MTLTexture, containerMode: Int, params: EnhanceParams,
        neural: Bool, headroom: Float, generated: Bool = false, command: any MTLCommandBuffer
    ) -> Bool {
        guard let state = pipeline(for: destination.pixelFormat) else { return false }
        let bt2020 = containerMode == 1 || containerMode == 2
        let upscaledLuma = neural
            ? encodeNeural(source: source, containerMode: containerMode, bt2020: bt2020, command: command) : nil
        let destW = Float(destination.width)
        let destH = Float(destination.height)
        var fitX: Float = 0
        var fitY: Float = 0
        var fitW = destW
        var fitH = destH
        if source.width != destination.width || source.height != destination.height {
            let scale = min(destW / Float(max(1, source.width)), destH / Float(max(1, source.height)))
            fitW = (Float(source.width) * scale).rounded()
            fitH = (Float(source.height) * scale).rounded()
            fitX = ((destW - fitW) * 0.5).rounded(.down)
            fitY = ((destH - fitH) * 0.5).rounded(.down)
        }
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = destination
        descriptor.colorAttachments[0].loadAction = .dontCare
        descriptor.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return false }
        var uniforms = EnhanceUniforms(
            a: SIMD4(Float(params.sharpen), Float(params.antiAlias), Float(containerMode), bt2020 ? 1 : 0),
            b: SIMD4(Float(params.exposure), Float(params.brightness), Float(params.contrast), Float(params.gamma)),
            c: SIMD4(Float(params.saturation), Float(params.vibrance), Float(params.temperature), Float(params.tint)),
            d: SIMD4(
                Float(params.shadows), Float(params.highlights), Float(params.levels.rawValue),
                params.colorSpace == .vivid ? 1 : 0),
            e: SIMD4(1 / max(1, fitW), 1 / max(1, fitH), fitX, fitY),
            f: SIMD4(fitW, fitH, upscaledLuma == nil ? 0 : 1, params.enabled ? Float(params.deband) : 0),
            g: SIMD4(
                params.wantsSDRBoost ? Float(params.hdrBoost) : 0, max(1, headroom),
                params.enabled ? Float(params.fgStabilize) : 0, generated ? 1 : 0))
        encoder.setRenderPipelineState(state)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentTexture(upscaledLuma ?? source, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<EnhanceUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    static let shaderSource = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct EnhanceUniforms {
        float4 a;
        float4 b;
        float4 c;
        float4 d;
        float4 e;
        float4 f;
        float4 g;
    };
    struct EnhanceVertexOut {
        float4 position [[position]];
        float2 uv;
    };
    constexpr sampler enhanceSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    vertex EnhanceVertexOut plusEnhanceVertex(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        EnhanceVertexOut out;
        out.position = float4(p * float2(2.0f, -2.0f) + float2(-1.0f, 1.0f), 0.0f, 1.0f);
        out.uv = p;
        return out;
    }

    static inline float3 srgbEOTF(float3 v) {
        float3 a = abs(v);
        float3 lo = a / 12.92f;
        float3 hi = powr((a + 0.055f) / 1.055f, float3(2.4f));
        return sign(v) * select(hi, lo, a <= 0.04045f);
    }
    static inline float3 srgbOETF(float3 l) {
        float3 a = abs(l);
        float3 lo = a * 12.92f;
        float3 hi = 1.055f * powr(a, float3(1.0f / 2.4f)) - 0.055f;
        return sign(l) * select(hi, lo, a <= 0.0031308f);
    }
    static inline float3 pqToLinear100(float3 v) {
        const float m1 = 0.1593017578125f, m2 = 78.84375f, c1 = 0.8359375f, c2 = 18.8515625f, c3 = 18.6875f;
        float3 p = powr(clamp(v, 0.0f, 1.0f), float3(1.0f / m2));
        float3 num = max(p - c1, 0.0f);
        float3 den = max(c2 - c3 * p, 1e-6f);
        return powr(num / den, float3(1.0f / m1)) * 100.0f;
    }
    static inline float3 linear100ToPQ(float3 l) {
        const float m1 = 0.1593017578125f, m2 = 78.84375f, c1 = 0.8359375f, c2 = 18.8515625f, c3 = 18.6875f;
        float3 y = clamp(l * 0.01f, 0.0f, 1.0f);
        float3 ym1 = powr(y, float3(m1));
        return powr((c1 + c2 * ym1) / (1.0f + c3 * ym1), float3(m2));
    }
    // Container value -> perceptual (sRGB-like) display value, 1.0 = SDR white.
    static inline float3 toDisplay(float3 v, int mode) {
        if (mode == 1) return srgbOETF(pqToLinear100(v));
        if (mode == 2) return srgbOETF(max(v, 0.0f));
        return v;
    }
    static inline float3 fromDisplay(float3 d, int mode) {
        if (mode == 1) return linear100ToPQ(max(srgbEOTF(d), 0.0f));
        if (mode == 2) return max(srgbEOTF(d), 0.0f);
        return saturate(d);
    }
    static inline float lumaOf(float3 c, bool bt2020) {
        return bt2020 ? dot(c, float3(0.2627f, 0.6780f, 0.0593f)) : dot(c, float3(0.2126f, 0.7152f, 0.0722f));
    }
    static inline float hash12(float2 p) {
        return fract(52.9829189f * fract(dot(p, float2(0.06711056f, 0.00583715f))));
    }

    kernel void plusExtractLuma(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<half, access::write> dst [[texture(1)]],
        constant float4 &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        int mode = int(p.x + 0.5f);
        float3 c = toDisplay(src.read(gid).rgb, mode);
        dst.write(half4(half(saturate(lumaOf(c, p.y > 0.5f)))), gid);
    }

    // Display-space color at a source uv; with neural mode the luma comes from the 2x network output.
    static inline float3 fetchC(
        texture2d<float, access::sample> src, texture2d<float, access::sample> y2x,
        float2 uv, int mode, bool neural, bool bt2020, float2 outTexel
    ) {
        float3 c = toDisplay(src.sample(enhanceSampler, uv).rgb, mode);
        if (neural) {
            float2 q = outTexel * 0.25f;
            float yn = 0.25f * (y2x.sample(enhanceSampler, uv + float2(-q.x, -q.y)).r
                              + y2x.sample(enhanceSampler, uv + float2(q.x, -q.y)).r
                              + y2x.sample(enhanceSampler, uv + float2(-q.x, q.y)).r
                              + y2x.sample(enhanceSampler, uv + float2(q.x, q.y)).r);
            c += float3(yn - lumaOf(c, bt2020));
        }
        return c;
    }

    fragment float4 plusEnhanceFragment(
        EnhanceVertexOut in [[stage_in]],
        texture2d<float, access::sample> src [[texture(0)]],
        texture2d<float, access::sample> y2x [[texture(1)]],
        constant EnhanceUniforms &u [[buffer(0)]]
    ) {
        int mode = int(u.a.z + 0.5f);
        bool bt2020 = u.a.w > 0.5f;
        bool neural = u.f.z > 0.5f;
        float2 texel = u.e.xy;
        float2 local = in.position.xy - u.e.zw;
        if (local.x < 0.0f || local.y < 0.0f || local.x >= u.f.x || local.y >= u.f.y) {
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        }
        float2 uv = (floor(local) + 0.5f) * texel;

        float3 cM = fetchC(src, y2x, uv, mode, neural, bt2020, texel);
        float3 cN = fetchC(src, y2x, uv + float2(0.0f, -texel.y), mode, neural, bt2020, texel);
        float3 cS = fetchC(src, y2x, uv + float2(0.0f, texel.y), mode, neural, bt2020, texel);
        float3 cE = fetchC(src, y2x, uv + float2(texel.x, 0.0f), mode, neural, bt2020, texel);
        float3 cW = fetchC(src, y2x, uv + float2(-texel.x, 0.0f), mode, neural, bt2020, texel);

        // ---- Debanding: smooth 8-bit gradient steps, keep real edges ----
        float deband = u.f.w;
        if (deband > 0.001f) {
            float h0 = hash12(in.position.xy);
            float h1 = hash12(in.position.xy + float2(17.0f, 31.0f));
            float ang = h0 * 6.2831853f;
            float rad = mix(3.0f, 14.0f, h1);
            float2 d1 = float2(cos(ang), sin(ang)) * rad * texel;
            float2 d2 = float2(-sin(ang), cos(ang)) * rad * texel;
            float3 s1 = fetchC(src, y2x, uv + d1, mode, neural, bt2020, texel);
            float3 s2 = fetchC(src, y2x, uv - d1, mode, neural, bt2020, texel);
            float3 s3 = fetchC(src, y2x, uv + d2, mode, neural, bt2020, texel);
            float3 s4 = fetchC(src, y2x, uv - d2, mode, neural, bt2020, texel);
            float3 avg = (s1 + s2 + s3 + s4) * 0.25f;
            float3 diff = max(max(abs(s1 - cM), abs(s2 - cM)), max(abs(s3 - cM), abs(s4 - cM)));
            float thr = mix(0.004f, 0.018f, deband);
            float t = saturate(1.0f - max(diff.x, max(diff.y, diff.z)) / thr);
            cM = mix(cM, avg, t);
            cM += float3((h0 - h1) * (1.0f / 255.0f) * deband);
        }
        float3 rgb = cM;

        // ---- Edge anti-aliasing (FXAA-style, luma-directed blur along detected edges) ----
        float aa = u.a.y;
        if (aa > 0.001f) {
            float3 cNW = fetchC(src, y2x, uv + float2(-texel.x, -texel.y), mode, neural, bt2020, texel);
            float3 cNE = fetchC(src, y2x, uv + float2(texel.x, -texel.y), mode, neural, bt2020, texel);
            float3 cSW = fetchC(src, y2x, uv + float2(-texel.x, texel.y), mode, neural, bt2020, texel);
            float3 cSE = fetchC(src, y2x, uv + float2(texel.x, texel.y), mode, neural, bt2020, texel);
            float lM = lumaOf(cM, bt2020);
            float lNW = lumaOf(cNW, bt2020), lNE = lumaOf(cNE, bt2020);
            float lSW = lumaOf(cSW, bt2020), lSE = lumaOf(cSE, bt2020);
            float lN = lumaOf(cN, bt2020), lS = lumaOf(cS, bt2020);
            float lE = lumaOf(cE, bt2020), lW = lumaOf(cW, bt2020);
            float lMin = min(lM, min(min(min(lNW, lNE), min(lSW, lSE)), min(min(lN, lS), min(lE, lW))));
            float lMax = max(lM, max(max(max(lNW, lNE), max(lSW, lSE)), max(max(lN, lS), max(lE, lW))));
            float range = lMax - lMin;
            if (range >= max(0.0312f, lMax * 0.125f)) {
                float2 dir;
                dir.x = -((lNW + lNE) - (lSW + lSE));
                dir.y = ((lNW + lSW) - (lNE + lSE));
                float dirReduce = max((lNW + lNE + lSW + lSE) * (0.25f * 0.125f), 1.0f / 128.0f);
                float rcpDirMin = 1.0f / (min(abs(dir.x), abs(dir.y)) + dirReduce);
                dir = clamp(dir * rcpDirMin, float2(-8.0f), float2(8.0f)) * texel;
                float3 rgbA = 0.5f * (fetchC(src, y2x, uv + dir * (1.0f / 3.0f - 0.5f), mode, neural, bt2020, texel)
                                    + fetchC(src, y2x, uv + dir * (2.0f / 3.0f - 0.5f), mode, neural, bt2020, texel));
                float3 rgbB = rgbA * 0.5f + 0.25f * (fetchC(src, y2x, uv - dir * 0.5f, mode, neural, bt2020, texel)
                                                   + fetchC(src, y2x, uv + dir * 0.5f, mode, neural, bt2020, texel));
                float lB = lumaOf(rgbB, bt2020);
                float3 fx = (lB < lMin || lB > lMax) ? rgbA : rgbB;
                float edgeW = saturate((range - 0.03f) * 6.0f);
                rgb = mix(cM, fx, aa * edgeW);
            }
        }

        // ---- Contrast-adaptive sharpening (AMD CAS style, ringing-clamped) ----
        // Slider 0..1: the first half is the CAS range (0.5 == CAS maximum), the second half adds an
        // extra detail boost on top, so 1.0 is roughly twice as strong as 0.5.
        float sharp = u.a.x;
        // ---- Lumora frame-generation stabilizer: make real and generated frames look alike ----
        float stab = u.g.z;
        if (stab > 0.001f) {
            if (u.g.w > 0.5f) {
                sharp *= (1.0f - stab);
            } else {
                float3 soft = (rgb * 4.0f + cN + cS + cE + cW) * 0.125f;
                rgb = mix(rgb, soft, stab * 0.55f);
                sharp *= (1.0f - stab * 0.5f);
            }
        }
        if (sharp > 0.001f) {
            float casAmount = saturate(sharp * 2.0f);
            float boost = saturate(sharp * 2.0f - 1.0f);
            float3 mn = min(rgb, min(min(cN, cS), min(cE, cW)));
            float3 mx = max(rgb, max(max(cN, cS), max(cE, cW)));
            float3 mnC = saturate(mn);
            float3 mxC = clamp(mx, 1e-4f, 1.0f);
            float3 amp = sqrt(saturate(min(mnC, 1.0f - mxC) / mxC));
            float peak = -1.0f / mix(8.0f, 4.2f, casAmount);
            float3 w = amp * peak;
            float3 sharpened = (rgb + w * (cN + cS + cE + cW)) / (1.0f + 4.0f * w);
            if (boost > 0.001f) {
                float3 avg = (cN + cS + cE + cW) * 0.25f;
                sharpened += (sharpened - avg) * (boost * 1.1f);
                float3 margin = (mx - mn) * (0.12f * boost);
                rgb = clamp(sharpened, mn - margin, mx + margin);
            } else {
                rgb = clamp(sharpened, mn, mx);
            }
        }

        // ---- Levels (limited/full range fix) ----
        int levels = int(u.d.z + 0.5f);
        if (levels == 1) {
            rgb = (rgb - 16.0f / 255.0f) * (255.0f / 219.0f);
        } else if (levels == 2) {
            rgb = rgb * (219.0f / 255.0f) + 16.0f / 255.0f;
        }

        // ---- Linear-light grading: exposure, white balance, saturation, vibrance ----
        float3 lin = srgbEOTF(rgb);
        lin *= exp2(u.b.x);
        float temp = u.c.z;
        float tint = u.c.w;
        if (abs(temp) > 0.0005f || abs(tint) > 0.0005f) {
            float yBefore = lumaOf(lin, bt2020);
            float3 wb = float3(1.0f + 0.14f * temp, 1.0f - 0.12f * tint, 1.0f - 0.14f * temp);
            lin *= wb;
            float yAfter = lumaOf(lin, bt2020);
            lin *= (yAfter > 1e-5f) ? (yBefore / yAfter) : 1.0f;
        }
        float sat = u.c.x * (u.d.w > 0.5f ? 1.15f : 1.0f);
        float vib = u.c.y + (u.d.w > 0.5f ? 0.15f : 0.0f);
        float y = lumaOf(lin, bt2020);
        float cMax = max(lin.r, max(lin.g, lin.b));
        float cMin = min(lin.r, min(lin.g, lin.b));
        float chroma = (cMax > 1e-5f) ? (cMax - cMin) / cMax : 0.0f;
        float vibFactor = 1.0f + vib * (1.0f - chroma);
        lin = y + (lin - y) * max(sat * vibFactor, 0.0f);
        rgb = srgbOETF(lin);

        // ---- Display-referred tone controls ----
        float l = clamp(lumaOf(rgb, bt2020), 0.0f, 1.0f);
        float shadowW = 1.0f - smoothstep(0.0f, 0.55f, l);
        float highW = smoothstep(0.45f, 1.0f, l);
        rgb += float3(u.d.x * 0.22f * shadowW + u.d.y * 0.22f * highW);
        rgb = (rgb - 0.5f) * u.b.z + 0.5f;
        rgb += float3(u.b.y * 0.35f);
        float g = max(u.b.w, 0.1f);
        rgb = sign(rgb) * powr(abs(rgb), float3(1.0f / g));

        // ---- SDR -> HDR brightness expansion into the display's EDR headroom ----
        if (mode == 3) {
            float3 sdr = saturate(rgb);
            float3 linOut = srgbEOTF(sdr);
            float hb = u.g.x;
            if (hb > 0.001f) {
                float peak = min(1.0f + 4.0f * hb, u.g.y);
                float lum = lumaOf(sdr, false);
                float t = saturate((lum - 0.62f) / 0.38f);
                float gain = mix(1.0f, peak, t * t);
                linOut *= gain;
            }
            return float4(linOut, 1.0f);
        }

        return float4(fromDisplay(rgb, mode), 1.0f);
    }
    """#
}
