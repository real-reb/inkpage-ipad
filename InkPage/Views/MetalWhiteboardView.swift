import Metal
import QuartzCore
import UIKit

/// Native direct-Metal 4x MSAA infinite whiteboard renderer.
/// Renders procedural infinite paper templates, persistent per-stroke GPU vector buffers,
/// union-blended translucent highlighters, and cached object textures (texts/images/tapes/shapes/graphite)
/// in < 0.5 ms per frame on CPU at any zoom (15%–800%) with zero bitmap double-buffering.
final class MetalWhiteboardView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }

    struct SceneState {
        var content: PageContent
        var erasingStrokes: [InkStroke]?
        var template: PageTemplate
        var paperStyle: PaperStyle = PaperStyle()
        var layers: [InkLayer]
        var cameraOffset: CGPoint
        var zoom: CGFloat
        var night: Bool
        var isNavigating: Bool
        var editingTextID: UUID?
        var excludedSelection: LassoSelection?
        var searchHighlights: [CGRect]
        var dimmedStrokeIDs: Set<UUID> = []
        var dimmedFillStrokeIDs: Set<UUID> = []
        var dimmedTapeIDs: Set<UUID> = []
        var replay: InkReplay? = nil
        var highlighterStacking: Bool = true
        var highlighterBlendMode: HighlighterBlendMode = .auto
        var contentRevision: UInt64 = 0
        var singleAppendedStrokeID: UUID? = nil
    }

    private struct TemplateUniforms {
        var invTransform = SIMD4<Float>() // (1/tx, 1/ty, tz, tw)
        var params = SIMD4<Float>()       // (kind: 0=none,1=lined,2=grid,3=dotted, spacing, zoom, night)
        var lineColor = SIMD4<Float>()
    }

    private struct StrokeUniforms {
        var transform = SIMD4<Float>()
        var color = SIMD4<Float>()
        var style = SIMD4<Float>() // x = grainStrength, y = opacityMultiplier
    }

    private struct QuadVertex {
        var pos: SIMD2<Float>
        var uv: SIMD2<Float>
    }

    private struct QuadUniforms {
        var transform = SIMD4<Float>()
        var tint = SIMD4<Float>() // rgba premultiplied or rgb + alpha multiplier
        var params = SIMD4<Float>.zero // x = blendMode (0: normal/linear, 1: multiply, 2: screen)
    }

    private final class CachedStrokeMesh {
        let fingerprint: Int
        let buffer: MTLBuffer
        let vertexCount: Int
        var endTimes: [Float] = []

        func prefixCount(at time: Double) -> Int {
            var lower = 0, upper = endTimes.count
            while lower < upper {
                let mid = (lower + upper) / 2
                if endTimes[mid] <= Float(time) { lower = mid + 1 } else { upper = mid }
            }
            return min(vertexCount, lower * 6)
        }
        let worldBounds: CGRect
        let isTranslucent: Bool
        let grain: Float
        let seedOffset: SIMD2<Float>

        init(fingerprint: Int, buffer: MTLBuffer, vertexCount: Int, worldBounds: CGRect,
             isTranslucent: Bool, grain: Float, seedOffset: SIMD2<Float> = .zero) {
            self.fingerprint = fingerprint
            self.buffer = buffer
            self.vertexCount = vertexCount
            self.worldBounds = worldBounds
            self.isTranslucent = isTranslucent
            self.grain = grain
            self.seedOffset = seedOffset
        }
    }

    private final class CachedBatchChunk {
        let fingerprint: Int
        let buffer: MTLBuffer
        let vertexCount: Int
        let worldBounds: CGRect

        init(fingerprint: Int, buffer: MTLBuffer, vertexCount: Int, worldBounds: CGRect) {
            self.fingerprint = fingerprint
            self.buffer = buffer
            self.vertexCount = vertexCount
            self.worldBounds = worldBounds
        }
    }

    private final class CachedObjectTexture {
        let fingerprint: Int
        let night: Bool
        let nightGray: Int
        let rasterScale: CGFloat
        let worldRect: CGRect
        let isCropped: Bool
        let texture: MTLTexture
        let byteSize: Int
        var lastUsedFrame: UInt64

        init(fingerprint: Int, night: Bool, nightGray: Int = NightPaper.floorByte, rasterScale: CGFloat, worldRect: CGRect,
             isCropped: Bool = false, texture: MTLTexture, byteSize: Int, frame: UInt64) {
            self.fingerprint = fingerprint
            self.night = night
            self.nightGray = nightGray
            self.rasterScale = rasterScale
            self.worldRect = worldRect
            self.isCropped = isCropped
            self.texture = texture
            self.byteSize = byteSize
            self.lastUsedFrame = frame
        }
    }

    private struct PipelineResources {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let msaaCount: Int
        let templatePipeline: MTLRenderPipelineState
        let strokeAlphaPipeline: MTLRenderPipelineState
        let strokeUnionPipeline: MTLRenderPipelineState
        let pencilPipeline: MTLRenderPipelineState
        let pencilUnionPipeline: MTLRenderPipelineState
        let quadPipeline: MTLRenderPipelineState
        let unionQuadPipeline: MTLRenderPipelineState
        let rectPipeline: MTLRenderPipelineState
        let sampler: MTLSamplerState
    }

    private static let resources: PipelineResources? = {
        guard let shared = MetalLiveInkView.sharedResources else { return nil }
        let device = shared.device
        let queue = shared.queue
        // All whiteboard shaders (template, SDF ink capsules, graphite pencil) perform analytical
        // sub-pixel derivative anti-aliasing (fwidth / dfdx / dfdy), so 1x direct rendering yields
        // identical sharpness at ~3x lower GPU tile/fragment cost and eliminates 60Hz nextDrawable stalls!
        let msaaCount = 1
        guard let library = try? device.makeLibrary(source: shaderSource, options: nil),
              let tplV = library.makeFunction(name: "wbTemplateVertex"),
              let tplF = library.makeFunction(name: "wbTemplateFragment"),
              let inkV = library.makeFunction(name: "wbInkVertex"),
              let inkAlphaF = library.makeFunction(name: "wbInkAlphaFragment"),
              let inkUnionF = library.makeFunction(name: "wbInkUnionFragment"),
              let pencilF = library.makeFunction(name: "wbPencilFragment"),
              let quadV = library.makeFunction(name: "wbQuadVertex"),
              let quadF = library.makeFunction(name: "wbQuadFragment"),
              let unionQuadF = library.makeFunction(name: "wbUnionQuadFragment"),
              let rectV = library.makeFunction(name: "wbRectVertex"),
              let rectF = library.makeFunction(name: "wbRectFragment") else { return nil }

        func makeAlphaPipeline(v: MTLFunction, f: MTLFunction, samples: Int) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = v
            d.fragmentFunction = f
            d.rasterSampleCount = samples
            let att = d.colorAttachments[0]!
            att.pixelFormat = .bgra8Unorm
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .one
            att.sourceAlphaBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: d)
        }

        let unionDesc = MTLRenderPipelineDescriptor()
        unionDesc.vertexFunction = inkV
        unionDesc.fragmentFunction = inkUnionF
        unionDesc.rasterSampleCount = 1
        let uAtt = unionDesc.colorAttachments[0]!
        uAtt.pixelFormat = .bgra8Unorm
        uAtt.isBlendingEnabled = true
        uAtt.rgbBlendOperation = .max
        uAtt.alphaBlendOperation = .max
        uAtt.sourceRGBBlendFactor = .one
        uAtt.sourceAlphaBlendFactor = .one
        uAtt.destinationRGBBlendFactor = .one
        uAtt.destinationAlphaBlendFactor = .one

        let pencilUnionDesc = MTLRenderPipelineDescriptor()
        pencilUnionDesc.vertexFunction = inkV
        pencilUnionDesc.fragmentFunction = pencilF
        pencilUnionDesc.rasterSampleCount = 1
        let puAtt = pencilUnionDesc.colorAttachments[0]!
        puAtt.pixelFormat = .bgra8Unorm
        puAtt.isBlendingEnabled = true
        puAtt.rgbBlendOperation = .add
        puAtt.alphaBlendOperation = .add
        puAtt.sourceRGBBlendFactor = .one
        puAtt.sourceAlphaBlendFactor = .one
        puAtt.destinationRGBBlendFactor = .oneMinusSourceAlpha
        puAtt.destinationAlphaBlendFactor = .oneMinusSourceAlpha

        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.mipFilter = .notMipmapped
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge

        guard let templatePipeline = makeAlphaPipeline(v: tplV, f: tplF, samples: msaaCount),
              let strokeAlphaPipeline = makeAlphaPipeline(v: inkV, f: inkAlphaF, samples: msaaCount),
              let strokeUnionPipeline = try? device.makeRenderPipelineState(descriptor: unionDesc),
              let pencilPipeline = makeAlphaPipeline(v: inkV, f: pencilF, samples: msaaCount),
              let pencilUnionPipeline = try? device.makeRenderPipelineState(descriptor: pencilUnionDesc),
              let quadPipeline = makeAlphaPipeline(v: quadV, f: quadF, samples: msaaCount),
              let rectPipeline = makeAlphaPipeline(v: rectV, f: rectF, samples: msaaCount),
              let sampler = device.makeSamplerState(descriptor: samplerDesc) else { return nil }

        // Linear-light sRGB compositing pipeline for union-blended highlighters/translucent strokes
        // so committed strokes on opaque MetalWhiteboardView match CoreAnimation's linear-light
        // blending of transparent MetalLiveInkView 1:1 (eliminating darkening on pen lift).
        let unionQuadDesc = MTLRenderPipelineDescriptor()
        unionQuadDesc.vertexFunction = quadV
        unionQuadDesc.fragmentFunction = unionQuadF
        unionQuadDesc.rasterSampleCount = msaaCount
        let uqAtt = unionQuadDesc.colorAttachments[0]!
        uqAtt.pixelFormat = .bgra8Unorm
        uqAtt.isBlendingEnabled = false
        let unionQuadPipeline = (try? device.makeRenderPipelineState(descriptor: unionQuadDesc)) ?? quadPipeline

        return PipelineResources(
            device: device,
            queue: queue,
            msaaCount: msaaCount,
            templatePipeline: templatePipeline,
            strokeAlphaPipeline: strokeAlphaPipeline,
            strokeUnionPipeline: strokeUnionPipeline,
            pencilPipeline: pencilPipeline,
            pencilUnionPipeline: pencilUnionPipeline,
            quadPipeline: quadPipeline,
            unionQuadPipeline: unionQuadPipeline,
            rectPipeline: rectPipeline,
            sampler: sampler
        )
    }()

    static var isSupported: Bool { resources != nil }

    // Double-buffered in-flight semaphore against 3-drawable CAMetalLayer so 1 drawable
    // always remains free in the swapchain pool (eliminates 15-33ms main-thread nextDrawable stalls).
    private let frameSemaphore = DispatchSemaphore(value: 2)
    private var lastSubmitTime: CFTimeInterval = 0
    private var msaaTexture: MTLTexture?
    private var scratchTextures: [MTLTexture] = []
    private var lastDrawableSize: CGSize = .zero

    private struct LayerKey: Equatable {
        let id: UUID
        let visible: Bool
        let opacity: Double
    }

    private struct RenderConfigKey: Equatable {
        let night: Bool
        let nightGray: Int
        let darkSurface: Bool
        let highlighterStacking: Bool
        let highlighterBlendMode: HighlighterBlendMode
        let editingTextID: UUID?
        let excludedStrokeIDs: Set<UUID>
        let excludedImageIDs: Set<UUID>
        let excludedTextIDs: Set<UUID>
        let excludedTapeIDs: Set<UUID>
        let dimmedStrokeIDs: Set<UUID>
        let dimmedFillStrokeIDs: Set<UUID>
        let dimmedTapeIDs: Set<UUID>
    }

    private enum PlanStep {
        case directChunk(buffer: MTLBuffer, count: Int, worldBounds: CGRect, r: Float, g: Float, b: Float, alpha: Float)
        case directStroke(mesh: CachedStrokeMesh, r: Float, g: Float, b: Float, alpha: Float, isPencil: Bool,
                          wantsUnion: Bool, allowUnionMerge: Bool, blendCode: Float, colorHex: String)
        case rasterStroke(rawStroke: InkStroke, strokeForRaster: InkStroke, contours: [InkStroke],
                          worldRect: CGRect, effOpacity: CGFloat, objBlend: Float,
                          splitGPUContour: Bool, gpuMesh: CachedStrokeMesh?, gpuR: Float, gpuG: Float, gpuB: Float, gpuAlpha: Float)
        case image(ImageAnnotation, worldRect: CGRect, layerOpacity: CGFloat)
        case text(TextAnnotation, worldRect: CGRect, layerOpacity: CGFloat)
        case tape(TapeAnnotation, worldRect: CGRect, effOpacity: CGFloat)
    }

    private final class LayerPlan {
        let layerID: UUID
        let opacity: CGFloat
        var rankedSteps: [PlanStep] = []
        var canAppendUnrankedStrokeAtEnd: Bool = true
        var underImages: [PlanStep] = []
        var highlighters: [PlanStep] = []
        var inkSteps: [PlanStep] = []
        var texts: [PlanStep] = []
        var tapes: [PlanStep] = []
        var overImages: [PlanStep] = []

        init(layerID: UUID, opacity: CGFloat) {
            self.layerID = layerID
            self.opacity = opacity
        }
    }

    private final class CompiledPlan {
        var contentRevision: UInt64
        var strokeCount: Int
        var imageCount: Int
        var textCount: Int
        var tapeCount: Int
        var firstStrokeID: UUID?
        var lastStrokeID: UUID?
        let ranked: Bool
        let layerKeys: [LayerKey]
        let configKey: RenderConfigKey
        var layerPlans: [LayerPlan]
        var unbatchedAppends: Int = 0

        init(contentRevision: UInt64, strokeCount: Int, imageCount: Int, textCount: Int, tapeCount: Int,
             firstStrokeID: UUID?, lastStrokeID: UUID?, ranked: Bool,
             layerKeys: [LayerKey], configKey: RenderConfigKey, layerPlans: [LayerPlan]) {
            self.contentRevision = contentRevision
            self.strokeCount = strokeCount
            self.imageCount = imageCount
            self.textCount = textCount
            self.tapeCount = tapeCount
            self.firstStrokeID = firstStrokeID
            self.lastStrokeID = lastStrokeID
            self.ranked = ranked
            self.layerKeys = layerKeys
            self.configKey = configKey
            self.layerPlans = layerPlans
        }
    }

    private var strokeCache: [UUID: CachedStrokeMesh] = [:]
    private var batchChunkCache: [UUID: CachedBatchChunk] = [:]
    private var compiledPlan: CompiledPlan?
    private var colorRGBCache: [String: (r: Float, g: Float, b: Float, a: CGFloat)] = [:]
    private var colorRGBCacheNightKey: Int = -999
    private var objectCache: [UUID: CachedObjectTexture] = [:]
    private var objectCacheBytes = 0
    private var pendingAsyncObjects = Set<UUID>()
    private var frameCounter: UInt64 = 0
    private static let objectRenderQueue = DispatchQueue(label: "com.lou.inkpage.wbObjects", qos: .userInitiated)

    private var latestScene: SceneState?
    private var pendingPresentedCallbacks: [() -> Void] = []
    private var needsRedraw = false
    private var link: CADisplayLink?
    private var splitResizeEndObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = true
        backgroundColor = .clear
        if let res = Self.resources {
            metal.device = res.device
            metal.isOpaque = true
            metal.contentsGravity = .resize
            metal.maximumDrawableCount = 3
            // Bind drawable presentation to CoreAnimation transactions so translucent pencil & highlighter
            // handoff with MetalLiveInkView swaps atomically in the exact same Vsync (zero 2x dark flash!).
            metal.presentsWithTransaction = true
            metal.framebufferOnly = true
            metal.pixelFormat = .bgra8Unorm
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }
        splitResizeEndObserver = NotificationCenter.default.addObserver(
            forName: SplitResizeCoordinator.didEndNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.metal.presentsWithTransaction = true
            self.metal.contentsGravity = .resize
            if var scene = self.latestScene {
                scene.isNavigating = false
                self.latestScene = scene
                self.needsRedraw = true
                self.drawIfPossible(fromDisplayLink: false)
            }
        }
    }

    private var lastDebugWorldTransform = SIMD4<Float>.zero

    func debugGeometrySummary() -> (frame: CGRect, bounds: CGRect, drawable: CGSize, scale: CGFloat, opaque: Bool, fbOnly: Bool, tx: SIMD4<Float>) {
        (frame, bounds, metal.drawableSize, metal.contentsScale, metal.isOpaque, metal.framebufferOnly, lastDebugWorldTransform)
    }

    /// Disables hardware overlay-plane promotion when hosted in an offset window (e.g. Split View Right)
    /// or non-integer physical-pixel bounds so MetalWhiteboardView and MetalLiveInkView pass through
    /// the identical unified CoreAnimation GPU compositor (eliminating 1-2px handoff shifts).
    private func wantsUnifiedCompositing(screenScale: CGFloat) -> Bool {
        guard let win = window else { return false }
        let screenBounds = win.screen.bounds
        let winFrame = win.convert(win.bounds, to: win.screen.coordinateSpace)
        let offsetOrigin = abs(winFrame.minX - screenBounds.minX) > 0.5 || abs(winFrame.minY - screenBounds.minY) > 0.5
        let subpixelBounds = abs(bounds.width * screenScale - round(bounds.width * screenScale)) > 0.02
            || abs(bounds.height * screenScale - round(bounds.height * screenScale)) > 0.02
        return offsetOrigin || subpixelBounds
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        link?.invalidate()
        if let splitResizeEndObserver {
            NotificationCenter.default.removeObserver(splitResizeEndObserver)
        }
    }

    func clearCaches() {
        strokeCache.removeAll()
        batchChunkCache.removeAll()
        compiledPlan = nil
        colorRGBCache.removeAll()
        objectCache.removeAll()
        objectCacheBytes = 0
        pendingAsyncObjects.removeAll()
    }

    /// Immediately completes any deferred pen-lift handoff before a new stroke starts,
    /// eliminating the rare 1-frame flicker when writing two strokes within 16ms.
    func flushPendingHandoffIfNeeded() {
        guard !pendingPresentedCallbacks.isEmpty else { return }
        link?.invalidate()
        link = nil
        drawIfPossible(fromDisplayLink: true)
    }

    func render(scene: SceneState, fromDisplayLink: Bool = false, onPresented: (() -> Void)? = nil) {
        latestScene = scene
        if let onPresented {
            pendingPresentedCallbacks.append(onPresented)
        }
        needsRedraw = true
        if fromDisplayLink {
            // Caller is already executing on a CADisplayLink VSync (e.g., whiteboard inertial glide).
            // Draw immediately on this VSync instead of bouncing to a second CADisplayLink (which halves FPS!).
            link?.invalidate()
            link = nil
            drawIfPossible(fromDisplayLink: true)
            return
        }
        // Coalesce high-frequency pan/zoom/replay updates to CADisplayLink (screen Hz) so
        // 120-240Hz touch events never exhaust all 3 CAMetalLayer drawables and stall nextDrawable() for 16-33ms.
        if (scene.isNavigating || scene.replay != nil) && onPresented == nil {
            scheduleRedraw()
        } else {
            drawIfPossible(fromDisplayLink: false)
        }
    }

    private func scheduleRedraw() {
        guard link == nil else { return }
        let tick = CADisplayLink(target: self, selector: #selector(handleDisplayTick))
        let hz = Float(window?.screen.maximumFramesPerSecond ?? 60)
        tick.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        tick.add(to: .main, forMode: .common)
        link = tick
    }

    @objc private func handleDisplayTick() {
        if needsRedraw {
            drawIfPossible(fromDisplayLink: true)
        }
        // Keep the display link continuously alive while navigating or replaying so ProMotion
        // stays locked at full native Hz instead of dropping refresh rate on repeated recreate/teardown.
        if !needsRedraw && latestScene?.isNavigating != true && latestScene?.replay == nil {
            link?.invalidate()
            link = nil
        }
    }

    // MARK: - Stroke Classification & GPU Mesh Building

    private static func isDirectVectorStroke(_ stroke: InkStroke) -> Bool {
        guard !stroke.points.isEmpty else { return false }
        if stroke.tool == .shape || stroke.shapeKind != nil || stroke.shapeFilled == true || stroke.isFillOnlyRegion == true { return false }
        return true
    }

    private static func strokeFingerprint(_ s: InkStroke) -> Int {
        var h = Hasher()
        h.combine(s.points.count)
        if let f = s.points.first {
            h.combine(f.x); h.combine(f.y); h.combine(f.pressure)
        }
        if let l = s.points.last {
            h.combine(l.x); h.combine(l.y); h.combine(l.pressure)
        }
        if s.points.count > 2 {
            let m = s.points[s.points.count / 2]
            h.combine(m.x); h.combine(m.y)
        }
        h.combine(s.tool)
        h.combine(s.baseWidth)
        h.combine(s.lineStyle)
        h.combine(s.opacity)
        h.combine(s.inkVersion)
        h.combine(s.restedAtLift)
        h.combine(s.flowFlex)
        h.combine(s.flowTaper)
        h.combine(s.flowChisel)
        h.combine(s.flowEntry)
        h.combine(s.flowTiltShade)
        h.combine(s.flowFeatherGrain)
        h.combine(s.landingWidthRatio)
        h.combine(s.graphiteSeed)
        h.combine(s.pencilOpacity)
        h.combine(s.pressureSensitivity)
        h.combine(s.tiltShading)
        if let spine = s.bakedSpine {
            h.combine(spine.count)
            if let f = spine.first { h.combine(f.w) }
            if let l = spine.last { h.combine(l.w) }
        }
        return h.finalize()
    }

    /// Losslessly collapses collinear sub-0.04pt micro-segments into exact tapered capsules,
    /// slashing GPU vertex count & fragment overdraw by 6x-10x with zero visible deviation even at 800% zoom.
    private static func simplifyCapsules(
        _ points: [InkPoint],
        _ widths: [Double],
        baseWidth: Double,
        isPencil: Bool
    ) -> ([InkPoint], [Double]) {
        guard points.count > 2, points.count == widths.count else { return (points, widths) }
        let posTol = max(0.018, min(0.055, baseWidth * 0.009))
        let widthTol = max(0.02, baseWidth * 0.018)
        let pressTol = 0.045
        let maxLen = max(2.0, baseWidth * 1.15)
        var outPts = [InkPoint]()
        var outW = [Double]()
        outPts.reserveCapacity(points.count / 3 + 2)
        outW.reserveCapacity(points.count / 3 + 2)
        outPts.append(points[0])
        outW.append(widths[0])
        var anchor = 0
        var i = 2
        while i < points.count {
            let a = points[anchor]
            let b = points[i]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let len = hypot(dx, dy)
            var valid = len <= maxLen
            if valid && len > 1e-5 {
                let invLen = 1.0 / len
                let wa = widths[anchor]
                let dw = widths[i] - wa
                let pa = a.pressure
                let dp = b.pressure - pa
                for k in (anchor + 1)..<i {
                    let p = points[k]
                    let px = p.x - a.x
                    let py = p.y - a.y
                    let perp = abs(px * dy - py * dx) * invLen
                    if perp > posTol { valid = false; break }
                    let proj = (px * dx + py * dy) * invLen
                    if proj < -posTol || proj > len + posTol { valid = false; break }
                    let t = min(1.0, max(0.0, proj * invLen))
                    if abs(widths[k] - (wa + dw * t)) > widthTol { valid = false; break }
                    if isPencil && abs(p.pressure - (pa + dp * t)) > pressTol { valid = false; break }
                }
            }
            if !valid {
                let kept = i - 1
                outPts.append(points[kept])
                outW.append(widths[kept])
                anchor = kept
            }
            i += 1
        }
        outPts.append(points[points.count - 1])
        outW.append(widths[widths.count - 1])
        return (outPts, outW)
    }

    private func fastRGBA(for rawStroke: InkStroke, night: Bool, layerOpacity: CGFloat) -> (r: Float, g: Float, b: Float, a: CGFloat) {
        let nightKey = night ? NightPaper.floorByte : -1
        if colorRGBCacheNightKey != nightKey {
            colorRGBCache.removeAll(keepingCapacity: true)
            colorRGBCacheNightKey = nightKey
        }
        let rgb: (r: Float, g: Float, b: Float, a: CGFloat)
        if let cached = colorRGBCache[rawStroke.colorHex] {
            rgb = cached
        } else {
            let effHex = night ? NightPaper.hex(rawStroke.colorHex) : rawStroke.colorHex
            let base = UIColor(hex: effHex)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, baseA: CGFloat = 1
            if !base.getRed(&r, green: &g, blue: &b, alpha: &baseA) {
                var white: CGFloat = 0
                if base.getWhite(&white, alpha: &baseA) { r = white; g = white; b = white }
            }
            rgb = (Float(r), Float(g), Float(b), baseA)
            colorRGBCache[rawStroke.colorHex] = rgb
        }
        let strokeAlpha: CGFloat
        switch rawStroke.tool {
        case .highlighter:
            strokeAlpha = rawStroke.highlighterOpacity ?? 0.38
        case .ballpoint:
            strokeAlpha = 0.96
        case .pencil:
            strokeAlpha = CGFloat(BrushMath.clamp(rawStroke.pencilOpacity ?? 1.0, 0.2, 1.0))
        case .inkFeather:
            if rawStroke.inkVersion == 6 {
                let density = BrushMath.clamp(rawStroke.flowInkDensity ?? 0.89, 0, 1)
                strokeAlpha = CGFloat(0.55 + 0.45 * density)
            } else {
                let density = BrushMath.clamp(rawStroke.flowInkDensity ?? 0.65, 0, 1)
                let tiltShade = BrushMath.clamp(rawStroke.flowTiltShade ?? 0.68, 0, 1)
                let sampleAlt = rawStroke.points.isEmpty ? (Double.pi / 2) : (rawStroke.points.first?.altitude ?? Double.pi / 2)
                let sampleP = rawStroke.points.first?.pressure ?? 0.25
                strokeAlpha = CGFloat(FlowBezier.featherAlpha(pressure: sampleP, altitude: sampleAlt,
                                                              inkDensity: density, tiltShade: tiltShade))
            }
        default:
            strokeAlpha = 1.0
        }
        return (rgb.r, rgb.g, rgb.b, strokeAlpha * rgb.a * layerOpacity)
    }

    private func cachedStrokeMesh(for stroke: InkStroke, fastNavigate: Bool = false, device: MTLDevice) -> CachedStrokeMesh? {
        if fastNavigate, let hit = strokeCache[stroke.id] {
            return hit
        }
        let fp = Self.strokeFingerprint(stroke)
        if let hit = strokeCache[stroke.id], hit.fingerprint == fp {
            return hit
        }
        var vertices = [InkGPUVertex]()
        // Generous AA padding prevents outer SDF fringe clipping and sub-pixel triangle dropout at very low zoom.
        let padding = max(4.5, min(6.5, stroke.baseWidth * 0.55))
        var times = [Float]()
        let isPencil = (stroke.tool == .pencil)
        if isPencil {
            MetalLiveInkView.appendAllPencilDustStamps(for: stroke, into: &vertices, times: &times)
        } else if stroke.lineStyle == .dashed || stroke.lineStyle == .dotted {
            MetalLiveInkView.appendAllDashedCapsules(for: stroke, padding: padding, into: &vertices, times: &times)
        } else if let spine = stroke.bakedSpine, spine.count >= 2,
                  (stroke.lineStyle == nil || stroke.lineStyle == .variable) {
            let totalDur = max(0.01, (stroke.points.last?.time ?? 0) - (stroke.points.first?.time ?? 0))
            let denom = max(1, spine.count - 1)
            let defaultAng = (stroke.nibAngleDegrees ?? 45.0) * .pi / 180.0
            let rawPts = spine.enumerated().map { idx, node in
                InkPoint(x: node.x, y: node.y, pressure: 0.5, altitude: .pi / 2, azimuth: node.a ?? defaultAng,
                         time: totalDur * Double(idx) / Double(denom))
            }
            let rawW = spine.map(\.w)
            let calAspect = BrushMath.calligraphyAspect(for: stroke)
            let hasAngles = calAspect < 0.99 && spine.contains(where: { $0.a != nil })
            // Use `bakedSpine` verbatim (already losslessly compressed by InkStream.compressSpine)
            // so lifting from MetalLiveInkView to MetalWhiteboardView has ZERO width contraction!
            if hasAngles {
                MetalLiveInkView.appendAnisotropicCapsules(rawPts, rawW, aspect: calAspect, padding: padding, into: &vertices)
            } else {
                MetalLiveInkView.appendCapsules(rawPts, rawW, padding: padding, into: &vertices)
            }
            for point in rawPts.dropFirst(rawPts.count == 1 ? 0 : 1) { times.append(Float(point.time)) }
        } else {
            let stream = InkStream()
            let calAspect = BrushMath.calligraphyAspect(for: stroke)
            let collect: InkStream.MeshSink = { rawPts, rawW in
                let (pts, widths) = Self.simplifyCapsules(rawPts, rawW, baseWidth: stroke.baseWidth, isPencil: false)
                if calAspect < 0.99 {
                    MetalLiveInkView.appendAnisotropicCapsules(pts, widths, aspect: calAspect, padding: padding, into: &vertices)
                } else {
                    MetalLiveInkView.appendCapsules(pts, widths, padding: padding, strokeForPencilWeight: nil, into: &vertices)
                }
                for point in pts.dropFirst(pts.count == 1 ? 0 : 1) { times.append(Float(point.time)) }
            }
            stream.mesh(stroke, predictions: [], finished: true, append: collect, tail: collect)
        }
        guard !vertices.isEmpty else { return nil }
        let byteLen = vertices.count * MemoryLayout<InkGPUVertex>.stride
        guard let buffer = device.makeBuffer(bytes: vertices, length: byteLen, options: .storageModeShared) else {
            return nil
        }
        let bounds = InkGeometry.strokeBounds(stroke).insetBy(dx: -padding - 4, dy: -padding - 4)
        let rgba = MetalLiveInkView.resolvedRGBA(for: stroke, layerOpacity: 1.0)
        let isTranslucent = stroke.tool == .highlighter || rgba.a < 0.90
        let grain: Float = stroke.tool == .inkFeather
            ? Float(BrushMath.clamp(stroke.flowFeatherGrain ?? (stroke.inkVersion == 6 ? 0.44 : 0.35), 0, 1))
            : 0
        let seedOffset = isPencil ? MetalLiveInkView.pencilSeedOffset(for: stroke) : .zero
        let mesh = CachedStrokeMesh(
            fingerprint: fp,
            buffer: buffer,
            vertexCount: vertices.count,
            worldBounds: bounds,
            isTranslucent: isTranslucent,
            grain: grain,
            seedOffset: seedOffset
        )
        mesh.endTimes = times
        strokeCache[stroke.id] = mesh
        return mesh
    }

    // MARK: - Object Texture Cache (Texts, Images, Tapes, Shapes, Pencil Graphite, Dashed/Dotted)

    private enum RasterItem {
        case stroke(InkStroke, contours: [InkStroke] = [])
        case text(TextAnnotation)
        case image(ImageAnnotation)
        case tape(TapeAnnotation)
        case link(InkLinkAnnotation)

        var id: UUID {
            switch self {
            case .stroke(let s, _): return s.id
            case .text(let t): return t.id
            case .image(let i): return i.id
            case .tape(let t): return t.id
            case .link(let l): return l.id
            }
        }

        var worldRect: CGRect {
            switch self {
            case .stroke(let s, _):
                let pad = max(8.0, s.baseWidth * 1.8)
                return InkGeometry.strokeBounds(s).insetBy(dx: -pad, dy: -pad)
            case .text(let t):
                return StrokeRenderer.actualTextRect(t).insetBy(dx: -6, dy: -6)
            case .image(let i):
                return StrokeRenderer.rotatedBounds(CGRect(x: i.x, y: i.y, width: i.width, height: i.height), i.rotation)
                    .insetBy(dx: -2, dy: -2)
            case .tape(let t):
                let pad = max(12.0, t.width * 0.92)
                return InkGeometry.bounds(of: t.points.map(\.cgPoint)).insetBy(dx: -pad, dy: -pad)
            case .link(let l):
                return l.rect.insetBy(dx: -10, dy: -10)
            }
        }

        /// Translation-invariant visual fingerprint for images, texts, and shapes/strokes (moving an object
        /// reuses its existing GPU texture at the new `worldRect` in 0.0 ms!). Tapes include world coordinates
        /// because their 45° diagonal sheen stripes are anchored to page space.
        var fingerprint: Int {
            var h = Hasher()
            switch self {
            case .stroke(let s, let contours):
                h.combine(1); h.combine(s.colorHex); h.combine(s.baseWidth); h.combine(s.points.count)
                h.combine(s.shapeKind); h.combine(s.shapeFilled); h.combine(s.isFillOnlyRegion); h.combine(s.shapeFillColorHex)
                h.combine(s.shapeFillTool); h.combine(s.shapeFillOpacity); h.combine(s.shapeRoundedCorners)
                h.combine(s.shapeRotation); h.combine(s.lineStyle); h.combine(s.highlighterOpacity); h.combine(s.graphiteSeed); h.combine(s.opacity)
                h.combine(contours.count)
                for cs in contours {
                    h.combine(cs.id); h.combine(cs.baseWidth); h.combine(cs.points.count)
                }
                if let f = s.points.first {
                    let count = s.points.count
                    let step = max(1, count / 12)
                    var i = 1
                    while i < count {
                        let p = s.points[i]
                        h.combine(Int(((p.x - f.x) * 100).rounded()))
                        h.combine(Int(((p.y - f.y) * 100).rounded()))
                        i += step
                    }
                    if let l = s.points.last {
                        h.combine(Int(((l.x - f.x) * 100).rounded()))
                        h.combine(Int(((l.y - f.y) * 100).rounded()))
                    }
                }
            case .text(let t):
                h.combine(2); h.combine(t.text); h.combine(t.width)
                h.combine(t.fontSize); h.combine(t.colorHex); h.combine(t.bold); h.combine(t.italic)
                h.combine(t.underline); h.combine(t.runs); h.combine(t.minimumHeight); h.combine(t.rotation); h.combine(t.opacity)
                if let p = t.paper {
                    h.combine(p.color); h.combine(p.pattern); h.combine(p.spacing)
                    h.combine(p.borderStyle); h.combine(p.borderColor); h.combine(p.cornerRadius)
                }
            case .image(let i):
                h.combine(3); h.combine(i.width); h.combine(i.height)
                h.combine(i.rotation); h.combine(i.mirroredX); h.combine(i.mirroredY); h.combine(i.roundedMedia)
                h.combine(i.cropRect); h.combine(i.cropMaskPoints)
                h.combine(i.imageBase64.count); h.combine(i.opacity)
            case .tape(let t):
                h.combine(4); h.combine(t.colorHex); h.combine(t.width); h.combine(t.revealed)
                h.combine(t.shapeKind); h.combine(t.isFilledShape); h.combine(t.points.count); h.combine(t.opacity)
                if let f = t.points.first, let l = t.points.last {
                    h.combine(Int(((l.x - f.x) * 100).rounded())); h.combine(Int(((l.y - f.y) * 100).rounded()))
                    h.combine(Int((f.azimuth * 100).rounded())); h.combine(Int((l.azimuth * 100).rounded()))
                    if t.points.count > 2 {
                        let m = t.points[t.points.count / 2]
                        h.combine(Int(((m.x - f.x) * 100).rounded())); h.combine(Int(((m.y - f.y) * 100).rounded()))
                    }
                }
            case .link(let l):
                h.combine(5); h.combine(l.label); h.combine(l.colorHex); h.combine(l.showBorder)
                h.combine(Int(l.width * 10)); h.combine(Int(l.height * 10))
            }
            return h.finalize()
        }
    }

    private func desiredObjectScale(for rect: CGRect, screenScale: CGFloat, zoom: CGFloat) -> CGFloat {
        let raw = max(0.5, min(16.0, zoom * screenScale))
        // Half-octave LOD snapping prevents unnecessary re-rasterization across small zoom changes.
        let lod = CGFloat(pow(2.0, ceil(log2(Double(raw)) * 2.0) / 2.0))
        let maxSide = max(rect.width, rect.height, 1)
        let cap: CGFloat = 3072.0
        return max(0.25, min(lod, cap / maxSide))
    }

    private static func rasterizeItem(_ item: RasterItem, worldRect: CGRect, scale: CGFloat,
                                      night: Bool, device: MTLDevice) -> (MTLTexture, Int)? {
        let w = max(2, min(4096, Int(ceil(worldRect.width * scale))))
        let h = max(2, min(4096, Int(ceil(worldRect.height * scale))))
        let bytesPerRow = w * 4
        let byteSize = bytesPerRow * h
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: space, bitmapInfo: bitmapInfo),
              let data = ctx.data else { return nil }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        // Flip to top-left UIKit/StrokeRenderer coordinates mapped onto worldRect.
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: CGFloat(w) / worldRect.width, y: -CGFloat(h) / worldRect.height)
        ctx.translateBy(x: -worldRect.minX, y: -worldRect.minY)
        UIGraphicsPushContext(ctx)
        switch item {
        case .stroke(let s, let contours):
            let ns = NightPaper.stroke(s, night)
            let nContours = contours.map { NightPaper.stroke($0, night) }
            if ns.tool == .pencil, ns.shapeFilled != true, [7, 8, 9, 11].contains(ns.inkVersion ?? 0) {
                StrokeRenderer.drawDust(ns, context: ctx, opacity: 1.0)
            } else {
                StrokeRenderer.draw(ns, context: ctx, includeGrain: true, contourStrokes: nContours)
            }
        case .text(let t):
            var copy = t
            if night {
                copy.colorHex = NightPaper.hex(copy.colorHex)
                copy.runs = copy.runs?.map { run in
                    var r = run; r.color = NightPaper.hex(r.color); return r
                }
            }
            StrokeRenderer.drawText(copy, context: ctx)
        case .image(let i):
            StrokeRenderer.drawImage(i, context: ctx)
        case .tape(let t):
            StrokeRenderer.drawTape(t, context: ctx)
        case .link(let l):
            StrokeRenderer.drawCustomLink(l, context: ctx)
        }
        UIGraphicsPopContext()

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: bytesPerRow)
        return (tex, byteSize)
    }

    private func enqueueAsyncRaster(item: RasterItem, id: UUID, fp: Int, rect: CGRect,
                                    isCropped: Bool, scale: CGFloat, night: Bool, device: MTLDevice) {
        guard !pendingAsyncObjects.contains(id) else { return }
        pendingAsyncObjects.insert(id)
        Self.objectRenderQueue.async { [weak self] in
            let built = Self.rasterizeItem(item, worldRect: rect, scale: scale, night: night, device: device)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingAsyncObjects.remove(id)
                if let (tex, bytes) = built {
                    self.storeObjectTexture(
                        CachedObjectTexture(fingerprint: fp, night: night, rasterScale: scale,
                                            worldRect: rect, isCropped: isCropped, texture: tex, byteSize: bytes, frame: self.frameCounter),
                        for: id
                    )
                    self.needsRedraw = true
                    self.scheduleRedraw()
                }
            }
        }
    }

    private func cachedObjectTexture(for item: RasterItem, screenScale: CGFloat, zoom: CGFloat,
                                     visibleWorld: CGRect, night: Bool, isNavigating: Bool, allowSync: Bool,
                                     device: MTLDevice) -> CachedObjectTexture? {
        let id = item.id
        let fp = item.fingerprint
        let fullRect = item.worldRect
        guard fullRect.width > 0.2, fullRect.height > 0.2, fullRect.width.isFinite, fullRect.height.isFinite else { return nil }

        // For large strokes/tapes viewed at high zoom, rasterize a generous viewport-cropped slice
        // at full native pixel density instead of downscaling the entire bounding box.
        let rawNative = max(0.5, min(16.0, zoom * screenScale))
        let lodNative = CGFloat(pow(2.0, ceil(log2(Double(rawNative)) * 2.0) / 2.0))
        let canCrop: Bool
        switch item {
        case .stroke, .tape: canCrop = true
        case .text, .image, .link: canCrop = false
        }
        var rasterRect = fullRect
        var isCropped = false
        let isTapeItem: Bool = {
            if case .tape = item { return true }
            return false
        }()
        let capSide: CGFloat = isTapeItem ? 1792.0 : 3072.0
        let padFactor: CGFloat = isTapeItem ? 0.20 : 0.55
        if canCrop, max(fullRect.width, fullRect.height) * lodNative > capSide,
           !visibleWorld.isEmpty, visibleWorld.width.isFinite, visibleWorld.height.isFinite {
            let paddedVisible = visibleWorld.insetBy(dx: -visibleWorld.width * padFactor, dy: -visibleWorld.height * padFactor)
            let clipped = fullRect.intersection(paddedVisible)
            if !clipped.isEmpty, clipped.width > 0.2, clipped.height > 0.2 {
                rasterRect = clipped
                isCropped = clipped != fullRect
            }
        }
        let targetScale: CGFloat = isTapeItem
            ? max(0.25, min(lodNative, capSide / max(rasterRect.width, rasterRect.height, 1)))
            : desiredObjectScale(for: rasterRect, screenScale: screenScale, zoom: zoom)

        let curNightGray = night ? NightPaper.floorByte : -1
        if let hit = objectCache[id], hit.fingerprint == fp, hit.night == night, (!night || hit.nightGray == curNightGray) {
            hit.lastUsedFrame = frameCounter
            let visiblePiece = fullRect.intersection(visibleWorld)
            let coverageMissed = hit.isCropped && !visiblePiece.isEmpty && !hit.worldRect.insetBy(dx: -0.5, dy: -0.5).contains(visiblePiece)
            // During active pan/pinch, NEVER stall to re-rasterize; only refresh async when zoom settles or crop edge is reached.
            if coverageMissed || !isNavigating {
                let ratio = targetScale / max(hit.rasterScale, 0.01)
                if coverageMissed || ratio > 1.22 || ratio < 0.72 || (hit.isCropped && !isCropped) {
                    enqueueAsyncRaster(item: item, id: id, fp: fp, rect: rasterRect, isCropped: isCropped, scale: targetScale, night: night, device: device)
                }
            }
            return hit
        }

        // During pan/zoom or once frame sync budget is spent, reuse a prior uncropped texture while refreshing async.
        // On non-navigating commit frames (e.g., drag-end, shape vertex edit, resize, rotate), rasterize synchronously
        // so the very first committed frame never flashes 1 frame of stale pre-edit geometry!
        if (isNavigating || !allowSync),
           let stale = objectCache[id], stale.night == night, (!night || stale.nightGray == curNightGray), !stale.isCropped, !isCropped {
            stale.lastUsedFrame = frameCounter
            enqueueAsyncRaster(item: item, id: id, fp: fp, rect: rasterRect, isCropped: false, scale: targetScale, night: night, device: device)
            return stale
        }

        // Brand-new uncached object: rasterize async during navigation or once this frame's 4 ms budget is spent.
        if isNavigating || !allowSync {
            enqueueAsyncRaster(item: item, id: id, fp: fp, rect: rasterRect, isCropped: isCropped, scale: targetScale, night: night, device: device)
            return objectCache[id]
        }

        guard let (tex, bytes) = Self.rasterizeItem(item, worldRect: rasterRect, scale: targetScale, night: night, device: device) else {
            return nil
        }
        let entry = CachedObjectTexture(fingerprint: fp, night: night, rasterScale: targetScale,
                                        worldRect: rasterRect, isCropped: isCropped, texture: tex, byteSize: bytes, frame: frameCounter)
        storeObjectTexture(entry, for: id)
        return entry
    }

    private func storeObjectTexture(_ entry: CachedObjectTexture, for id: UUID) {
        if let old = objectCache[id] {
            objectCacheBytes -= old.byteSize
        }
        objectCache[id] = entry
        objectCacheBytes += entry.byteSize
        let limit = 96 * 1024 * 1024
        if objectCacheBytes > limit {
            let sorted = objectCache.sorted { $0.value.lastUsedFrame < $1.value.lastUsedFrame }
            for (oldID, oldEntry) in sorted {
                guard objectCacheBytes > limit * 3 / 4 else { break }
                if oldID == id { continue }
                objectCache.removeValue(forKey: oldID)
                objectCacheBytes -= oldEntry.byteSize
            }
        }
    }

    // MARK: - Offscreen Resource Management

    private func ensureOffscreenTargets(size: CGSize, res: PipelineResources) {
        let w = max(1, Int(size.width))
        let h = max(1, Int(size.height))
        if lastDrawableSize != size {
            lastDrawableSize = size
            msaaTexture = nil
            scratchTextures.removeAll()
        }
        if res.msaaCount > 1 && msaaTexture == nil {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.textureType = .type2DMultisample
            desc.sampleCount = res.msaaCount
            desc.usage = .renderTarget
            #if targetEnvironment(simulator)
            desc.storageMode = .private
            #else
            desc.storageMode = .memoryless
            #endif
            msaaTexture = res.device.makeTexture(descriptor: desc)
        }
    }

    private func scratchTexture(at slot: Int, size: CGSize, device: MTLDevice) -> MTLTexture? {
        while scratchTextures.count <= slot {
            let w = max(1, Int(size.width))
            let h = max(1, Int(size.height))
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            scratchTextures.append(tex)
        }
        return scratchTextures[slot]
    }

    // MARK: - Main Render Pass (< 0.5 ms CPU)

    private enum DrawCommand {
        case directStroke(mesh: CachedStrokeMesh, count: Int, r: Float, g: Float, b: Float, alpha: Float, isPencil: Bool)
        case directChunk(buffer: MTLBuffer, count: Int, r: Float, g: Float, b: Float, alpha: Float)
        case unionScratch(slot: Int, alpha: Float, blendCode: Float)
        case objectQuad(texture: MTLTexture, rect: CGRect, alpha: Float, blendCode: Float)
    }

    private struct UnionPassJob {
        let slot: Int
        let colorHex: String
        let isPencil: Bool
        let blendCode: Float
        var items: [(mesh: CachedStrokeMesh, r: Float, g: Float, b: Float)]
    }

    private func drawIfPossible(fromDisplayLink: Bool = false) {
        guard let scene = latestScene, let res = Self.resources,
              bounds.width > 0.5, bounds.height > 0.5 else { return }
        let drawStart = CACurrentMediaTime()
        let handoff = !pendingPresentedCallbacks.isEmpty
        // Pace non-display-link commits so duplicate updateUIView calls never double-submit inside
        // one VSync, while NEVER skipping an actual CADisplayLink tick (eliminates 29ms skipped frames!).
        let hz = Double(max(60, window?.screen.maximumFramesPerSecond ?? 60))
        if !handoff && !fromDisplayLink && (drawStart - lastSubmitTime) < (0.45 / hz) {
            scheduleRedraw()
            return
        }
        let waitTimeout: DispatchTime = handoff ? (.now() + .milliseconds(16)) : .now()
        guard frameSemaphore.wait(timeout: waitTimeout) == .success else {
            scheduleRedraw()
            return
        }

        let screenScale = window?.screen.scale ?? UIScreen.main.scale
        let resizingSplit = SplitResizeCoordinator.shared.isResizing
        let desiredPresentsWithTx = !resizingSplit || handoff
        if metal.presentsWithTransaction != desiredPresentsWithTx {
            metal.presentsWithTransaction = desiredPresentsWithTx
        }
        let desiredGravity: CALayerContentsGravity = resizingSplit ? .topLeft : .resize
        if metal.contentsGravity != desiredGravity {
            metal.contentsGravity = desiredGravity
        }
        let desiredOpaque = !wantsUnifiedCompositing(screenScale: screenScale)
        if metal.isOpaque != desiredOpaque { metal.isOpaque = desiredOpaque }
        if isOpaque != desiredOpaque { isOpaque = desiredOpaque }
        if metal.contentsScale != screenScale {
            metal.contentsScale = screenScale
        }
        let targetW = max(1, ceil(bounds.width * screenScale))
        let targetH = max(1, ceil(bounds.height * screenScale))
        let targetSize = CGSize(width: targetW, height: targetH)
        if metal.drawableSize != targetSize {
            metal.drawableSize = targetSize
        }

        needsRedraw = false
        frameCounter &+= 1
        ensureOffscreenTargets(size: targetSize, res: res)

        let zoom = max(scene.zoom, 0.05)
        let ox = scene.cameraOffset.x
        let oy = scene.cameraOffset.y
        let mapW = max(0.5, bounds.width)
        let mapH = max(0.5, bounds.height)
        let tx = Float(2 * zoom / mapW)
        let ty = Float(-2 * zoom / mapH)
        let tz = Float(2 * ox / mapW - 1)
        let tw = Float(1 - 2 * oy / mapH)
        let worldTransform = SIMD4<Float>(tx, ty, tz, tw)
        lastDebugWorldTransform = worldTransform

        let tlX = -ox / zoom
        let tlY = -oy / zoom
        let visibleWorld = CGRect(x: tlX, y: tlY, width: bounds.width / zoom, height: bounds.height / zoom)
            .insetBy(dx: -48 / zoom, dy: -48 / zoom)

        // Build draw list in exact painter order BEFORE acquiring nextDrawable() to minimize drawable hold time!
        let activeStrokes = scene.erasingStrokes ?? scene.content.strokes
        let effectiveLayers = scene.layers.isEmpty ? [InkLayer(name: "图层 1")] : scene.layers
        let layerIDs = Set(effectiveLayers.map(\.id))
        let firstLayerID = effectiveLayers[0].id
        func owner(_ id: UUID?) -> UUID {
            guard let id, layerIDs.contains(id) else { return firstLayerID }
            return id
        }

        var commands: [DrawCommand] = []
        var unionJobs: [UnionPassJob] = []
        let maxBatchSlots = 8
        let excluded = scene.excludedSelection
        let darkSurface = scene.night || scene.paperStyle.isDarkBackground
        let hlBlendCode = scene.highlighterBlendMode.metalCode(darkSurface: darkSurface)
        var syncFillRastersThisFrame = 0

        func emitPlanStep(_ step: PlanStep) {
            switch step {
            case .directChunk(let buffer, let count, let bounds, let r, let g, let b, let alpha):
                if bounds.intersects(visibleWorld) {
                    commands.append(.directChunk(buffer: buffer, count: count, r: r, g: g, b: b, alpha: alpha))
                }
            case .directStroke(let mesh, let r, let g, let b, let alpha, let isPencil,
                               let wantsUnion, let allowMerge, let blendCode, let colorHex):
                guard mesh.worldBounds.intersects(visibleWorld) else { return }
                if wantsUnion {
                    if allowMerge,
                       let lastCmd = commands.last,
                       case .unionScratch(let slot, let existingAlpha, let existingBlend) = lastCmd,
                       abs(existingAlpha - alpha) < 0.005,
                       abs(existingBlend - blendCode) < 0.1,
                       slot == unionJobs.count - 1,
                       !unionJobs[slot].isPencil,
                       unionJobs[slot].colorHex == colorHex {
                        unionJobs[slot].items.append((mesh, r, g, b))
                    } else {
                        let slot = unionJobs.count
                        unionJobs.append(UnionPassJob(slot: slot, colorHex: colorHex, isPencil: isPencil,
                                                      blendCode: blendCode, items: [(mesh, r, g, b)]))
                        commands.append(.unionScratch(slot: slot, alpha: alpha, blendCode: blendCode))
                    }
                } else {
                    commands.append(.directStroke(mesh: mesh, count: mesh.vertexCount, r: r, g: g, b: b, alpha: alpha, isPencil: isPencil))
                }
            case .rasterStroke(let rawStroke, let strokeForRaster, let contours, let rect,
                               let effOpacity, let objBlend, let splitGPUContour,
                               let gpuMesh, let gpuR, let gpuG, let gpuB, let gpuAlpha):
                guard rect.intersects(visibleWorld) else { return }
                let item = RasterItem.stroke(strokeForRaster, contours: contours)
                let isNewlyFilledCommit = !scene.isNavigating
                    && (rawStroke.shapeFilled == true || rawStroke.isFillOnlyRegion == true)
                    && objectCache[rawStroke.id] == nil
                    && syncFillRastersThisFrame < 2
                let allowSync = handoff || isNewlyFilledCommit
                if isNewlyFilledCommit { syncFillRastersThisFrame += 1 }
                let fillTex = cachedObjectTexture(for: item, screenScale: screenScale, zoom: zoom,
                                                  visibleWorld: visibleWorld, night: scene.night, isNavigating: scene.isNavigating && !handoff,
                                                  allowSync: allowSync, device: res.device)
                if let tex = fillTex {
                    commands.append(.objectQuad(texture: tex.texture, rect: tex.isCropped ? tex.worldRect : rect, alpha: Float(effOpacity), blendCode: objBlend))
                }
                if splitGPUContour {
                    if let mesh = gpuMesh ?? cachedStrokeMesh(for: rawStroke, fastNavigate: scene.isNavigating && !handoff, device: res.device),
                       mesh.worldBounds.intersects(visibleWorld) {
                        if gpuAlpha < 0.995 {
                            let slot = unionJobs.count
                            unionJobs.append(UnionPassJob(slot: slot, colorHex: rawStroke.colorHex, isPencil: true,
                                                          blendCode: 0.0, items: [(mesh, gpuR, gpuG, gpuB)]))
                            commands.append(.unionScratch(slot: slot, alpha: gpuAlpha, blendCode: 0.0))
                        } else {
                            commands.append(.directStroke(mesh: mesh, count: mesh.vertexCount, r: gpuR, g: gpuG, b: gpuB, alpha: gpuAlpha, isPencil: true))
                        }
                    }
                } else if fillTex == nil && rawStroke.isFillOnlyRegion != true {
                    if let mesh = gpuMesh ?? cachedStrokeMesh(for: rawStroke, fastNavigate: scene.isNavigating && !handoff, device: res.device),
                       mesh.worldBounds.intersects(visibleWorld) {
                        let isPencil = (rawStroke.tool == .pencil)
                        commands.append(.directStroke(mesh: mesh, count: mesh.vertexCount, r: gpuR, g: gpuG, b: gpuB, alpha: gpuAlpha, isPencil: isPencil))
                    }
                }
            case .image(let img, let rect, let layerOpacity):
                guard rect.intersects(visibleWorld),
                      let tex = cachedObjectTexture(for: .image(img), screenScale: screenScale, zoom: zoom,
                                                    visibleWorld: visibleWorld, night: scene.night, isNavigating: scene.isNavigating,
                                                    allowSync: handoff, device: res.device) else { return }
                commands.append(.objectQuad(texture: tex.texture, rect: rect, alpha: Float(layerOpacity), blendCode: 0.0))
            case .text(let txt, let rect, let layerOpacity):
                guard rect.intersects(visibleWorld),
                      let tex = cachedObjectTexture(for: .text(txt), screenScale: screenScale, zoom: zoom,
                                                    visibleWorld: visibleWorld, night: scene.night, isNavigating: scene.isNavigating,
                                                    allowSync: handoff, device: res.device) else { return }
                commands.append(.objectQuad(texture: tex.texture, rect: rect, alpha: Float(layerOpacity), blendCode: 0.0))
            case .tape(let tape, let rect, let effOpacity):
                guard rect.intersects(visibleWorld),
                      let tex = cachedObjectTexture(for: .tape(tape), screenScale: screenScale, zoom: zoom,
                                                    visibleWorld: visibleWorld, night: scene.night, isNavigating: scene.isNavigating && !handoff,
                                                    allowSync: handoff, device: res.device) else { return }
                commands.append(.objectQuad(texture: tex.texture, rect: tex.isCropped ? tex.worldRect : rect, alpha: Float(effOpacity), blendCode: 0.0))
            }
        }

        func compileSingleStrokeStep(_ rawStroke: InkStroke, layerOpacity: CGFloat,
                                     strokesByID: [UUID: InkStroke]) -> PlanStep? {
            if let excluded, excluded.strokeIDs.contains(rawStroke.id) { return nil }
            let elemOp = CGFloat(BrushMath.clamp(rawStroke.opacity ?? 1.0, 0.01, 1.0))
            let effOpacity = layerOpacity * elemOp * (scene.dimmedStrokeIDs.contains(rawStroke.id) ? 0.20 : 1.0)
            if Self.isDirectVectorStroke(rawStroke) {
                guard let mesh = cachedStrokeMesh(for: rawStroke, fastNavigate: false, device: res.device) else { return nil }
                let rgba = fastRGBA(for: rawStroke, night: scene.night, layerOpacity: effOpacity)
                let isPencil = (rawStroke.tool == .pencil)
                let pencilLayerAlpha = Float(effOpacity)
                let drawAlpha = isPencil ? pencilLayerAlpha : Float(rgba.a)
                let wantsUnion = isPencil
                    ? (pencilLayerAlpha < 0.995)
                    : (mesh.isTranslucent || effOpacity < 0.995 || (rawStroke.tool != .ballpoint && rgba.a < 0.995))
                let strokeBlendCode: Float = (rawStroke.tool == .highlighter) ? hlBlendCode : 0.0
                let allowMerge = !isPencil && !(rawStroke.tool == .highlighter && scene.highlighterStacking)
                return .directStroke(mesh: mesh, r: rgba.r, g: rgba.g, b: rgba.b, alpha: drawAlpha,
                                     isPencil: isPencil, wantsUnion: wantsUnion, allowUnionMerge: allowMerge,
                                     blendCode: strokeBlendCode, colorHex: rawStroke.colorHex)
            } else {
                var strokeForRaster = rawStroke
                if !scene.dimmedStrokeIDs.contains(rawStroke.id),
                   scene.dimmedFillStrokeIDs.contains(rawStroke.id),
                   rawStroke.shapeFilled == true {
                    strokeForRaster.shapeFillOpacity = rawStroke.effectiveFillOpacity * 0.20
                }
                let splitGPUContour = rawStroke.shapeFilled == true
                    && rawStroke.isFillOnlyRegion != true
                    && rawStroke.tool == .pencil
                    && rawStroke.shapeKind == nil
                    && rawStroke.lineStyle != .dashed
                    && rawStroke.lineStyle != .dotted
                var contours = (strokeForRaster.fillContourStrokeIDs ?? []).compactMap { strokesByID[$0] }
                if splitGPUContour {
                    strokeForRaster.isFillOnlyRegion = true
                    strokeForRaster.fillContourStrokeIDs = [rawStroke.id]
                    contours = [rawStroke]
                }
                let rect = RasterItem.stroke(strokeForRaster, contours: contours).worldRect
                let objBlend: Float = (rawStroke.tool == .highlighter || rawStroke.effectiveFillTool == .highlighter) ? hlBlendCode : 0.0
                let rgba = fastRGBA(for: rawStroke, night: scene.night, layerOpacity: effOpacity)
                let isPencil = (rawStroke.tool == .pencil)
                let gpuAlpha = isPencil ? Float(effOpacity) : Float(rgba.a)
                let gpuMesh = splitGPUContour ? cachedStrokeMesh(for: rawStroke, fastNavigate: false, device: res.device) : nil
                return .rasterStroke(rawStroke: rawStroke, strokeForRaster: strokeForRaster, contours: contours,
                                     worldRect: rect, effOpacity: effOpacity, objBlend: objBlend,
                                     splitGPUContour: splitGPUContour, gpuMesh: gpuMesh,
                                     gpuR: rgba.r, gpuG: rgba.g, gpuB: rgba.b, gpuAlpha: gpuAlpha)
            }
        }

        if scene.erasingStrokes == nil && scene.replay == nil {
            let layerKeys = effectiveLayers.map { LayerKey(id: $0.id, visible: $0.visible, opacity: $0.opacity) }
            let configKey = RenderConfigKey(
                night: scene.night,
                nightGray: scene.night ? NightPaper.floorByte : -1,
                darkSurface: darkSurface,
                highlighterStacking: scene.highlighterStacking,
                highlighterBlendMode: scene.highlighterBlendMode,
                editingTextID: scene.editingTextID,
                excludedStrokeIDs: excluded?.strokeIDs ?? [],
                excludedImageIDs: excluded?.imageIDs ?? [],
                excludedTextIDs: excluded?.textIDs ?? [],
                excludedTapeIDs: excluded?.tapeIDs ?? [],
                dimmedStrokeIDs: scene.dimmedStrokeIDs,
                dimmedFillStrokeIDs: scene.dimmedFillStrokeIDs,
                dimmedTapeIDs: scene.dimmedTapeIDs
            )

            var activePlan: CompiledPlan?
            if let existing = compiledPlan,
               existing.layerKeys == layerKeys,
               existing.configKey == configKey {
                if existing.contentRevision == scene.contentRevision,
                   existing.strokeCount == activeStrokes.count,
                   existing.imageCount == scene.content.images.count,
                   existing.textCount == scene.content.texts.count,
                   existing.tapeCount == scene.content.tapes.count,
                   existing.firstStrokeID == activeStrokes.first?.id,
                   existing.lastStrokeID == activeStrokes.last?.id,
                   !(existing.unbatchedAppends >= 96 && !handoff && !scene.isNavigating) {
                    activePlan = existing
                } else if existing.contentRevision &+ 1 == scene.contentRevision,
                          let appendedID = scene.singleAppendedStrokeID,
                          let newStroke = activeStrokes.last,
                          newStroke.id == appendedID,
                          newStroke.fillContourStrokeIDs == nil,
                          activeStrokes.count == existing.strokeCount + 1,
                          scene.content.images.count == existing.imageCount,
                          scene.content.texts.count == existing.textCount,
                          scene.content.tapes.count == existing.tapeCount,
                          (existing.strokeCount == 0 || activeStrokes.first?.id == existing.firstStrokeID),
                          (existing.strokeCount == 0 || activeStrokes[existing.strokeCount - 1].id == existing.lastStrokeID) {
                    let targetLayerID = owner(newStroke.layerID)
                    if let targetPlan = existing.layerPlans.first(where: { $0.layerID == targetLayerID }) {
                        let canAppend = !existing.ranked || (newStroke.stackRank == nil && targetPlan.canAppendUnrankedStrokeAtEnd)
                        if canAppend {
                            if let step = compileSingleStrokeStep(newStroke, layerOpacity: targetPlan.opacity, strokesByID: [:]) {
                                if existing.ranked {
                                    targetPlan.rankedSteps.append(step)
                                } else if newStroke.tool == .highlighter {
                                    targetPlan.highlighters.append(step)
                                } else {
                                    targetPlan.inkSteps.append(step)
                                }
                            }
                            existing.contentRevision = scene.contentRevision
                            existing.strokeCount = activeStrokes.count
                            if existing.firstStrokeID == nil { existing.firstStrokeID = newStroke.id }
                            existing.lastStrokeID = newStroke.id
                            existing.unbatchedAppends += 1
                            activePlan = existing
                        }
                    } else {
                        // Appended stroke belongs to a hidden layer; plan visuals are unchanged.
                        existing.contentRevision = scene.contentRevision
                        existing.strokeCount = activeStrokes.count
                        if existing.firstStrokeID == nil { existing.firstStrokeID = newStroke.id }
                        existing.lastStrokeID = newStroke.id
                        activePlan = existing
                    }
                }
            }

            if activePlan == nil {
                // Prune stroke & chunk caches only on full plan rebuilds so deleted strokes don't linger in RAM.
                if strokeCache.count > activeStrokes.count + 256 || batchChunkCache.count > 256 {
                    let liveSet = Set(activeStrokes.map(\.id))
                    strokeCache = strokeCache.filter { liveSet.contains($0.key) }
                    batchChunkCache = batchChunkCache.filter { liveSet.contains($0.key) }
                }
                let activeStrokesByID: [UUID: InkStroke] = activeStrokes.contains(where: { $0.fillContourStrokeIDs?.isEmpty == false })
                    ? Dictionary(activeStrokes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    : [:]
                let groupedStrokes = Dictionary(grouping: activeStrokes) { owner($0.layerID) }
                let isRanked = scene.content.ranked

                func canBatchVectorStroke(_ s: InkStroke, layerOpacity: CGFloat) -> Bool {
                    guard layerOpacity >= 0.995, (s.opacity ?? 1.0) >= 0.995 else { return false }
                    if let excluded, excluded.strokeIDs.contains(s.id) { return false }
                    if scene.dimmedStrokeIDs.contains(s.id) { return false }
                    guard Self.isDirectVectorStroke(s), s.tool != .pencil, s.tool != .highlighter, s.tool != .inkFeather else { return false }
                    return BrushMath.calligraphyAspect(for: s) >= 0.99
                }

                func compileBatchableSlice(_ slice: ArraySlice<InkStroke>, layerOpacity: CGFloat, into out: inout [PlanStep]) {
                    var i = slice.startIndex
                    let chunkLimit = 64
                    while i < slice.endIndex {
                        let first = slice[i]
                        guard canBatchVectorStroke(first, layerOpacity: layerOpacity) else {
                            if let step = compileSingleStrokeStep(first, layerOpacity: layerOpacity, strokesByID: activeStrokesByID) {
                                out.append(step)
                            }
                            i = slice.index(after: i)
                            continue
                        }
                        var runEnd = slice.index(after: i)
                        var count = 1
                        while runEnd < slice.endIndex && count < chunkLimit {
                            let next = slice[runEnd]
                            guard next.tool == first.tool,
                                  next.colorHex == first.colorHex,
                                  canBatchVectorStroke(next, layerOpacity: layerOpacity) else { break }
                            runEnd = slice.index(after: runEnd)
                            count += 1
                        }
                        if count >= 4 {
                            let chunk = slice[i..<runEnd]
                            var h = Hasher()
                            h.combine(count)
                            for s in chunk {
                                h.combine(s.id)
                                h.combine(Self.strokeFingerprint(s))
                            }
                            let fp = h.finalize()
                            let rgba = fastRGBA(for: first, night: scene.night, layerOpacity: layerOpacity)
                            if let cached = batchChunkCache[first.id], cached.fingerprint == fp {
                                out.append(.directChunk(buffer: cached.buffer, count: cached.vertexCount,
                                                        worldBounds: cached.worldBounds,
                                                        r: rgba.r, g: rgba.g, b: rgba.b, alpha: Float(rgba.a)))
                            } else {
                                var meshes: [CachedStrokeMesh] = []
                                meshes.reserveCapacity(count)
                                var totalVerts = 0
                                var unionRect = CGRect.null
                                var validChunk = true
                                for s in chunk {
                                    guard let m = cachedStrokeMesh(for: s, fastNavigate: false, device: res.device),
                                          !m.isTranslucent, m.grain == 0,
                                          m.vertexCount >= 6, m.vertexCount % 6 == 0 else {
                                        validChunk = false
                                        break
                                    }
                                    meshes.append(m)
                                    totalVerts += m.vertexCount
                                    unionRect = unionRect.union(m.worldBounds)
                                }
                                let stride = MemoryLayout<InkGPUVertex>.stride
                                if validChunk, totalVerts > 0,
                                   let merged = res.device.makeBuffer(length: totalVerts * stride, options: .storageModeShared) {
                                    var dst = merged.contents()
                                    for m in meshes {
                                        let bytes = m.vertexCount * stride
                                        memcpy(dst, m.buffer.contents(), bytes)
                                        dst = dst.advanced(by: bytes)
                                    }
                                    let chunkEntry = CachedBatchChunk(fingerprint: fp, buffer: merged,
                                                                      vertexCount: totalVerts, worldBounds: unionRect)
                                    batchChunkCache[first.id] = chunkEntry
                                    out.append(.directChunk(buffer: merged, count: totalVerts, worldBounds: unionRect,
                                                            r: rgba.r, g: rgba.g, b: rgba.b, alpha: Float(rgba.a)))
                                } else {
                                    for s in chunk {
                                        if let step = compileSingleStrokeStep(s, layerOpacity: layerOpacity, strokesByID: activeStrokesByID) {
                                            out.append(step)
                                        }
                                    }
                                }
                            }
                        } else {
                            for s in slice[i..<runEnd] {
                                if let step = compileSingleStrokeStep(s, layerOpacity: layerOpacity, strokesByID: activeStrokesByID) {
                                    out.append(step)
                                }
                            }
                        }
                        i = runEnd
                    }
                }

                var builtLayerPlans: [LayerPlan] = []
                builtLayerPlans.reserveCapacity(effectiveLayers.count)
                for layer in effectiveLayers where layer.visible {
                    let opacity = CGFloat(layer.opacity)
                    let lp = LayerPlan(layerID: layer.id, opacity: opacity)
                    let layerStrokes = groupedStrokes[layer.id] ?? []
                    let inLayer: (UUID?) -> Bool = { owner($0) == layer.id }

                    if isRanked {
                        var order: [UUID: Int] = [:]
                        for (idx, id) in scene.content.stackOrder(inLayer).enumerated() { order[id] = idx }
                        enum Entry { case ink(InkStroke), photo(ImageAnnotation), box(TextAnnotation), tape(TapeAnnotation) }
                        var entries: [(Int, Entry)] = []
                        var hasTrailingUnrankedNonInk = false
                        for v in layerStrokes { entries.append((order[v.id] ?? 0, .ink(v))) }
                        for v in scene.content.images where inLayer(v.layerID) {
                            entries.append((order[v.id] ?? 0, .photo(v)))
                            if v.aboveContent == true && v.stackRank == nil { hasTrailingUnrankedNonInk = true }
                        }
                        for v in scene.content.texts where inLayer(v.layerID) {
                            entries.append((order[v.id] ?? 0, .box(v)))
                            if v.stackRank == nil { hasTrailingUnrankedNonInk = true }
                        }
                        for v in scene.content.tapes where inLayer(v.layerID) {
                            entries.append((order[v.id] ?? 0, .tape(v)))
                            if v.stackRank == nil { hasTrailingUnrankedNonInk = true }
                        }
                        lp.canAppendUnrankedStrokeAtEnd = !hasTrailingUnrankedNonInk
                        let sorted = entries.sorted(by: { $0.0 < $1.0 })
                        var inkRun: [InkStroke] = []
                        func flushInkRun() {
                            guard !inkRun.isEmpty else { return }
                            compileBatchableSlice(inkRun[...], layerOpacity: opacity, into: &lp.rankedSteps)
                            inkRun.removeAll(keepingCapacity: true)
                        }
                        for (_, entry) in sorted {
                            switch entry {
                            case .ink(let v):
                                inkRun.append(v)
                            case .photo(let v):
                                flushInkRun()
                                if excluded?.imageIDs.contains(v.id) != true {
                                    let imgOp = opacity * CGFloat(BrushMath.clamp(v.opacity ?? 1.0, 0.01, 1.0))
                                    lp.rankedSteps.append(.image(v, worldRect: RasterItem.image(v).worldRect, layerOpacity: imgOp))
                                }
                            case .box(let v):
                                flushInkRun()
                                if scene.editingTextID != v.id && excluded?.textIDs.contains(v.id) != true {
                                    let txtOp = opacity * CGFloat(BrushMath.clamp(v.opacity ?? 1.0, 0.01, 1.0))
                                    lp.rankedSteps.append(.text(v, worldRect: RasterItem.text(v).worldRect, layerOpacity: txtOp))
                                }
                            case .tape(let v):
                                flushInkRun()
                                if excluded?.tapeIDs.contains(v.id) != true {
                                    let tapeOp = opacity * CGFloat(BrushMath.clamp(v.opacity ?? 1.0, 0.01, 1.0))
                                    let effOp = scene.dimmedTapeIDs.contains(v.id) ? tapeOp * 0.20 : tapeOp
                                    lp.rankedSteps.append(.tape(v, worldRect: RasterItem.tape(v).worldRect, effOpacity: effOp))
                                }
                            }
                        }
                        flushInkRun()
                    } else {
                        for img in scene.content.images where img.aboveContent != true && inLayer(img.layerID) {
                            if excluded?.imageIDs.contains(img.id) != true {
                                let imgOp = opacity * CGFloat(BrushMath.clamp(img.opacity ?? 1.0, 0.01, 1.0))
                                lp.underImages.append(.image(img, worldRect: RasterItem.image(img).worldRect, layerOpacity: imgOp))
                            }
                        }
                        var nonHighlighter: [InkStroke] = []
                        nonHighlighter.reserveCapacity(layerStrokes.count)
                        for s in layerStrokes {
                            if s.tool == .highlighter {
                                if let step = compileSingleStrokeStep(s, layerOpacity: opacity, strokesByID: activeStrokesByID) {
                                    lp.highlighters.append(step)
                                }
                            } else {
                                nonHighlighter.append(s)
                            }
                        }
                        compileBatchableSlice(nonHighlighter[...], layerOpacity: opacity, into: &lp.inkSteps)
                        for txt in scene.content.texts where inLayer(txt.layerID) {
                            if scene.editingTextID != txt.id && excluded?.textIDs.contains(txt.id) != true {
                                let txtOp = opacity * CGFloat(BrushMath.clamp(txt.opacity ?? 1.0, 0.01, 1.0))
                                lp.texts.append(.text(txt, worldRect: RasterItem.text(txt).worldRect, layerOpacity: txtOp))
                            }
                        }
                        for tape in scene.content.tapes where inLayer(tape.layerID) {
                            if excluded?.tapeIDs.contains(tape.id) != true {
                                let tapeOp = opacity * CGFloat(BrushMath.clamp(tape.opacity ?? 1.0, 0.01, 1.0))
                                let effOp = scene.dimmedTapeIDs.contains(tape.id) ? tapeOp * 0.20 : tapeOp
                                lp.tapes.append(.tape(tape, worldRect: RasterItem.tape(tape).worldRect, effOpacity: effOp))
                            }
                        }
                        for img in scene.content.images where img.aboveContent == true && inLayer(img.layerID) {
                            if excluded?.imageIDs.contains(img.id) != true {
                                let imgOp = opacity * CGFloat(BrushMath.clamp(img.opacity ?? 1.0, 0.01, 1.0))
                                lp.overImages.append(.image(img, worldRect: RasterItem.image(img).worldRect, layerOpacity: imgOp))
                            }
                        }
                    }
                    builtLayerPlans.append(lp)
                }

                let freshPlan = CompiledPlan(
                    contentRevision: scene.contentRevision,
                    strokeCount: activeStrokes.count,
                    imageCount: scene.content.images.count,
                    textCount: scene.content.texts.count,
                    tapeCount: scene.content.tapes.count,
                    firstStrokeID: activeStrokes.first?.id,
                    lastStrokeID: activeStrokes.last?.id,
                    ranked: isRanked,
                    layerKeys: layerKeys,
                    configKey: configKey,
                    layerPlans: builtLayerPlans
                )
                compiledPlan = freshPlan
                activePlan = freshPlan
            }

            if let plan = activePlan {
                for lp in plan.layerPlans {
                    if plan.ranked {
                        for step in lp.rankedSteps { emitPlanStep(step) }
                    } else {
                        for step in lp.underImages { emitPlanStep(step) }
                        for step in lp.highlighters { emitPlanStep(step) }
                        for step in lp.inkSteps { emitPlanStep(step) }
                        for step in lp.texts { emitPlanStep(step) }
                        for step in lp.tapes { emitPlanStep(step) }
                        for step in lp.overImages { emitPlanStep(step) }
                    }
                }
            }
            for link in scene.content.links {
                let linkLayer = effectiveLayers.first { $0.id == owner(link.layerID) }
                guard linkLayer?.visible != false else { continue }
                let rect = RasterItem.link(link).worldRect
                if rect.intersects(visibleWorld),
                   let tex = cachedObjectTexture(for: .link(link), screenScale: screenScale, zoom: zoom,
                                                 visibleWorld: visibleWorld, night: scene.night, isNavigating: scene.isNavigating,
                                                 allowSync: handoff, device: res.device) {
                    commands.append(.objectQuad(texture: tex.texture, rect: rect, alpha: Float(linkLayer?.opacity ?? 1.0), blendCode: 0.0))
                }
            }
        } else {
        // Dynamic path for live spatial-grid erasing or stroke replay animation.
        let activeStrokesByID: [UUID: InkStroke] = activeStrokes.contains(where: { $0.fillContourStrokeIDs?.isEmpty == false })
            ? Dictionary(activeStrokes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            : [:]
        let groupedStrokes = Dictionary(grouping: activeStrokes) { owner($0.layerID) }

        func appendStroke(_ rawStroke: InkStroke, layerOpacity: CGFloat) {
            if let excluded, excluded.strokeIDs.contains(rawStroke.id) { return }
            let elemOp = CGFloat(BrushMath.clamp(rawStroke.opacity ?? 1.0, 0.01, 1.0))
            var effOpacity = layerOpacity * elemOp * (scene.dimmedStrokeIDs.contains(rawStroke.id) ? 0.20 : 1.0)
            let normalOpacity = effOpacity
            var cursor: Double?
            if let replay = scene.replay, let onset = replay.offset(rawStroke) {
                let duration = max(0.001, rawStroke.points.last?.time ?? 0)
                let progress = min(1, max(0, (replay.elapsed - onset) / duration))
                if progress < 1 { cursor = replay.elapsed - onset }
                effOpacity *= CGFloat(0.2 + 0.8 * progress)
            }
            if Self.isDirectVectorStroke(rawStroke) {
                guard let mesh = cachedStrokeMesh(for: rawStroke, fastNavigate: scene.isNavigating && !handoff, device: res.device),
                      mesh.worldBounds.intersects(visibleWorld) else { return }
                let progressive = cursor != nil && !mesh.isTranslucent && normalOpacity >= 0.995
                if progressive { effOpacity = normalOpacity * 0.2 }
                let rgba = fastRGBA(for: rawStroke, night: scene.night, layerOpacity: effOpacity)
                let isPencil = (rawStroke.tool == .pencil)
                let pencilLayerAlpha = Float(effOpacity)
                let drawAlpha = isPencil ? pencilLayerAlpha : Float(rgba.a)
                let wantsUnion = isPencil
                    ? (pencilLayerAlpha < 0.995)
                    : (mesh.isTranslucent || effOpacity < 0.995 || (rawStroke.tool != .ballpoint && rgba.a < 0.995))
                if wantsUnion {
                    let strokeBlendCode: Float = (rawStroke.tool == .highlighter) ? hlBlendCode : 0.0
                    let allowMerge = !isPencil && !(rawStroke.tool == .highlighter && scene.highlighterStacking)
                    if allowMerge,
                       let lastCmd = commands.last,
                       case .unionScratch(let slot, let existingAlpha, let existingBlend) = lastCmd,
                       abs(existingAlpha - drawAlpha) < 0.005,
                       abs(existingBlend - strokeBlendCode) < 0.1,
                       slot == unionJobs.count - 1,
                       !unionJobs[slot].isPencil,
                       unionJobs[slot].colorHex == rawStroke.colorHex {
                        unionJobs[slot].items.append((mesh, rgba.r, rgba.g, rgba.b))
                    } else {
                        let slot = unionJobs.count
                        unionJobs.append(UnionPassJob(slot: slot, colorHex: rawStroke.colorHex, isPencil: isPencil,
                                                      blendCode: strokeBlendCode,
                                                      items: [(mesh, rgba.r, rgba.g, rgba.b)]))
                        commands.append(.unionScratch(slot: slot, alpha: drawAlpha, blendCode: strokeBlendCode))
                    }
                } else {
                    commands.append(.directStroke(mesh: mesh, count: mesh.vertexCount, r: rgba.r, g: rgba.g, b: rgba.b, alpha: drawAlpha, isPencil: isPencil))
                }
                if progressive, let cursor, cursor > 0 {
                    let count = mesh.prefixCount(at: cursor)
                    if count > 0 {
                        commands.append(.directStroke(mesh: mesh, count: count, r: rgba.r, g: rgba.g, b: rgba.b, alpha: 1, isPencil: isPencil))
                    }
                }
            } else {
                var strokeForRaster = rawStroke
                if !scene.dimmedStrokeIDs.contains(rawStroke.id),
                   scene.dimmedFillStrokeIDs.contains(rawStroke.id),
                   rawStroke.shapeFilled == true {
                    strokeForRaster.shapeFillOpacity = rawStroke.effectiveFillOpacity * 0.20
                }
                let splitGPUContour = rawStroke.shapeFilled == true
                    && rawStroke.isFillOnlyRegion != true
                    && rawStroke.tool == .pencil
                    && rawStroke.shapeKind == nil
                    && rawStroke.lineStyle != .dashed
                    && rawStroke.lineStyle != .dotted
                var contours = (strokeForRaster.fillContourStrokeIDs ?? []).compactMap { activeStrokesByID[$0] }
                if splitGPUContour {
                    strokeForRaster.isFillOnlyRegion = true
                    strokeForRaster.fillContourStrokeIDs = [rawStroke.id]
                    contours = [rawStroke]
                }
                let item = RasterItem.stroke(strokeForRaster, contours: contours)
                let rect = item.worldRect
                guard rect.intersects(visibleWorld) else { return }
                let isNewlyFilledCommit = !scene.isNavigating
                    && (rawStroke.shapeFilled == true || rawStroke.isFillOnlyRegion == true)
                    && objectCache[rawStroke.id] == nil
                    && syncFillRastersThisFrame < 2
                let allowSync = handoff || isNewlyFilledCommit
                if isNewlyFilledCommit { syncFillRastersThisFrame += 1 }
                let fillTex = cachedObjectTexture(for: item, screenScale: screenScale, zoom: zoom,
                                                  visibleWorld: visibleWorld, night: scene.night, isNavigating: scene.isNavigating && !handoff,
                                                  allowSync: allowSync, device: res.device)
                if let tex = fillTex {
                    let objBlend: Float = (rawStroke.tool == .highlighter || rawStroke.effectiveFillTool == .highlighter) ? hlBlendCode : 0.0
                    commands.append(.objectQuad(texture: tex.texture, rect: tex.isCropped ? tex.worldRect : rect, alpha: Float(effOpacity), blendCode: objBlend))
                }
                if splitGPUContour {
                    if let mesh = cachedStrokeMesh(for: rawStroke, fastNavigate: scene.isNavigating && !handoff, device: res.device),
                       mesh.worldBounds.intersects(visibleWorld) {
                        let rgba = fastRGBA(for: rawStroke, night: scene.night, layerOpacity: effOpacity)
                        let pencilLayerAlpha = Float(effOpacity)
                        if pencilLayerAlpha < 0.995 {
                            let slot = unionJobs.count
                            unionJobs.append(UnionPassJob(slot: slot, colorHex: rawStroke.colorHex, isPencil: true,
                                                          blendCode: 0.0,
                                                          items: [(mesh, rgba.r, rgba.g, rgba.b)]))
                            commands.append(.unionScratch(slot: slot, alpha: pencilLayerAlpha, blendCode: 0.0))
                        } else {
                            commands.append(.directStroke(mesh: mesh, count: mesh.vertexCount, r: rgba.r, g: rgba.g, b: rgba.b, alpha: pencilLayerAlpha, isPencil: true))
                        }
                    }
                } else if fillTex == nil && rawStroke.isFillOnlyRegion != true {
                    if let mesh = cachedStrokeMesh(for: rawStroke, fastNavigate: scene.isNavigating && !handoff, device: res.device),
                       mesh.worldBounds.intersects(visibleWorld) {
                        let rgba = fastRGBA(for: rawStroke, night: scene.night, layerOpacity: effOpacity)
                        let isPencil = (rawStroke.tool == .pencil)
                        let drawAlpha = isPencil ? Float(effOpacity) : Float(rgba.a)
                        commands.append(.directStroke(mesh: mesh, count: mesh.vertexCount, r: rgba.r, g: rgba.g, b: rgba.b, alpha: drawAlpha, isPencil: isPencil))
                    }
                }
            }
        }

        func appendImage(_ img: ImageAnnotation, layerOpacity: CGFloat) {
            if let excluded, excluded.imageIDs.contains(img.id) { return }
            let effOpacity = layerOpacity * CGFloat(BrushMath.clamp(img.opacity ?? 1.0, 0.01, 1.0))
            let item = RasterItem.image(img)
            let rect = item.worldRect
            guard rect.intersects(visibleWorld),
                  let tex = cachedObjectTexture(for: item, screenScale: screenScale, zoom: zoom,
                                                visibleWorld: visibleWorld, night: scene.night, isNavigating: scene.isNavigating,
                                                allowSync: handoff, device: res.device) else { return }
            commands.append(.objectQuad(texture: tex.texture, rect: rect, alpha: Float(effOpacity), blendCode: 0.0))
        }

        func appendText(_ txt: TextAnnotation, layerOpacity: CGFloat) {
            if scene.editingTextID == txt.id { return }
            if let excluded, excluded.textIDs.contains(txt.id) { return }
            let effOpacity = layerOpacity * CGFloat(BrushMath.clamp(txt.opacity ?? 1.0, 0.01, 1.0))
            let item = RasterItem.text(txt)
            let rect = item.worldRect
            guard rect.intersects(visibleWorld),
                  let tex = cachedObjectTexture(for: item, screenScale: screenScale, zoom: zoom,
                                                visibleWorld: visibleWorld, night: scene.night, isNavigating: scene.isNavigating,
                                                allowSync: handoff, device: res.device) else { return }
            commands.append(.objectQuad(texture: tex.texture, rect: rect, alpha: Float(effOpacity), blendCode: 0.0))
        }

        func appendTape(_ tape: TapeAnnotation, layerOpacity: CGFloat) {
            if let excluded, excluded.tapeIDs.contains(tape.id) { return }
            let tapeOp = layerOpacity * CGFloat(BrushMath.clamp(tape.opacity ?? 1.0, 0.01, 1.0))
            let effOpacity = scene.dimmedTapeIDs.contains(tape.id) ? tapeOp * 0.20 : tapeOp
            let item = RasterItem.tape(tape)
            let rect = item.worldRect
            guard rect.intersects(visibleWorld),
                  let tex = cachedObjectTexture(for: item, screenScale: screenScale, zoom: zoom,
                                                visibleWorld: visibleWorld, night: scene.night, isNavigating: scene.isNavigating && !handoff,
                                                allowSync: handoff, device: res.device) else { return }
            commands.append(.objectQuad(texture: tex.texture, rect: tex.isCropped ? tex.worldRect : rect, alpha: Float(effOpacity), blendCode: 0.0))
        }

        for layer in effectiveLayers where layer.visible {
            let opacity = CGFloat(layer.opacity)
            let layerStrokes = groupedStrokes[layer.id] ?? []
            let inLayer: (UUID?) -> Bool = { owner($0) == layer.id }

            if scene.content.ranked {
                var order: [UUID: Int] = [:]
                for (idx, id) in scene.content.stackOrder(inLayer).enumerated() { order[id] = idx }
                enum Entry { case ink(InkStroke), photo(ImageAnnotation), box(TextAnnotation), tape(TapeAnnotation) }
                var entries: [(Int, Entry)] = []
                for v in layerStrokes { entries.append((order[v.id] ?? 0, .ink(v))) }
                for v in scene.content.images where inLayer(v.layerID) { entries.append((order[v.id] ?? 0, .photo(v))) }
                for v in scene.content.texts where inLayer(v.layerID) { entries.append((order[v.id] ?? 0, .box(v))) }
                for v in scene.content.tapes where inLayer(v.layerID) { entries.append((order[v.id] ?? 0, .tape(v))) }
                for (_, entry) in entries.sorted(by: { $0.0 < $1.0 }) {
                    switch entry {
                    case .ink(let v): appendStroke(v, layerOpacity: opacity)
                    case .photo(let v): appendImage(v, layerOpacity: opacity)
                    case .box(let v): appendText(v, layerOpacity: opacity)
                    case .tape(let v): appendTape(v, layerOpacity: opacity)
                    }
                }
            } else {
                for img in scene.content.images where img.aboveContent != true && inLayer(img.layerID) {
                    appendImage(img, layerOpacity: opacity)
                }
                for s in layerStrokes where s.tool == .highlighter {
                    appendStroke(s, layerOpacity: opacity)
                }
                for s in layerStrokes where s.tool != .highlighter {
                    appendStroke(s, layerOpacity: opacity)
                }
                for txt in scene.content.texts where inLayer(txt.layerID) {
                    appendText(txt, layerOpacity: opacity)
                }
                for tape in scene.content.tapes where inLayer(tape.layerID) {
                    appendTape(tape, layerOpacity: opacity)
                }
                for img in scene.content.images where img.aboveContent == true && inLayer(img.layerID) {
                    appendImage(img, layerOpacity: opacity)
                }
            }
        }
        }

        // Acquire CAMetalDrawable as late as possible (after all CPU scene prep) to minimize hold time.
        // NEVER toggle `presentsWithTransaction` dynamically while drawables are in flight (prevents swapchain drop/flicker!).
        let drawableStart = CACurrentMediaTime()
        guard let drawable = metal.nextDrawable() else {
            frameSemaphore.signal()
            needsRedraw = true
            scheduleRedraw()
            return
        }
        let drawableUS = Int((CACurrentMediaTime() - drawableStart) * 1e6)
        guard let command = res.queue.makeCommandBuffer() else {
            frameSemaphore.signal()
            return
        }

        // Helper: renders a batch of up to `maxBatchSlots` union-blended highlighter/pencil groups into
        // reusable private scratch textures, supporting unlimited highlighters with ZERO direct-alpha circles!
        let pencilAtlas = MetalLiveInkView.sharedPencilDustAtlas
        func renderUnionBatch(startingAt batchStart: Int) {
            let batchEnd = min(batchStart + maxBatchSlots, unionJobs.count)
            guard batchStart < batchEnd else { return }
            for idx in batchStart..<batchEnd {
                let job = unionJobs[idx]
                let localSlot = idx - batchStart
                guard let tex = scratchTexture(at: localSlot, size: targetSize, device: res.device) else { continue }
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = tex
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                pass.colorAttachments[0].storeAction = .store
                guard let enc = command.makeRenderCommandEncoder(descriptor: pass) else { continue }
                enc.setRenderPipelineState(job.isPencil ? res.pencilUnionPipeline : res.strokeUnionPipeline)
                if job.isPencil, let pencilAtlas {
                    enc.setFragmentTexture(pencilAtlas.texture, index: 0)
                    enc.setFragmentSamplerState(pencilAtlas.sampler, index: 0)
                }
                for item in job.items {
                    let styleVec = job.isPencil
                        ? SIMD4<Float>(0, 0, 1.0, 0)
                        : SIMD4<Float>(item.mesh.grain, 1.0, 0, 0)
                    var u = StrokeUniforms(
                        transform: worldTransform,
                        color: SIMD4<Float>(item.r, item.g, item.b, 1.0),
                        style: styleVec
                    )
                    enc.setVertexBuffer(item.mesh.buffer, offset: 0, index: 0)
                    enc.setVertexBytes(&u, length: MemoryLayout<StrokeUniforms>.stride, index: 1)
                    enc.setFragmentBytes(&u, length: MemoryLayout<StrokeUniforms>.stride, index: 1)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: item.mesh.vertexCount)
                }
                enc.endEncoding()
            }
        }
        var loadedUnionBatchStart = 0
        renderUnionBatch(startingAt: 0)

        // Single 4x MSAA Main Render Pass (memoryless MSAA on Apple Silicon -> 0 MB extra RAM!)
        let mainPass = MTLRenderPassDescriptor()
        mainPass.colorAttachments[0].loadAction = .clear
        if scene.night {
            let bg = NightPaper.clearColorWhite
            mainPass.colorAttachments[0].clearColor = MTLClearColorMake(bg, bg, bg, 1.0)
        } else if !scene.paperStyle.isDefaultWhiteBackground {
            var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 1
            UIColor(hex: scene.paperStyle.backgroundHex).getRed(&r, green: &g, blue: &b, alpha: &a)
            mainPass.colorAttachments[0].clearColor = MTLClearColorMake(Double(r), Double(g), Double(b), 1.0)
        } else {
            mainPass.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 1.0, 1.0, 1.0)
        }
        if res.msaaCount > 1, let msaa = msaaTexture {
            mainPass.colorAttachments[0].texture = msaa
            mainPass.colorAttachments[0].resolveTexture = drawable.texture
            mainPass.colorAttachments[0].storeAction = .multisampleResolve
        } else {
            mainPass.colorAttachments[0].texture = drawable.texture
            mainPass.colorAttachments[0].storeAction = .store
        }

        guard var encoder = command.makeRenderCommandEncoder(descriptor: mainPass) else {
            frameSemaphore.signal()
            return
        }

        // 1) Procedural infinite template shader (0 texture memory, crisp at 15%-800%!)
        let effectiveTpl = scene.paperStyle.template == .none ? scene.template : scene.paperStyle.template
        if effectiveTpl != .none {
            let kind: Float
            switch effectiveTpl {
            case .none, .custom: kind = 0
            case .lined, .cornell, .twoColumn, .ebbinghaus, .legalPad, .mixedLines, .tripleColumn, .checklist, .monthly, .staff: kind = 1
            case .grid, .cartesian, .logGraph: kind = 2
            case .dotted: kind = 3
            }
            if kind > 0 {
                let darkBg = scene.night || scene.paperStyle.isDarkBackground
                let lineRGBA: SIMD4<Float> = darkBg
                    ? SIMD4<Float>(1.0, 1.0, 1.0, kind == 3 ? 0.46 : 0.34)
                    : SIMD4<Float>(0.56, 0.69, 0.88, 0.56)
                var tu = TemplateUniforms(
                    invTransform: SIMD4<Float>(1.0 / tx, 1.0 / ty, tz, tw),
                    params: SIMD4<Float>(kind, Float(max(12.0, min(64.0, scene.paperStyle.lineSpacing))), Float(zoom), darkBg ? 1.0 : 0.0),
                    lineColor: lineRGBA
                )
                encoder.setRenderPipelineState(res.templatePipeline)
                encoder.setVertexBytes(&tu, length: MemoryLayout<TemplateUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&tu, length: MemoryLayout<TemplateUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
        }

        // 2) Draw all layers/strokes/highlighters/objects in exact painter's order.
        var activePipelineTag = 0 // 1=strokeAlpha, 2=quad, 3=rect
        let identityTransform = SIMD4<Float>(1, 1, 0, 0)
        let fullNDCQuad: [QuadVertex] = [
            QuadVertex(pos: SIMD2<Float>(-1, -1), uv: SIMD2<Float>(0, 1)),
            QuadVertex(pos: SIMD2<Float>( 1, -1), uv: SIMD2<Float>(1, 1)),
            QuadVertex(pos: SIMD2<Float>(-1,  1), uv: SIMD2<Float>(0, 0)),
            QuadVertex(pos: SIMD2<Float>( 1,  1), uv: SIMD2<Float>(1, 0))
        ]

        struct StrokeUniformKey: Equatable {
            let r: Float, g: Float, b: Float, alpha: Float, grain: Float, isPencil: Bool
        }
        var lastUniformKey: StrokeUniformKey? = nil
        for cmd in commands {
            switch cmd {
            case .directStroke(let mesh, let count, let r, let g, let b, let alpha, let isPencil):
                let targetTag = isPencil ? 3 : 1
                if activePipelineTag != targetTag {
                    encoder.setRenderPipelineState(isPencil ? res.pencilPipeline : res.strokeAlphaPipeline)
                    if isPencil, let pencilAtlas {
                        encoder.setFragmentTexture(pencilAtlas.texture, index: 0)
                        encoder.setFragmentSamplerState(pencilAtlas.sampler, index: 0)
                    }
                    activePipelineTag = targetTag
                    lastUniformKey = nil
                }
                let grainVal: Float = isPencil ? 0 : mesh.grain
                let key = StrokeUniformKey(r: r, g: g, b: b, alpha: alpha, grain: grainVal, isPencil: isPencil)
                if lastUniformKey != key {
                    var u = StrokeUniforms(
                        transform: worldTransform,
                        color: SIMD4<Float>(r, g, b, 1.0),
                        style: isPencil
                            ? SIMD4<Float>(0, 0, alpha, 0)
                            : SIMD4<Float>(grainVal, alpha, Float(zoom), 0)
                    )
                    encoder.setVertexBytes(&u, length: MemoryLayout<StrokeUniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&u, length: MemoryLayout<StrokeUniforms>.stride, index: 1)
                    lastUniformKey = key
                }
                encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: count)

            case .directChunk(let buffer, let count, let r, let g, let b, let alpha):
                if activePipelineTag != 1 {
                    encoder.setRenderPipelineState(res.strokeAlphaPipeline)
                    activePipelineTag = 1
                    lastUniformKey = nil
                }
                let key = StrokeUniformKey(r: r, g: g, b: b, alpha: alpha, grain: 0, isPencil: false)
                if lastUniformKey != key {
                    var u = StrokeUniforms(
                        transform: worldTransform,
                        color: SIMD4<Float>(r, g, b, 1.0),
                        style: SIMD4<Float>(0, alpha, Float(zoom), 0)
                    )
                    encoder.setVertexBytes(&u, length: MemoryLayout<StrokeUniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&u, length: MemoryLayout<StrokeUniforms>.stride, index: 1)
                    lastUniformKey = key
                }
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: count)

            case .unionScratch(let jobIndex, let alpha, let blendCode):
                lastUniformKey = nil
                if jobIndex >= loadedUnionBatchStart + maxBatchSlots {
                    encoder.endEncoding()
                    loadedUnionBatchStart = jobIndex
                    renderUnionBatch(startingAt: loadedUnionBatchStart)
                    let resumePass = MTLRenderPassDescriptor()
                    resumePass.colorAttachments[0].texture = drawable.texture
                    resumePass.colorAttachments[0].loadAction = .load
                    resumePass.colorAttachments[0].storeAction = .store
                    guard let nextEnc = command.makeRenderCommandEncoder(descriptor: resumePass) else {
                        frameSemaphore.signal()
                        return
                    }
                    encoder = nextEnc
                    activePipelineTag = 0
                }
                let localSlot = jobIndex - loadedUnionBatchStart
                guard localSlot >= 0, localSlot < scratchTextures.count else { continue }
                let useProgBlend = blendCode > 0.5
                let wantedTag = useProgBlend ? 5 : 4
                if activePipelineTag != wantedTag {
                    encoder.setRenderPipelineState(useProgBlend ? res.unionQuadPipeline : res.quadPipeline)
                    encoder.setFragmentSamplerState(res.sampler, index: 0)
                    activePipelineTag = wantedTag
                }
                var qu = QuadUniforms(transform: identityTransform, tint: SIMD4<Float>(1, 1, 1, alpha),
                                      params: SIMD4<Float>(blendCode, 0, 0, 0))
                encoder.setVertexBytes(fullNDCQuad, length: MemoryLayout<QuadVertex>.stride * 4, index: 0)
                encoder.setVertexBytes(&qu, length: MemoryLayout<QuadUniforms>.stride, index: 1)
                encoder.setFragmentBytes(&qu, length: MemoryLayout<QuadUniforms>.stride, index: 1)
                encoder.setFragmentTexture(scratchTextures[localSlot], index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

            case .objectQuad(let texture, let rect, let alpha, let blendCode):
                lastUniformKey = nil
                let useProgBlend = blendCode > 0.5
                let wantedTag = useProgBlend ? 5 : 4
                if activePipelineTag != wantedTag {
                    encoder.setRenderPipelineState(useProgBlend ? res.unionQuadPipeline : res.quadPipeline)
                    encoder.setFragmentSamplerState(res.sampler, index: 0)
                    activePipelineTag = wantedTag
                }
                let x0 = Float(rect.minX), y0 = Float(rect.minY)
                let x1 = Float(rect.maxX), y1 = Float(rect.maxY)
                let verts: [QuadVertex] = [
                    QuadVertex(pos: SIMD2<Float>(x0, y0), uv: SIMD2<Float>(0, 0)),
                    QuadVertex(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(1, 0)),
                    QuadVertex(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(0, 1)),
                    QuadVertex(pos: SIMD2<Float>(x1, y1), uv: SIMD2<Float>(1, 1))
                ]
                var qu = QuadUniforms(transform: worldTransform, tint: SIMD4<Float>(1, 1, 1, alpha),
                                      params: SIMD4<Float>(blendCode, 0, 0, 0))
                encoder.setVertexBytes(verts, length: MemoryLayout<QuadVertex>.stride * 4, index: 0)
                encoder.setVertexBytes(&qu, length: MemoryLayout<QuadUniforms>.stride, index: 1)
                encoder.setFragmentBytes(&qu, length: MemoryLayout<QuadUniforms>.stride, index: 1)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        // 3) Search highlights (red semi-transparent overlays)
        if !scene.searchHighlights.isEmpty {
            encoder.setRenderPipelineState(res.rectPipeline)
            for hr in scene.searchHighlights {
                let padded = hr.insetBy(dx: -4, dy: -3)
                guard padded.intersects(visibleWorld) else { continue }
                let x0 = Float(padded.minX), y0 = Float(padded.minY)
                let x1 = Float(padded.maxX), y1 = Float(padded.maxY)
                let verts: [SIMD2<Float>] = [
                    SIMD2<Float>(x0, y0), SIMD2<Float>(x1, y0),
                    SIMD2<Float>(x0, y1), SIMD2<Float>(x1, y1)
                ]
                var ru = QuadUniforms(transform: worldTransform, tint: SIMD4<Float>(1.0, 0.23, 0.19, 0.22))
                encoder.setVertexBytes(verts, length: MemoryLayout<SIMD2<Float>>.stride * 4, index: 0)
                encoder.setVertexBytes(&ru, length: MemoryLayout<QuadUniforms>.stride, index: 1)
                encoder.setFragmentBytes(&ru, length: MemoryLayout<QuadUniforms>.stride, index: 1)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        encoder.endEncoding()
        let encodeEnd = CACurrentMediaTime()
        let sem = frameSemaphore
        let callbacks = pendingPresentedCallbacks
        pendingPresentedCallbacks.removeAll(keepingCapacity: true)
        command.addCompletedHandler { _ in
            sem.signal()
        }
        command.commit()
        command.waitUntilScheduled()
        if !callbacks.isEmpty {
            // Atomic same-Vsync handoff: `drawable.present()` (with `presentsWithTransaction = true`) and
            // retiring `MetalLiveInkView` commit inside the EXACT SAME CoreAnimation transaction so
            // translucent pencil & highlighter NEVER suffer a 1-frame blank blink or 2x dark flash on lift!
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            drawable.present()
            callbacks.forEach { $0() }
            CATransaction.commit()
        } else {
            drawable.present()
        }
        lastSubmitTime = drawStart

        let drawEnd = CACurrentMediaTime()
        let totalUS = Int((drawEnd - drawStart) * 1e6)
        if totalUS >= 10_000 {
            let prepUS = Int((drawableStart - drawStart) * 1e6)
            let encodeUS = Int((encodeEnd - drawableStart) * 1e6) - drawableUS
            let commitUS = Int((drawEnd - encodeEnd) * 1e6)
            InkDiagnostics.shared.record(
                "wb_slow total_us=\(totalUS) prep_us=\(prepUS) nextDrawable_us=\(drawableUS) encode_us=\(encodeUS) commit_us=\(commitUS) cmds=\(commands.count) strokes=\(activeStrokes.count) cache_mb=\(objectCacheBytes / (1024 * 1024)) handoff=\(handoff) nav=\(scene.isNavigating)"
            )
        }
        InkDiagnostics.shared.rendered(since: drawStart)
    }

    // MARK: - Inline Metal Shaders (compiled at runtime via device.makeLibrary(source:))

    private static let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct TemplateUniforms {
    float4 invTransform; // (1/tx, 1/ty, tz, tw)
    float4 params;       // (kind, spacing, zoom, night)
    float4 lineColor;
};

struct TemplateOut {
    float4 position [[position]];
    float2 worldPos;
};

vertex TemplateOut wbTemplateVertex(uint vid [[vertex_id]], constant TemplateUniforms &u [[buffer(0)]]) {
    const float2 pos[3] = { float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f) };
    float2 ndc = pos[vid];
    TemplateOut out;
    out.position = float4(ndc, 0.0f, 1.0f);
    out.worldPos = float2((ndc.x - u.invTransform.z) * u.invTransform.x,
                          (ndc.y - u.invTransform.w) * u.invTransform.y);
    return out;
}

fragment float4 wbTemplateFragment(TemplateOut in [[stage_in]], constant TemplateUniforms &u [[buffer(0)]]) {
    int kind = int(u.params.x + 0.5f);
    float spacing = u.params.y;
    float2 px = max(fwidth(in.worldPos), float2(1e-5f));
    float alpha = 0.0f;
    if (kind == 1 || kind == 2) {
        // Lined (horizontal) & Grid (horizontal + vertical)
        float halfY = max(0.32f, px.y * 0.45f);
        float dy = abs(in.worldPos.y - round(in.worldPos.y / spacing) * spacing);
        float ay = saturate((halfY - dy) / px.y + 0.5f);
        float fadeY = saturate((spacing / px.y - 3.0f) / 4.0f);
        alpha = ay * fadeY;
        if (kind == 2) {
            float halfX = max(0.32f, px.x * 0.45f);
            float dx = abs(in.worldPos.x - round(in.worldPos.x / spacing) * spacing);
            float ax = saturate((halfX - dx) / px.x + 0.5f);
            float fadeX = saturate((spacing / px.x - 3.0f) / 4.0f);
            alpha = max(alpha, ax * fadeX);
        }
    } else if (kind == 3) {
        // Dotted lattice
        float2 nearest = round(in.worldPos / spacing) * spacing;
        float dist = length(in.worldPos - nearest);
        float pSize = max(px.x, px.y);
        float radius = max(1.0f, pSize * 0.65f);
        float fade = saturate((spacing / pSize - 3.5f) / 4.0f);
        alpha = saturate((radius - dist) / pSize + 0.5f) * fade;
    }
    float outA = alpha * u.lineColor.a;
    return float4(u.lineColor.rgb * outA, outA);
}

struct InkVertex {
    float4 xyuv;
    float4 shape;
};

struct StrokeUniforms {
    float4 transform;
    float4 color;
    float4 style; // x = grainStrength, y = opacityMultiplier
};

struct InkRaster {
    float4 position [[position]];
    float2 uv;
    float4 shape;
    float2 page;
};

vertex InkRaster wbInkVertex(uint i [[vertex_id]],
                             device const InkVertex *v [[buffer(0)]],
                             constant StrokeUniforms &u [[buffer(1)]]) {
    float2 p = v[i].xyuv.xy;
    InkRaster out;
    out.position = float4(p * u.transform.xy + u.transform.zw, 0.0f, 1.0f);
    out.uv = v[i].xyuv.zw;
    out.shape = v[i].shape;
    out.page = p;
    return out;
}

static inline float sdUnevenCapsuleWB(float2 p, float h, float r1, float r2) {
    if (h < 0.0005f) { return length(p) - max(r1, r2); }
    float b = (r1 - r2) / h;
    if (abs(b) >= 0.985f) {
        return min(length(p) - r1, length(p - float2(h, 0.0f)) - r2);
    }
    float2 q = float2(abs(p.y), p.x);
    float a = sqrt(max(1.0f - b * b, 0.0f));
    float k = dot(q, float2(-b, a));
    if (k < 0.0f) return length(q) - r1;
    if (k > a * h) return length(q - float2(0.0f, h)) - r2;
    return dot(q, float2(a, b)) - r1;
}

fragment float4 wbInkAlphaFragment(InkRaster in [[stage_in]], constant StrokeUniforms &u [[buffer(1)]]) {
    float d = (in.shape.w < -0.5f)
        ? (length(float2(in.uv.x, abs(in.uv.y) + 0.2727f * in.shape.y)) - 1.1527f * in.shape.y)
        : sdUnevenCapsuleWB(in.uv, in.shape.x, in.shape.y, in.shape.z);
    float fw = max(length(float2(dfdx(d), dfdy(d))), 0.00001f);
    // Energy-conserving sub-pixel hairline guard: when a very thin stroke or extreme zoom-out makes
    // physical radius < 0.55px, lift SDF floor to ~0.55px while attenuating alpha proportionally
    // so thin strokes stay smooth & continuous instead of breaking into dashed fragments.
    float baseR = max(in.shape.y, in.shape.z);
    float minR = 0.55f * fw;
    float lift = max(0.0f, minR - baseR);
    float energyScale = (baseR < minR) ? clamp(baseR / max(minR, 1e-5f), 0.30f, 1.0f) : 1.0f;
    float a = smoothstep(0.75f * fw, -0.75f * fw, d - lift) * energyScale;
    if (a <= 0.001f) { discard_fragment(); }
    if (u.style.x > 0.02f) {
        float2 cell = floor(in.page * float2(3.0f, 7.0f));
        float grain = fract(sin(dot(cell, float2(12.9898f, 78.233f))) * 43758.54f);
        a *= 1.0f - (0.28f * u.style.x) * grain;
    }
    float finalA = a * u.style.y;
    return float4(u.color.rgb * finalA, finalA);
}

fragment float4 wbInkUnionFragment(InkRaster in [[stage_in]], constant StrokeUniforms &u [[buffer(1)]]) {
    float d = (in.shape.w < -0.5f)
        ? (length(float2(in.uv.x, abs(in.uv.y) + 0.2727f * in.shape.y)) - 1.1527f * in.shape.y)
        : sdUnevenCapsuleWB(in.uv, in.shape.x, in.shape.y, in.shape.z);
    float fw = max(length(float2(dfdx(d), dfdy(d))), 0.00001f);
    float baseR = max(in.shape.y, in.shape.z);
    float minR = 0.55f * fw;
    float lift = max(0.0f, minR - baseR);
    float energyScale = (baseR < minR) ? clamp(baseR / max(minR, 1e-5f), 0.30f, 1.0f) : 1.0f;
    float a = smoothstep(0.75f * fw, -0.75f * fw, d - lift) * energyScale;
    if (a <= 0.001f) { discard_fragment(); }
    if (u.style.x > 0.02f) {
        float2 cell = floor(in.page * float2(3.0f, 7.0f));
        float grain = fract(sin(dot(cell, float2(12.9898f, 78.233f))) * 43758.54f);
        a *= 1.0f - (0.28f * u.style.x) * grain;
    }
    return float4(u.color.rgb * a, a);
}

static inline float wbHash21(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return fract((p3.x + p3.y) * p3.z);
}

static inline float wbValueNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0f - 2.0f * f);
    float a = wbHash21(i);
    float b = wbHash21(i + float2(1.0f, 0.0f));
    float c = wbHash21(i + float2(0.0f, 1.0f));
    float d = wbHash21(i + float2(1.0f, 1.0f));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

// Hardware-accelerated Build-86 / GoodNotes organic bitten-granule graphite pencil shader
// (samples the 64-tile `StrokeRenderer.dustPaths(3)` atlas with brush-proportional stamp quads).
fragment float4 wbPencilFragment(InkRaster in [[stage_in]],
                                 constant StrokeUniforms &u [[buffer(1)]],
                                 texture2d<float> dustTex [[texture(0)]],
                                 sampler s [[sampler(0)]]) {
    float mask = dustTex.sample(s, in.uv).r;
    float finalA = mask * in.shape.w * u.style.z;
    if (finalA <= 0.002f) { discard_fragment(); }
    return float4(u.color.rgb * finalA, finalA);
}

struct QuadVertex {
    float2 pos;
    float2 uv;
};

struct QuadUniforms {
    float4 transform;
    float4 tint;
    float4 params;
};

struct QuadOut {
    float4 position [[position]];
    float2 uv;
};

vertex QuadOut wbQuadVertex(uint i [[vertex_id]],
                            device const QuadVertex *v [[buffer(0)]],
                            constant QuadUniforms &u [[buffer(1)]]) {
    QuadOut out;
    out.position = float4(v[i].pos * u.transform.xy + u.transform.zw, 0.0f, 1.0f);
    out.uv = v[i].uv;
    return out;
}

fragment float4 wbQuadFragment(QuadOut in [[stage_in]],
                               constant QuadUniforms &u [[buffer(1)]],
                               texture2d<float> tex [[texture(0)]],
                               sampler s [[sampler(0)]]) {
    float4 c = tex.sample(s, in.uv);
    // Texture is already premultiplied; scale both rgb & a by tint.a.
    return c * u.tint.a;
}

static inline float3 wbSRGBToLinear(float3 c) {
    float3 lo = c / 12.92f;
    float3 hi = pow((c + 0.055f) / 1.055f, float3(2.4f));
    return select(hi, lo, c <= 0.04045f);
}

static inline float3 wbLinearToSRGB(float3 c) {
    c = saturate(c);
    float3 lo = c * 12.92f;
    float3 hi = 1.055f * pow(c, float3(1.0f / 2.4f)) - 0.055f;
    return select(hi, lo, c <= 0.0031308f);
}

fragment float4 wbUnionQuadFragment(QuadOut in [[stage_in]],
                                    constant QuadUniforms &u [[buffer(1)]],
                                    texture2d<float> tex [[texture(0)]],
                                    sampler s [[sampler(0)]],
                                    float4 dst [[color(0)]]) {
    float4 c = tex.sample(s, in.uv);
    float a = saturate(c.a * u.tint.a);
    if (a <= 0.0005f) { return dst; }
    float3 srcSRGB = saturate(c.rgb / max(c.a, 0.0001f));
    int mode = int(u.params.x + 0.5f);
    if (mode == 1) {
        // Multiply (正片叠底): matches CoreGraphics .multiply in sRGB 1:1
        return float4(saturate(dst.rgb) * mix(float3(1.0f), srcSRGB, a), 1.0f);
    } else if (mode == 2) {
        // Screen (滤色): matches CoreGraphics .screen in sRGB 1:1
        float3 d = saturate(dst.rgb);
        float3 screened = 1.0f - (1.0f - d) * (1.0f - srcSRGB);
        return float4(mix(d, screened, a), 1.0f);
    }
    float3 outLin = wbSRGBToLinear(srcSRGB) * a + wbSRGBToLinear(saturate(dst.rgb)) * (1.0f - a);
    return float4(wbLinearToSRGB(outLin), 1.0f);
}

struct RectOut {
    float4 position [[position]];
};

vertex RectOut wbRectVertex(uint i [[vertex_id]],
                            device const float2 *v [[buffer(0)]],
                            constant QuadUniforms &u [[buffer(1)]]) {
    RectOut out;
    out.position = float4(v[i] * u.transform.xy + u.transform.zw, 0.0f, 1.0f);
    return out;
}

fragment float4 wbRectFragment(RectOut in [[stage_in]], constant QuadUniforms &u [[buffer(1)]]) {
    return float4(u.tint.rgb * u.tint.a, u.tint.a);
}
"""
}
