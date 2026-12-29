import UIKit
import Metal
import QuartzCore

/// Shared GPU vertex layout for SDF tapered-capsule strokes (used by both MetalLiveInkView & MetalWhiteboardView).
struct InkGPUVertex {
    var xyuv: SIMD4<Float>
    var shape: SIMD4<Float>
}

final class MetalLiveInkView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }

    private struct Uniforms {
        var transform = SIMD4<Float>()
        var color = SIMD4<Float>()
        var style = SIMD4<Float>()
    }

    private struct QuadVertex {
        var pos: SIMD2<Float>
        var uv: SIMD2<Float>
    }

    private struct QuadUniforms {
        var transform: SIMD4<Float>
        var tint: SIMD4<Float>
    }

    private struct QueuedStroke {
        let id: UUID
        let buffer: MTLBuffer
        let vertexCount: Int
        let isPencil: Bool
        let isTranslucent: Bool
        let r: Float
        let g: Float
        let b: Float
        let alpha: Float
        let grain: Float
    }

    static let sharedResources: (device: MTLDevice, queue: MTLCommandQueue, livePipeline: MTLRenderPipelineState)? = {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        var library = device.makeDefaultLibrary()
        if library?.makeFunction(name: "inkVertex") == nil {
            library = try? device.makeLibrary(source: source, options: nil)
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library?.makeFunction(name: "inkVertex")
        d.fragmentFunction = library?.makeFunction(name: "inkFragment")
        guard d.vertexFunction != nil, d.fragmentFunction != nil else { return nil }
        let target = d.colorAttachments[0]!
        target.pixelFormat = .bgra8Unorm
        // Union coverage within a single stroke, then apply stroke opacity once on the layer.
        target.isBlendingEnabled = true
        target.rgbBlendOperation = .max
        target.alphaBlendOperation = .max
        target.destinationRGBBlendFactor = .one
        target.destinationAlphaBlendFactor = .one
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: d) else { return nil }
        return (device, queue, pipeline)
    }()

    private struct PencilDustLiveCursor {
        var processedPoints = 0
        var next = 0.0
        var index = 0
        var step = 0.0
    }

    private var stream = InkStream()
    private var pencilCursor = PencilDustLiveCursor()
    private var queuedStrokes: [QueuedStroke] = []
    private var committedBuffer: MTLBuffer?
    private var count = 0
    private var tail = [InkGPUVertex]()
    private var lastCommittedPoint: InkPoint?
    private var lastCommittedWidth: Double?
    private var availableTails = [MTLBuffer]()
    private var scratchTextures = [MTLTexture]()
    private var scratchTextureSize: CGSize = .zero
    private var transformVec = SIMD4<Float>()
    private var activeRGB = SIMD3<Float>(0, 0, 0)
    private var activeAlpha: Float = 1.0
    private var activeGrain: Float = 0.0
    private var link: CADisplayLink?
    private var hasPresented = false
    private var frontDrawableIsClean = true
    private var needsEmptyClearPass = false
    private var pendingPresentCallbacks: [() -> Void] = []
    private var isPencilStroke = false
    private var lastPresentTime: CFTimeInterval = 0
    private let frameSemaphore = DispatchSemaphore(value: 3)
    var fallback: (() -> Void)?

    var activeStream: InkStream { stream }

    var hasQueuedOrActiveStrokes: Bool {
        !queuedStrokes.isEmpty || count > 0 || !tail.isEmpty
    }

    var queuedStrokeIDs: Set<UUID> {
        Set(queuedStrokes.map(\.id))
    }

    func hasTranslucentQueuedStroke(in ids: Set<UUID>) -> Bool {
        queuedStrokes.contains { ids.contains($0.id) && ($0.isTranslucent || $0.isPencil) }
    }

    func stopScheduling() {
        link?.invalidate()
        link = nil
    }

    func resetUnsealedActiveStroke() {
        isPencilStroke = false
        committedBuffer = nil
        count = 0
        activeAlpha = 1.0
        activeGrain = 0.0
        stream = InkStream()
        pencilCursor = PencilDustLiveCursor()
        tail.removeAll(keepingCapacity: true)
        lastCommittedPoint = nil
        lastCommittedWidth = nil
    }

    func cancelActiveStroke() {
        let hadActive = count > 0 || !tail.isEmpty
        resetUnsealedActiveStroke()
        guard hadActive else { return }
        if !queuedStrokes.isEmpty {
            presentFrame(allowEmptyClear: false)
        } else {
            stopScheduling()
            needsEmptyClearPass = false
            isHidden = true
            hasPresented = false
            frontDrawableIsClean = true
            scratchTextures.removeAll()
            scratchTextureSize = .zero
        }
    }

    func clear() {
        stopScheduling()
        queuedStrokes.removeAll()
        resetUnsealedActiveStroke()
        needsEmptyClearPass = false
        isHidden = true
        hasPresented = false
        frontDrawableIsClean = true
        scratchTextures.removeAll()
        scratchTextureSize = .zero
    }

    /// 64-tile (8x8 x 128x128 = 1024x1024 r8Unorm, 1 MB) GPU sprite atlas baked directly from
    /// `StrokeRenderer.dustPaths(level: 3)` (the exact Build-86 / GoodNotes organic bitten graphite granules
    /// whose particle size scales 1:1 with brush width `r = width * 0.64`).
    static let sharedPencilDustAtlas: (texture: MTLTexture, sampler: MTLSamplerState)? = {
        guard let (device, _, _) = sharedResources else { return nil }
        let tileSide = 128
        let grid = 8
        let atlasSide = tileSide * grid
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: atlasSide, height: atlasSide, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }

        let paths = StrokeRenderer.dustPaths(level: 3)
        let graySpace = CGColorSpaceCreateDeviceGray()
        var tileBuf = [UInt8](repeating: 0, count: tileSide * tileSide)
        for key in 0..<min(64, paths.count) {
            for idx in tileBuf.indices { tileBuf[idx] = 0 }
            tileBuf.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(data: base, width: tileSide, height: tileSide,
                                          bitsPerComponent: 8, bytesPerRow: tileSide,
                                          space: graySpace, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                let d = CGFloat(tileSide)
                // Match UIKit top-left orientation of `DustAtlas.image(_:)` drawn in `CGRect(x: p.x-r, y: p.y-r, width: 2*r, height: 2*r)`.
                ctx.translateBy(x: 0, y: d)
                ctx.scaleBy(x: 1, y: -1)
                ctx.translateBy(x: d * 0.5, y: d * 0.5)
                ctx.scaleBy(x: d / 1.28, y: d / 1.28)
                ctx.setFillColor(gray: 1.0, alpha: 1.0)
                ctx.addPath(paths[key])
                ctx.fillPath()
            }
            let col = key % grid
            let row = key / grid
            tex.replace(region: MTLRegionMake2D(col * tileSide, row * tileSide, tileSide, tileSide),
                        mipmapLevel: 0, withBytes: tileBuf, bytesPerRow: tileSide)
        }

        let sDesc = MTLSamplerDescriptor()
        sDesc.minFilter = .linear
        sDesc.magFilter = .linear
        sDesc.mipFilter = .notMipmapped
        sDesc.sAddressMode = .clampToEdge
        sDesc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: sDesc) else { return nil }
        return (tex, sampler)
    }()

    /// Computes exact per-stamp key & alpha identical to `StrokeRenderer.drawDust`, and appends a degenerate-separated
    /// triangle-strip quad of half-size `r = width * 0.64` (graphite granule size scales proportionally with brush width!).
    private static func emitPencilDustStamp(_ p: InkPoint, index: Int, stroke: InkStroke, direction: Double? = nil, into out: inout [InkGPUVertex], endTimes: inout [Float]?) {
        let soft = stroke.inkVersion == 9 || stroke.inkVersion == 11
        let f = BrushMath.pencilPressureFactor(for: stroke, pressure: p.pressure)
        let band = soft ? min(4, Int(f * 5)) : min(7, Int(f * 8))
        let profile = BrushMath.pencilAngleProfile(for: stroke, point: p, direction: direction)
        var hash = UInt32(truncatingIfNeeded: index) &+ (stroke.graphiteSeed ?? 0)
        hash = (hash ^ (hash >> 16)) &* 0x7feb352d
        hash = (hash ^ (hash >> 15)) &* 0x846ca68b
        let key = min(63, max(0, band * 8 + Int(hash >> 29)))

        let baseAlpha: Double
        let isGoodNotesPencil = stroke.inkVersion == 11
        let tilt = (stroke.tiltShading ?? true)
            ? BrushMath.clamp(1.0 - p.altitude / (Double.pi / 2), 0, 1) : 0
        let tiltAir = 1.0 - 0.24 * tilt
        if stroke.pencilOpacity != nil || !BrushMath.pencilHasPressure(stroke) {
            let density = BrushMath.clamp(stroke.pencilOpacity ?? 1.0, 0.2, 1.0)
            if !BrushMath.pencilHasPressure(stroke) {
                baseAlpha = (isGoodNotesPencil ? 0.48 : (soft ? 0.56 : 0.68)) * density * tiltAir
            } else if isGoodNotesPencil {
                baseAlpha = (0.11 + 0.44 * pow(f, 1.30)) * density * tiltAir
            } else {
                baseAlpha = (soft ? (0.10 + 0.52 * f) : (0.13 + 0.77 * f)) * density
            }
        } else if isGoodNotesPencil {
            baseAlpha = (0.11 + 0.44 * pow(f, 1.30)) * tiltAir
        } else {
            baseAlpha = soft ? (0.12 + 0.48 * f) : (0.13 + 0.77 * f)
        }
        let finalAlpha = BrushMath.clamp(baseAlpha * profile.alphaScale, 0.04, 0.96)

        let rx = Float(profile.rx), ry = Float(profile.ry)
        let ca = Float(cos(profile.angle)), sa = Float(sin(profile.angle))
        let cx = Float(p.x), cy = Float(p.y)
        let col = Float(key % 8)
        let row = Float(key / 8)
        let u0 = (col * 128.0 + 0.5) / 1024.0
        let u1 = ((col + 1.0) * 128.0 - 0.5) / 1024.0
        let v0 = (row * 128.0 + 0.5) / 1024.0
        let v1 = ((row + 1.0) * 128.0 - 0.5) / 1024.0
        let sh = SIMD4<Float>(0, rx, ry, Float(finalAlpha))

        @inline(__always)
        func corner(_ lx: Float, _ ly: Float, _ u: Float, _ v: Float) -> InkGPUVertex {
            InkGPUVertex(xyuv: SIMD4<Float>(cx + lx * ca - ly * sa, cy + lx * sa + ly * ca, u, v), shape: sh)
        }
        let tl = corner(-rx, -ry, u0, v0)
        let bl = corner(-rx,  ry, u0, v1)
        let tr = corner( rx, -ry, u1, v0)
        let br = corner( rx,  ry, u1, v1)
        out.append(tl)
        out.append(tl)
        out.append(bl)
        out.append(tr)
        out.append(br)
        out.append(br)
        endTimes?.append(Float(p.time))
    }

    /// Walks a complete finished `InkStroke` and builds brush-scaled `drawDust` GPU stamp quads (for `MetalWhiteboardView`).
    static func appendAllPencilDustStamps(for stroke: InkStroke, into out: inout [InkGPUVertex], times: inout [Float]) {
        guard let first = stroke.points.first else { return }
        let level = stroke.inkVersion == 11 ? 3 : (stroke.inkVersion == 8 ? StrokeRenderer.dustTier(for: stroke.baseWidth) : 0)
        let step = max(0.04, stroke.baseWidth * (level == 3 ? 0.25 : (level == 0 ? 0.25 : 0.22)))
        var optTimes: [Float]? = times
        emitPencilDustStamp(first, index: 0, stroke: stroke, into: &out, endTimes: &optTimes)
        var next = step
        var idx = 1
        for i in 1..<stroke.points.count {
            let a = stroke.points[i - 1], b = stroke.points[i]
            let dx = b.x - a.x, dy = b.y - a.y
            let length = hypot(dx, dy)
            guard length > 0, length.isFinite else { continue }
            while next <= length {
                let t = next / length
                let sample = InkPoint(
                    x: a.x + dx * t,
                    y: a.y + dy * t,
                    pressure: a.pressure + (b.pressure - a.pressure) * t,
                    altitude: a.altitude + (b.altitude - a.altitude) * t,
                    azimuth: a.azimuth + (b.azimuth - a.azimuth) * t,
                    time: a.time + (b.time - a.time) * t
                )
                emitPencilDustStamp(sample, index: idx, stroke: stroke, direction: atan2(dy, dx), into: &out, endTimes: &optTimes)
                next += step
                idx += 1
            }
            next -= length
        }
        if let updated = optTimes { times = updated }
    }

    /// Deterministic paper-grain seed offset shared identically by MetalLiveInkView & MetalWhiteboardView.
    static func pencilSeedOffset(for stroke: InkStroke) -> SIMD2<Float> {
        let seed = stroke.graphiteSeed ?? 0
        let ox = Float(seed & 0xFFFF) * 0.037
        let oy = Float((seed >> 16) & 0xFFFF) * 0.037
        return SIMD2<Float>(ox, oy)
    }

    /// Per-segment GoodNotes-calibrated graphite density weight (pressure + tilt airy relief) stored in `shape.w`.
    static func pencilAlphaWeight(for stroke: InkStroke, pressure: Double, altitude: Double = .pi / 2) -> Float {
        let tilt = (stroke.tiltShading ?? true)
            ? BrushMath.clamp(1.0 - altitude / (Double.pi / 2), 0, 1) : 0
        let tiltAir = 1.0 - 0.26 * tilt
        if !BrushMath.pencilHasPressure(stroke) {
            return Float(BrushMath.clamp(0.62 * tiltAir, 0.08, 0.74))
        }
        let f = BrushMath.pencilPressureFactor(for: stroke, pressure: pressure)
        return Float(BrushMath.clamp((0.11 + 0.65 * pow(f, 1.22)) * tiltAir, 0.06, 0.78))
    }

    /// Collapses collinear sub-0.35pt micro-segments emitted during slow drawing into clean tapered capsules,
    /// eliminating micro-capsule SDF seams/splits during slow calligraphy strokes while staying 1:1 with lifted ink.
    static func simplifyLiveCapsules(_ points: [InkPoint], _ widths: [Double], baseWidth: Double) -> ([InkPoint], [Double]) {
        guard points.count > 2, points.count == widths.count else { return (points, widths) }
        // Tight curve-preserving tolerances: merge only slow-draw sub-pixel jitter capsules while
        // keeping live calligraphy & highlighter curves 1:1 smooth with the final committed stroke.
        let posTol = max(0.015, min(0.045, baseWidth * 0.008))
        let widthTol = max(0.015, baseWidth * 0.012)
        let maxLen = max(1.6, baseWidth * 0.85)
        var outPts = [InkPoint]()
        var outW = [Double]()
        outPts.reserveCapacity(points.count / 2 + 2)
        outW.reserveCapacity(widths.count / 2 + 2)
        var anchor = 0
        outPts.append(points[0])
        outW.append(widths[0])
        var i = 1
        let lastIdx = points.count - 1
        while i < lastIdx {
            let a = points[anchor]
            let wa = widths[anchor]
            var best = i
            var j = i + 1
            while j <= lastIdx {
                let b = points[j]
                let wb = widths[j]
                let dx = b.x - a.x
                let dy = b.y - a.y
                let segLen = hypot(dx, dy)
                if segLen > maxLen { break }
                var ok = true
                if segLen > 1e-5 {
                    let invLen = 1.0 / segLen
                    for k in (anchor + 1)..<j {
                        let pk = points[k]
                        let t = BrushMath.clamp(((pk.x - a.x) * dx + (pk.y - a.y) * dy) * (invLen * invLen), 0, 1)
                        let px = a.x + dx * t
                        let py = a.y + dy * t
                        if hypot(pk.x - px, pk.y - py) > posTol { ok = false; break }
                        let wk = wa + (wb - wa) * t
                        if abs(widths[k] - wk) > widthTol { ok = false; break }
                    }
                } else {
                    for k in (anchor + 1)..<j {
                        if abs(widths[k] - wa) > widthTol { ok = false; break }
                    }
                }
                if ok {
                    best = j
                    j += 1
                } else {
                    break
                }
            }
            outPts.append(points[best])
            outW.append(widths[best])
            anchor = best
            i = best + 1
        }
        if anchor < lastIdx {
            outPts.append(points[lastIdx])
            outW.append(widths[lastIdx])
        }
        return (outPts, outW)
    }

    /// Builds degenerate-separated triangle-strip quads for variable-width round-ended tapered capsules.
    static func appendCapsules(_ points: [InkPoint], _ widths: [Double], padding: Double,
                               strokeForPencilWeight: InkStroke? = nil, into out: inout [InkGPUVertex]) {
        guard !points.isEmpty else { return }
        let segCount = max(1, points.count - 1)
        out.reserveCapacity(out.count + segCount * 6)
        for i in 0..<segCount {
            let j = min(i + 1, points.count - 1)
            let a = points[i], b = points[j]
            let dx = b.x - a.x, dy = b.y - a.y
            let len = hypot(dx, dy)
            let c = len > 1e-6 ? dx / len : 1.0
            let s = len > 1e-6 ? dy / len : 0.0
            let wi = i < widths.count ? widths[i] : widths.last ?? 1.0
            let wj = j < widths.count ? widths[j] : wi
            let r = max(wi, wj) * 0.5 + padding
            let weight: Float = strokeForPencilWeight.map {
                pencilAlphaWeight(for: $0, pressure: 0.5 * (a.pressure + b.pressure), altitude: 0.5 * (a.altitude + b.altitude))
            } ?? 0
            let shape = SIMD4<Float>(Float(len), Float(wi * 0.5), Float(wj * 0.5), weight)
            @inline(__always)
            func vertex(_ x: Double, _ y: Double) -> InkGPUVertex {
                InkGPUVertex(
                    xyuv: SIMD4<Float>(Float(a.x + c * x - s * y), Float(a.y + s * x + c * y), Float(x), Float(y)),
                    shape: shape
                )
            }
            let first = vertex(-r, -r)
            let last = vertex(len + r, r)
            // Degenerate triangles separate adjacent round-ended segments.
            out.append(first)
            out.append(first)
            out.append(vertex(-r, r))
            out.append(vertex(len + r, -r))
            out.append(last)
            out.append(last)
        }
    }

    /// Affine-transformed oriented elliptical uneven capsules for `.calligraphyBrush`.
    /// Maps each segment into nib-stretched space (rotate by -theta, scale minor axis by 1/aspect)
    /// so the existing `sdUnevenCapsule` SDF shader renders exact swept oriented-ellipse calligraphy
    /// strokes with 1:1 Apple Pencil Pro barrel roll (`rollAngle`) rotation and exact dfdx/dfdy AA!
    static func appendAnisotropicCapsules(_ points: [InkPoint], _ widths: [Double], aspect: Double,
                                          padding: Double, emitStartCap: Bool = true, into out: inout [InkGPUVertex]) {
        let k = BrushMath.clamp(aspect, 0.18, 1.0)
        if k >= 0.99 {
            appendCapsules(points, widths, padding: padding, strokeForPencilWeight: nil, into: &out)
            return
        }
        guard !points.isEmpty else { return }
        let padStretched = padding / k
        if emitStartCap, let firstPt = points.first {
            let r0 = (widths.first ?? 1.0) * 0.5
            let th0 = firstPt.azimuth
            let ct = cos(th0), st = sin(th0)
            let padX = max(padding, r0 * 0.14)
            let rx = r0 * 1.12 + padX
            let ry = r0 * 0.90 + padStretched
            let shape0 = SIMD4<Float>(0, Float(r0), Float(r0), -1.0)
            @inline(__always)
            func capVertex(_ lx: Double, _ ly: Double) -> InkGPUVertex {
                let ny = ly * k
                let wx = firstPt.x + lx * ct - ny * st
                let wy = firstPt.y + lx * st + ny * ct
                return InkGPUVertex(xyuv: SIMD4<Float>(Float(wx), Float(wy), Float(lx), Float(ly)), shape: shape0)
            }
            let first = capVertex(-rx, -ry)
            let last = capVertex(rx, ry)
            out.append(first)
            out.append(first)
            out.append(capVertex(-rx, ry))
            out.append(capVertex(rx, -ry))
            out.append(last)
            out.append(last)
        }
        guard points.count >= 2 else { return }
        let segCount = points.count - 1
        out.reserveCapacity(out.count + segCount * 6)
        for i in 0..<segCount {
            let j = min(i + 1, points.count - 1)
            let a = points[i], b = points[j]
            let wi = i < widths.count ? widths[i] : widths.last ?? 1.0
            let wj = j < widths.count ? widths[j] : wi
            let r1 = wi * 0.5
            let r2 = wj * 0.5
            let th = atan2(sin(a.azimuth) + sin(b.azimuth), cos(a.azimuth) + cos(b.azimuth))
            let ct = cos(th), st = sin(th)
            let dx = b.x - a.x, dy = b.y - a.y
            // Segment vector in nib-stretched space
            let sx = dx * ct + dy * st
            let sy = (-dx * st + dy * ct) / k
            let h = hypot(sx, sy)
            let ux = h > 1e-6 ? sx / h : 1.0
            let uy = h > 1e-6 ? sy / h : 0.0
            let r = max(r1, r2) + padStretched
            let shape = SIMD4<Float>(Float(h), Float(r1), Float(r2), 0)
            @inline(__always)
            func vertex(_ lx: Double, _ ly: Double) -> InkGPUVertex {
                let nx = lx * ux - ly * uy
                let ny = (lx * uy + ly * ux) * k
                let wx = a.x + nx * ct - ny * st
                let wy = a.y + nx * st + ny * ct
                return InkGPUVertex(
                    xyuv: SIMD4<Float>(Float(wx), Float(wy), Float(lx), Float(ly)),
                    shape: shape
                )
            }
            let first = vertex(-r, -r)
            let last = vertex(h + r, r)
            out.append(first)
            out.append(first)
            out.append(vertex(-r, r))
            out.append(vertex(h + r, -r))
            out.append(last)
            out.append(last)
        }
    }

    /// Extracts flat RGB + effective stroke alpha for any brush (safe even for CGPattern-backed brushes like InkFeather).
    static func resolvedRGBA(for stroke: InkStroke, layerOpacity: CGFloat = 1.0) -> (r: Float, g: Float, b: Float, a: CGFloat) {
        let base = UIColor(hex: stroke.colorHex)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, baseA: CGFloat = 1
        if !base.getRed(&r, green: &g, blue: &b, alpha: &baseA) {
            var white: CGFloat = 0
            if base.getWhite(&white, alpha: &baseA) {
                r = white; g = white; b = white
            }
        }
        let strokeAlpha: CGFloat
        switch stroke.tool {
        case .highlighter:
            strokeAlpha = stroke.highlighterOpacity ?? 0.38
        case .ballpoint:
            strokeAlpha = 0.96
        case .pencil:
            strokeAlpha = CGFloat(BrushMath.clamp(stroke.pencilOpacity ?? 1.0, 0.2, 1.0))
        case .inkFeather:
            if stroke.inkVersion == 6 {
                let density = BrushMath.clamp(stroke.flowInkDensity ?? 0.89, 0, 1)
                strokeAlpha = CGFloat(0.55 + 0.45 * density)
            } else {
                let density = BrushMath.clamp(stroke.flowInkDensity ?? 0.65, 0, 1)
                let tiltShade = BrushMath.clamp(stroke.flowTiltShade ?? 0.68, 0, 1)
                let sampleAlt = stroke.points.isEmpty
                    ? (Double.pi / 2)
                    : stroke.points.reduce(0.0) { $0 + $1.altitude } / Double(stroke.points.count)
                let sampleP = stroke.points.first?.pressure ?? 0.25
                strokeAlpha = CGFloat(FlowBezier.featherAlpha(pressure: sampleP, altitude: sampleAlt,
                                                              inkDensity: density, tiltShade: tiltShade))
            }
        default:
            strokeAlpha = 1.0
        }
        return (Float(r), Float(g), Float(b), strokeAlpha * baseA * layerOpacity)
    }

    var currentTransformVec: SIMD4<Float> { transformVec }

    func debugGeometrySummary() -> (frame: CGRect, bounds: CGRect, drawable: CGSize, scale: CGFloat, opaque: Bool, sync: Bool, tx: SIMD4<Float>) {
        (frame, bounds, metal.drawableSize, metal.contentsScale, metal.isOpaque, metal.presentsWithTransaction, transformVec)
    }

    private func configureGeometry(area: CGRect, density: CGFloat, origin: CGPoint, sx: CGFloat, sy: CGFloat, device: MTLDevice) -> Bool {
        guard !area.isEmpty, area.width > 0.5, area.height > 0.5 else { return false }
        let clampedDensity = min(density, 4096.0 / max(area.width, area.height, 1.0))
        guard clampedDensity > 0.1 else { return false }

        if metal.device == nil {
            metal.device = device
            metal.isOpaque = false
            metal.contentsGravity = .resize
            metal.maximumDrawableCount = 3
            metal.presentsWithTransaction = false
            metal.framebufferOnly = true
            metal.pixelFormat = .bgra8Unorm
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }
        if alpha != 1.0 { alpha = 1.0 }
        if metal.contentsScale != clampedDensity { metal.contentsScale = clampedDensity }
        if frame != area { frame = area }
        let size = CGSize(width: max(1, ceil(area.width * clampedDensity)),
                          height: max(1, ceil(area.height * clampedDensity)))
        if metal.drawableSize != size { metal.drawableSize = size }

        // CAMetalLayer maps [-1, +1] NDC across the full `frame = area` bounds regardless of integer pixel ceiling.
        // Using exact `area.width` / `area.height` aligns live Metal ink 0.00px with `staticInkLayer` & `MetalWhiteboardView`.
        let mapW = max(0.5, area.width)
        let mapH = max(0.5, area.height)
        transformVec = SIMD4<Float>(
            Float(2 * sx / mapW),
            Float(-2 * sy / mapH),
            Float(2 * (origin.x - area.minX) / mapW - 1),
            Float(1 - 2 * (origin.y - area.minY) / mapH)
        )
        return true
    }

    func updateViewport(area: CGRect, density: CGFloat, origin: CGPoint, sx: CGFloat, sy: CGFloat) {
        guard hasQueuedOrActiveStrokes, let (device, _, _) = Self.sharedResources else { return }
        guard configureGeometry(area: area, density: density, origin: origin, sx: sx, sy: sy, device: device) else { return }
        presentFrame(allowEmptyClear: false)
    }

    @discardableResult
    private func buildActiveVertices(_ stroke: InkStroke, predictions: [InkPoint], area: CGRect, density: CGFloat,
                                     origin: CGPoint, sx: CGFloat, sy: CGFloat, layerOpacity: CGFloat, device: MTLDevice) -> Bool {
        guard configureGeometry(area: area, density: density, origin: origin, sx: sx, sy: sy, device: device) else { return false }
        let clampedDensity = min(density, 4096.0 / max(area.width, area.height, 1.0))

        let rgba = Self.resolvedRGBA(for: stroke, layerOpacity: layerOpacity)
        isPencilStroke = (stroke.tool == .pencil)
        activeRGB = SIMD3<Float>(rgba.r, rgba.g, rgba.b)
        activeAlpha = Float(isPencilStroke ? layerOpacity : rgba.a)
        if stroke.tool == .inkFeather {
            activeGrain = Float(BrushMath.clamp(stroke.flowFeatherGrain ?? (stroke.inkVersion == 6 ? 0.44 : 0.35), 0, 1))
        } else {
            activeGrain = 0.0
        }

        let padding = Double(2.25 / max(clampedDensity * min(sx, sy), 0.01))
        var added = [InkGPUVertex]()
        tail.removeAll(keepingCapacity: true)
        if isPencilStroke {
            let level = stroke.inkVersion == 11 ? 3 : (stroke.inkVersion == 8 ? StrokeRenderer.dustTier(for: stroke.baseWidth) : 0)
            let step = max(0.04, stroke.baseWidth * (level == 3 ? 0.25 : (level == 0 ? 0.25 : 0.22)))
            if pencilCursor.processedPoints == 0 || abs(pencilCursor.step - step) > 1e-6 || stroke.points.count < pencilCursor.processedPoints {
                pencilCursor = PencilDustLiveCursor(processedPoints: 0, next: step, index: 1, step: step)
                count = 0
            }
            var noTimes: [Float]? = nil
            if pencilCursor.processedPoints == 0, let first = stroke.points.first {
                Self.emitPencilDustStamp(first, index: 0, stroke: stroke, into: &added, endTimes: &noTimes)
                pencilCursor.processedPoints = 1
            }
            while pencilCursor.processedPoints < stroke.points.count {
                let i = pencilCursor.processedPoints
                let a = stroke.points[i - 1], b = stroke.points[i]
                let dx = b.x - a.x, dy = b.y - a.y
                let length = hypot(dx, dy)
                if length > 0 && length.isFinite {
                    while pencilCursor.next <= length {
                        let t = pencilCursor.next / length
                        let sample = InkPoint(
                            x: a.x + dx * t, y: a.y + dy * t,
                            pressure: a.pressure + (b.pressure - a.pressure) * t,
                            altitude: a.altitude + (b.altitude - a.altitude) * t,
                            azimuth: a.azimuth + (b.azimuth - a.azimuth) * t,
                            time: a.time + (b.time - a.time) * t
                        )
                        Self.emitPencilDustStamp(sample, index: pencilCursor.index, stroke: stroke, direction: atan2(dy, dx), into: &added, endTimes: &noTimes)
                        pencilCursor.next += step
                        pencilCursor.index += 1
                    }
                    pencilCursor.next -= length
                }
                pencilCursor.processedPoints += 1
            }
            if !predictions.isEmpty, var prev = stroke.points.last {
                var predNext = pencilCursor.next
                var predIdx = pencilCursor.index
                for b in predictions {
                    let dx = b.x - prev.x, dy = b.y - prev.y
                    let length = hypot(dx, dy)
                    if length > 0 && length.isFinite {
                        while predNext <= length {
                            let t = predNext / length
                            let sample = InkPoint(
                                x: prev.x + dx * t, y: prev.y + dy * t,
                                pressure: prev.pressure + (b.pressure - prev.pressure) * t,
                                altitude: prev.altitude + (b.altitude - prev.altitude) * t,
                                azimuth: prev.azimuth + (b.azimuth - prev.azimuth) * t,
                                time: prev.time + (b.time - prev.time) * t
                            )
                            Self.emitPencilDustStamp(sample, index: predIdx, stroke: stroke, direction: atan2(dy, dx), into: &tail, endTimes: &noTimes)
                            predNext += step
                            predIdx += 1
                        }
                        predNext -= length
                    }
                    prev = b
                }
            }
        } else {
            let bw = stroke.baseWidth
            let calAspect = BrushMath.calligraphyAspect(for: stroke)
            stream.mesh(stroke, predictions: predictions, append: { points, widths in
                var (sp, sw) = Self.simplifyLiveCapsules(points, widths, baseWidth: bw)
                if let prevPt = self.lastCommittedPoint, let prevW = self.lastCommittedWidth,
                   let firstPt = sp.first, hypot(firstPt.x - prevPt.x, firstPt.y - prevPt.y) > 1e-4 {
                    sp.insert(prevPt, at: 0)
                    sw.insert(prevW, at: 0)
                }
                if let lastPt = sp.last, let lastW = sw.last {
                    self.lastCommittedPoint = lastPt
                    self.lastCommittedWidth = lastW
                }
                let isStart = (self.count == 0 && added.isEmpty)
                if calAspect < 0.99 {
                    Self.appendAnisotropicCapsules(sp, sw, aspect: calAspect, padding: padding, emitStartCap: isStart, into: &added)
                } else {
                    Self.appendCapsules(sp, sw, padding: padding, strokeForPencilWeight: nil, into: &added)
                }
            }, tail: { points, widths in
                var (sp, sw) = Self.simplifyLiveCapsules(points, widths, baseWidth: bw)
                if let prevPt = self.lastCommittedPoint, let prevW = self.lastCommittedWidth,
                   let firstPt = sp.first, hypot(firstPt.x - prevPt.x, firstPt.y - prevPt.y) > 1e-4 {
                    sp.insert(prevPt, at: 0)
                    sw.insert(prevW, at: 0)
                }
                let isStart = (self.count == 0 && added.isEmpty)
                if calAspect < 0.99 {
                    Self.appendAnisotropicCapsules(sp, sw, aspect: calAspect, padding: padding, emitStartCap: isStart, into: &self.tail)
                } else {
                    Self.appendCapsules(sp, sw, padding: padding, strokeForPencilWeight: nil, into: &self.tail)
                }
            })
        }
        if !added.isEmpty {
            let bytes = count * MemoryLayout<InkGPUVertex>.stride
            let needed = bytes + added.count * MemoryLayout<InkGPUVertex>.stride
            if needed > (committedBuffer?.length ?? 0) {
                guard let next = device.makeBuffer(length: max(65536, needed * 2), options: .storageModeShared) else { return false }
                if let old = committedBuffer, bytes > 0 {
                    memcpy(next.contents(), old.contents(), bytes)
                }
                committedBuffer = next
            }
            added.withUnsafeBytes { raw in
                committedBuffer!.contents().advanced(by: bytes).copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
            count += added.count
        }
        return true
    }

    func update(_ stroke: InkStroke, predictions: [InkPoint], area: CGRect, density: CGFloat,
                origin: CGPoint, sx: CGFloat, sy: CGFloat, layerOpacity: CGFloat = 1.0) -> Bool {
        guard let (device, _, _) = Self.sharedResources else { return false }
        guard buildActiveVertices(stroke, predictions: predictions, area: area, density: density,
                                  origin: origin, sx: sx, sy: sy, layerOpacity: layerOpacity, device: device) else {
            return false
        }
        needsEmptyClearPass = false
        let hz = Double(max(60, window?.screen.maximumFramesPerSecond ?? 60))
        let minInterval = 0.55 / hz
        let now = CACurrentMediaTime()
        if !hasPresented || isHidden || (now - lastPresentTime) >= minInterval {
            presentFrame(allowEmptyClear: false, syncWithTransaction: false)
        } else {
            scheduleDisplayLink()
        }
        return true
    }

    @discardableResult
    func sealActiveStroke(id: UUID, finalStroke: InkStroke?, area: CGRect, density: CGFloat,
                          origin: CGPoint, sx: CGFloat, sy: CGFloat, layerOpacity: CGFloat,
                          syncWithTransaction: Bool = false) -> Bool {
        guard let (device, _, _) = Self.sharedResources else { return false }
        if let finalStroke, !finalStroke.points.isEmpty {
            // Rebuild once from the committed `finalStroke` so any behind-tip stabilization smoothing
            // or final end-chunk taper matches MetalWhiteboardView & staticInkLayer 1:1 with zero shift.
            resetUnsealedActiveStroke()
            _ = buildActiveVertices(finalStroke, predictions: [], area: area, density: density,
                                    origin: origin, sx: sx, sy: sy, layerOpacity: layerOpacity, device: device)
        }
        let totalVertices = count + tail.count
        guard totalVertices > 0 else {
            resetUnsealedActiveStroke()
            return false
        }
        let stride = MemoryLayout<InkGPUVertex>.stride
        let totalBytes = totalVertices * stride
        let sealedBuffer: MTLBuffer
        if tail.isEmpty, let existing = committedBuffer {
            sealedBuffer = existing
        } else {
            guard let buf = device.makeBuffer(length: max(4096, totalBytes), options: .storageModeShared) else {
                resetUnsealedActiveStroke()
                return false
            }
            let committedBytes = count * stride
            if let existing = committedBuffer, committedBytes > 0 {
                memcpy(buf.contents(), existing.contents(), committedBytes)
            }
            if !tail.isEmpty {
                tail.withUnsafeBytes { raw in
                    buf.contents().advanced(by: committedBytes).copyMemory(from: raw.baseAddress!, byteCount: raw.count)
                }
            }
            sealedBuffer = buf
        }
        queuedStrokes.removeAll { $0.id == id }
        let entry = QueuedStroke(
            id: id,
            buffer: sealedBuffer,
            vertexCount: totalVertices,
            isPencil: isPencilStroke,
            isTranslucent: !isPencilStroke && activeAlpha < 0.995,
            r: activeRGB.x,
            g: activeRGB.y,
            b: activeRGB.z,
            alpha: activeAlpha,
            grain: activeGrain
        )
        queuedStrokes.append(entry)
        resetUnsealedActiveStroke()
        needsEmptyClearPass = false
        presentFrame(allowEmptyClear: false, syncWithTransaction: syncWithTransaction)
        return true
    }

    func retireStrokes(_ ids: Set<UUID>, syncWithTransaction: Bool = false, onPresented: (() -> Void)? = nil) {
        if let onPresented {
            pendingPresentCallbacks.append(onPresented)
        }
        let before = queuedStrokes.count
        if !ids.isEmpty {
            queuedStrokes.removeAll { ids.contains($0.id) }
        }
        let changed = queuedStrokes.count != before
        guard changed || onPresented != nil else { return }
        if hasQueuedOrActiveStrokes {
            needsEmptyClearPass = false
            presentFrame(allowEmptyClear: false, syncWithTransaction: syncWithTransaction)
        } else {
            // Synchronously hide inside the caller's CATransaction (zero 1-2 frame double-alpha flash
            // against staticInkLayer / MetalWhiteboardView, and release private scratch textures immediately).
            stopScheduling()
            needsEmptyClearPass = false
            isHidden = true
            hasPresented = false
            frontDrawableIsClean = true
            scratchTextures.removeAll()
            scratchTextureSize = .zero
            let cbs = pendingPresentCallbacks
            pendingPresentCallbacks.removeAll()
            cbs.forEach { $0() }
        }
    }

    func pruneQueuedStrokes(keeping validIDs: Set<UUID>) {
        guard !queuedStrokes.isEmpty else { return }
        let dead = Set(queuedStrokes.compactMap { validIDs.contains($0.id) ? nil : $0.id })
        if !dead.isEmpty {
            retireStrokes(dead)
        }
    }

    private func scratchTexture(at slot: Int, size: CGSize, device: MTLDevice) -> MTLTexture? {
        let w = max(1, Int(size.width))
        let h = max(1, Int(size.height))
        if scratchTextureSize != CGSize(width: w, height: h) {
            scratchTextures.removeAll()
            scratchTextureSize = CGSize(width: w, height: h)
        }
        while scratchTextures.count <= slot {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            scratchTextures.append(tex)
        }
        return scratchTextures[slot]
    }

    private func scheduleDisplayLink() {
        guard link == nil else { return }
        let tick = CADisplayLink(target: self, selector: #selector(handleDisplayLinkTick))
        let hz = Float(window?.screen.maximumFramesPerSecond ?? 60)
        tick.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, hz), maximum: hz, preferred: hz)
        tick.add(to: .main, forMode: .common)
        link = tick
    }

    private var requiresTransactionSync: Bool {
        guard let win = window else { return false }
        let screenBounds = win.screen.bounds
        let winFrame = win.convert(win.bounds, to: win.screen.coordinateSpace)
        return abs(winFrame.minX - screenBounds.minX) > 0.5
            || abs(winFrame.minY - screenBounds.minY) > 0.5
            || abs(winFrame.width - screenBounds.width) > 0.5
            || abs(winFrame.height - screenBounds.height) > 0.5
    }

    @objc private func handleDisplayLinkTick() {
        presentFrame(allowEmptyClear: needsEmptyClearPass)
    }

    private func presentFrame(allowEmptyClear: Bool = false, syncWithTransaction: Bool = false) {
        link?.invalidate()
        link = nil
        let effectiveSync = syncWithTransaction || requiresTransactionSync
        let hasActive = (count > 0 || !tail.isEmpty)
        let hasContent = !queuedStrokes.isEmpty || hasActive
        let doEmptyClear = !hasContent && (allowEmptyClear || needsEmptyClearPass)
        guard hasContent || doEmptyClear else {
            if !pendingPresentCallbacks.isEmpty {
                let cbs = pendingPresentCallbacks
                pendingPresentCallbacks.removeAll()
                cbs.forEach { $0() }
            }
            return
        }
        guard let (device, queue, unionPipeline) = Self.sharedResources else {
            queuedStrokes.removeAll()
            resetUnsealedActiveStroke()
            isHidden = true
            let cbs = pendingPresentCallbacks
            pendingPresentCallbacks.removeAll()
            cbs.forEach { $0() }
            fallback?()
            return
        }
        // For CATransaction-bound handoff/unhide frames, wait briefly so the atomic swap never drops;
        // for continuous 120Hz writing frames, remain strictly non-blocking!
        let waitDeadline: DispatchTime = syncWithTransaction ? (.now() + .milliseconds(16)) : .now()
        guard frameSemaphore.wait(timeout: waitDeadline) == .success else {
            if doEmptyClear { needsEmptyClearPass = true }
            scheduleDisplayLink()
            return
        }
        if metal.presentsWithTransaction != effectiveSync {
            metal.presentsWithTransaction = effectiveSync
        }
        guard let drawable = metal.nextDrawable() else {
            frameSemaphore.signal()
            if doEmptyClear { needsEmptyClearPass = true }
            scheduleDisplayLink()
            return
        }
        guard let command = queue.makeCommandBuffer() else {
            frameSemaphore.signal()
            clear()
            fallback?()
            return
        }

        var rentedTailBuffer: MTLBuffer?
        let activeNeedsUnion = hasActive && !isPencilStroke
        var scratchSlotByQueuedIndex = [Int: Int]()
        var activeScratchSlot: Int?
        var nextScratchSlot = 0
        let targetSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)

        if hasContent, Self.quadPipeline != nil {
            for (idx, q) in queuedStrokes.enumerated() where !q.isPencil && (q.isTranslucent || nextScratchSlot < 4) {
                guard let tex = scratchTexture(at: nextScratchSlot, size: targetSize, device: device) else { continue }
                let sPass = MTLRenderPassDescriptor()
                sPass.colorAttachments[0].texture = tex
                sPass.colorAttachments[0].loadAction = .clear
                sPass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                sPass.colorAttachments[0].storeAction = .store
                if let sEnc = command.makeRenderCommandEncoder(descriptor: sPass) {
                    sEnc.setRenderPipelineState(unionPipeline)
                    var u = Uniforms(
                        transform: transformVec,
                        color: SIMD4<Float>(q.r, q.g, q.b, 1.0),
                        style: SIMD4<Float>(q.grain, 1.0, 0, 0)
                    )
                    sEnc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                    sEnc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                    sEnc.setVertexBuffer(q.buffer, offset: 0, index: 0)
                    sEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: q.vertexCount)
                    sEnc.endEncoding()
                    scratchSlotByQueuedIndex[idx] = nextScratchSlot
                    nextScratchSlot += 1
                }
            }
            if activeNeedsUnion, let tex = scratchTexture(at: nextScratchSlot, size: targetSize, device: device) {
                let sPass = MTLRenderPassDescriptor()
                sPass.colorAttachments[0].texture = tex
                sPass.colorAttachments[0].loadAction = .clear
                sPass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                sPass.colorAttachments[0].storeAction = .store
                if let sEnc = command.makeRenderCommandEncoder(descriptor: sPass) {
                    sEnc.setRenderPipelineState(unionPipeline)
                    var u = Uniforms(
                        transform: transformVec,
                        color: SIMD4<Float>(activeRGB.x, activeRGB.y, activeRGB.z, 1.0),
                        style: SIMD4<Float>(activeGrain, 1.0, 0, 0)
                    )
                    sEnc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                    sEnc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                    if let committedBuffer, count > 0 {
                        sEnc.setVertexBuffer(committedBuffer, offset: 0, index: 0)
                        sEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: count)
                    }
                    if !tail.isEmpty {
                        let bytes = tail.count * MemoryLayout<InkGPUVertex>.stride
                        if bytes < 4096 {
                            tail.withUnsafeBytes { sEnc.setVertexBytes($0.baseAddress!, length: bytes, index: 0) }
                            sEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: tail.count)
                        } else {
                            let slot = availableTails.firstIndex { $0.length >= bytes }
                            if let buffer = slot.map({ availableTails.remove(at: $0) }) ??
                                device.makeBuffer(length: max(32768, bytes), options: .storageModeShared) {
                                tail.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
                                sEnc.setVertexBuffer(buffer, offset: 0, index: 0)
                                sEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: tail.count)
                                rentedTailBuffer = buffer
                            }
                        }
                    }
                    sEnc.endEncoding()
                    activeScratchSlot = nextScratchSlot
                    nextScratchSlot += 1
                }
            }
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            frameSemaphore.signal()
            clear()
            fallback?()
            return
        }

        if hasContent {
            let alphaPipe = Self.alphaStrokePipeline ?? unionPipeline
            let pencilPipe = Self.pencilPipeline ?? alphaPipe
            let pencilAtlas = Self.sharedPencilDustAtlas
            let fullNDCQuad: [QuadVertex] = [
                QuadVertex(pos: SIMD2<Float>(-1, -1), uv: SIMD2<Float>(0, 1)),
                QuadVertex(pos: SIMD2<Float>( 1, -1), uv: SIMD2<Float>(1, 1)),
                QuadVertex(pos: SIMD2<Float>(-1,  1), uv: SIMD2<Float>(0, 0)),
                QuadVertex(pos: SIMD2<Float>( 1,  1), uv: SIMD2<Float>(1, 0))
            ]
            let identityVec = SIMD4<Float>(1, 1, 0, 0)
            var currentPipeTag = 0 // 1=alphaStroke, 2=pencil, 3=quad

            for (idx, q) in queuedStrokes.enumerated() {
                if let slot = scratchSlotByQueuedIndex[idx],
                   slot < scratchTextures.count,
                   let qPipe = Self.quadPipeline,
                   let qSamp = Self.quadSampler {
                    if currentPipeTag != 3 {
                        encoder.setRenderPipelineState(qPipe)
                        encoder.setFragmentSamplerState(qSamp, index: 0)
                        currentPipeTag = 3
                    }
                    var qu = QuadUniforms(transform: identityVec, tint: SIMD4<Float>(1, 1, 1, q.alpha))
                    encoder.setVertexBytes(fullNDCQuad, length: MemoryLayout<QuadVertex>.stride * 4, index: 0)
                    encoder.setVertexBytes(&qu, length: MemoryLayout<QuadUniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&qu, length: MemoryLayout<QuadUniforms>.stride, index: 1)
                    encoder.setFragmentTexture(scratchTextures[slot], index: 0)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                } else {
                    let wantTag = q.isPencil ? 2 : 1
                    if currentPipeTag != wantTag {
                        encoder.setRenderPipelineState(q.isPencil ? pencilPipe : alphaPipe)
                        if q.isPencil, let pencilAtlas {
                            encoder.setFragmentTexture(pencilAtlas.texture, index: 0)
                            encoder.setFragmentSamplerState(pencilAtlas.sampler, index: 0)
                        }
                        currentPipeTag = wantTag
                    }
                    var u = Uniforms(
                        transform: transformVec,
                        color: SIMD4<Float>(q.r, q.g, q.b, 1.0),
                        style: q.isPencil
                            ? SIMD4<Float>(0, 0, q.alpha, 0)
                            : SIMD4<Float>(q.grain, q.alpha, 0, 0)
                    )
                    encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(q.buffer, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: q.vertexCount)
                }
            }

            if hasActive {
                if let slot = activeScratchSlot,
                   slot < scratchTextures.count,
                   let qPipe = Self.quadPipeline,
                   let qSamp = Self.quadSampler {
                    if currentPipeTag != 3 {
                        encoder.setRenderPipelineState(qPipe)
                        encoder.setFragmentSamplerState(qSamp, index: 0)
                        currentPipeTag = 3
                    }
                    var qu = QuadUniforms(transform: identityVec, tint: SIMD4<Float>(1, 1, 1, activeAlpha))
                    encoder.setVertexBytes(fullNDCQuad, length: MemoryLayout<QuadVertex>.stride * 4, index: 0)
                    encoder.setVertexBytes(&qu, length: MemoryLayout<QuadUniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&qu, length: MemoryLayout<QuadUniforms>.stride, index: 1)
                    encoder.setFragmentTexture(scratchTextures[slot], index: 0)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                } else {
                    let wantTag = isPencilStroke ? 2 : 1
                    if currentPipeTag != wantTag {
                        encoder.setRenderPipelineState(isPencilStroke ? pencilPipe : alphaPipe)
                        if isPencilStroke, let pencilAtlas {
                            encoder.setFragmentTexture(pencilAtlas.texture, index: 0)
                            encoder.setFragmentSamplerState(pencilAtlas.sampler, index: 0)
                        }
                        currentPipeTag = wantTag
                    }
                    var u = Uniforms(
                        transform: transformVec,
                        color: SIMD4<Float>(activeRGB.x, activeRGB.y, activeRGB.z, 1.0),
                        style: isPencilStroke
                            ? SIMD4<Float>(0, 0, activeAlpha, 0)
                            : SIMD4<Float>(activeGrain, activeAlpha, 0, 0)
                    )
                    encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                    if let committedBuffer, count > 0 {
                        encoder.setVertexBuffer(committedBuffer, offset: 0, index: 0)
                        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: count)
                    }
                    if !tail.isEmpty {
                        let bytes = tail.count * MemoryLayout<InkGPUVertex>.stride
                        if bytes < 4096 {
                            tail.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: bytes, index: 0) }
                            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: tail.count)
                        } else if let alreadyRented = rentedTailBuffer {
                            encoder.setVertexBuffer(alreadyRented, offset: 0, index: 0)
                            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: tail.count)
                        } else {
                            let slot = availableTails.firstIndex { $0.length >= bytes }
                            if let buffer = slot.map({ availableTails.remove(at: $0) }) ??
                                device.makeBuffer(length: max(32768, bytes), options: .storageModeShared) {
                                tail.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
                                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: tail.count)
                                rentedTailBuffer = buffer
                            } else {
                                encoder.endEncoding()
                                frameSemaphore.signal()
                                fallback?()
                                return
                            }
                        }
                    }
                }
            }
        }

        encoder.endEncoding()
        let sem = frameSemaphore
        let wasEmptyClear = doEmptyClear
        if wasEmptyClear {
            needsEmptyClearPass = false
        } else {
            frontDrawableIsClean = false
        }
        let callbacks = pendingPresentCallbacks
        pendingPresentCallbacks.removeAll()
        command.addCompletedHandler { [weak self] _ in
            sem.signal()
            if rentedTailBuffer != nil || wasEmptyClear || !callbacks.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    if let buffer = rentedTailBuffer, let self, self.availableTails.count < 3 {
                        self.availableTails.append(buffer)
                    }
                    if wasEmptyClear, let self {
                        if !self.hasQueuedOrActiveStrokes && !self.needsEmptyClearPass {
                            self.frontDrawableIsClean = true
                            self.isHidden = true
                        }
                    }
                    callbacks.forEach { $0() }
                }
            }
        }
        if effectiveSync {
            command.commit()
            command.waitUntilScheduled()
            drawable.present()
        } else {
            command.present(drawable)
            command.commit()
        }
        lastPresentTime = CACurrentMediaTime()
        hasPresented = true
        if hasContent && isHidden {
            isHidden = false
        }
    }

    private static let source = """
#include <metal_stdlib>
using namespace metal;
struct InkVertex { float4 xyuv; float4 shape; };
struct Uniforms { float4 transform; float4 color; float4 style; };
struct Raster { float4 position [[position]]; float2 uv; float4 shape; float2 page; };
vertex Raster inkVertex(uint i [[vertex_id]], device const InkVertex *v [[buffer(0)]],
                        constant Uniforms &u [[buffer(1)]]) {
    float2 p = v[i].xyuv.xy;
    return {float4(p*u.transform.xy + u.transform.zw, 0, 1), v[i].xyuv.zw, v[i].shape, p};
}
static inline float sdUnevenCapsuleLive(float2 p, float h, float r1, float r2) {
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
fragment float4 inkFragment(Raster in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
    float d = (in.shape.w < -0.5f)
        ? (length(float2(in.uv.x, abs(in.uv.y) + 0.2727f * in.shape.y)) - 1.1527f * in.shape.y)
        : sdUnevenCapsuleLive(in.uv, in.shape.x, in.shape.y, in.shape.z);
    float fw = max(length(float2(dfdx(d), dfdy(d))), 0.00001f);
    float a = smoothstep(0.75f * fw, -0.75f * fw, d);
    if (a <= 0.001f) { discard_fragment(); }
    if (u.style.x > 0.02f) {
        float2 cell = floor(in.page * float2(3.0f, 7.0f));
        float grain = fract(sin(dot(cell, float2(12.9898f, 78.233f))) * 43758.54f);
        a *= 1.0f - (0.28f * u.style.x) * grain;
    }
    return float4(u.color.rgb * a, a);
}
fragment float4 inkAlphaFragment(Raster in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
    float d = (in.shape.w < -0.5f)
        ? (length(float2(in.uv.x, abs(in.uv.y) + 0.2727f * in.shape.y)) - 1.1527f * in.shape.y)
        : sdUnevenCapsuleLive(in.uv, in.shape.x, in.shape.y, in.shape.z);
    float fw = max(length(float2(dfdx(d), dfdy(d))), 0.00001f);
    float a = smoothstep(0.75f * fw, -0.75f * fw, d);
    if (a <= 0.001f) { discard_fragment(); }
    if (u.style.x > 0.02f) {
        float2 cell = floor(in.page * float2(3.0f, 7.0f));
        float grain = fract(sin(dot(cell, float2(12.9898f, 78.233f))) * 43758.54f);
        a *= 1.0f - (0.28f * u.style.x) * grain;
    }
    float finalA = a * u.style.y;
    return float4(u.color.rgb * finalA, finalA);
}
struct LiveQuadVertex { float2 pos; float2 uv; };
struct LiveQuadUniforms { float4 transform; float4 tint; };
struct LiveQuadOut { float4 position [[position]]; float2 uv; };
vertex LiveQuadOut liveQuadVertex(uint i [[vertex_id]],
                                  device const LiveQuadVertex *v [[buffer(0)]],
                                  constant LiveQuadUniforms &u [[buffer(1)]]) {
    LiveQuadOut out;
    out.position = float4(v[i].pos * u.transform.xy + u.transform.zw, 0.0f, 1.0f);
    out.uv = v[i].uv;
    return out;
}
fragment float4 liveQuadFragment(LiveQuadOut in [[stage_in]],
                                 constant LiveQuadUniforms &u [[buffer(1)]],
                                 texture2d<float> tex [[texture(0)]],
                                 sampler s [[sampler(0)]]) {
    return tex.sample(s, in.uv) * u.tint.a;
}
static inline float livePencilHash21(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return fract((p3.x + p3.y) * p3.z);
}
static inline float livePencilNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0f - 2.0f * f);
    float a = livePencilHash21(i);
    float b = livePencilHash21(i + float2(1.0f, 0.0f));
    float c = livePencilHash21(i + float2(0.0f, 1.0f));
    float d = livePencilHash21(i + float2(1.0f, 1.0f));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}
fragment float4 pencilDustFragment(Raster in [[stage_in]],
                                   constant Uniforms &u [[buffer(1)]],
                                   texture2d<float> dustTex [[texture(0)]],
                                   sampler s [[sampler(0)]]) {
    float mask = dustTex.sample(s, in.uv).r;
    float a = mask * in.shape.w * u.style.z;
    if (a <= 0.002f) { discard_fragment(); }
    return float4(u.color.rgb * a, a);
}
fragment float4 laserFragment(Raster in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
    float r = max(mix(in.shape.y, in.shape.z, clamp(in.uv.x / max(in.shape.x, 0.0001f), 0.0f, 1.0f)), 0.0001f);
    float signedD = sdUnevenCapsuleLive(in.uv, in.shape.x, in.shape.y, in.shape.z);
    // Screen-space derivative anti-aliasing eliminates jagged edges on both neon rim & white core at every zoom!
    float fw = max(length(float2(dfdx(signedD), dfdy(signedD))), 0.0001f);
    float fwNorm = fw / r;
    float dist = signedD + r;
    float dNorm = dist / r;

    float wide = exp(-0.34f * pow(max(0.0f, dNorm - 0.65f), 1.85f)) * 0.46f;
    float near = exp(-1.55f * pow(max(0.0f, dNorm - 0.85f), 2.0f)) * 0.50f;
    float cutoff = 1.0f - smoothstep(2.8f, 4.1f, dNorm);
    float bloomA = clamp((wide + near) * cutoff, 0.0f, 0.92f);

    float rimAA = max(0.14f, 1.35f * fwNorm);
    float rimMask = 1.0f - smoothstep(1.0f - rimAA, 1.0f + rimAA, dNorm);
    float rimA = max(bloomA, rimMask * 0.97f);

    float coreAA = max(0.10f, 1.35f * fwNorm);
    float coreMask = 1.0f - smoothstep(0.34f - coreAA, 0.34f + coreAA, dNorm);
    float outA = max(rimA, coreMask * 0.99f);
    float3 rimRGB = u.color.rgb * rimA;
    float3 outRGB = mix(rimRGB, float3(1.0f, 1.0f, 1.0f) * outA, coreMask);
    return float4(outRGB, outA);
}
"""

    static let alphaStrokePipeline: MTLRenderPipelineState? = {
        guard let (device, _, _) = sharedResources,
              let library = try? device.makeLibrary(source: source, options: nil) else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "inkVertex")
        d.fragmentFunction = library.makeFunction(name: "inkAlphaFragment")
        guard d.vertexFunction != nil, d.fragmentFunction != nil else { return nil }
        let target = d.colorAttachments[0]!
        target.pixelFormat = .bgra8Unorm
        target.isBlendingEnabled = true
        target.rgbBlendOperation = .add
        target.alphaBlendOperation = .add
        target.sourceRGBBlendFactor = .one
        target.sourceAlphaBlendFactor = .one
        target.destinationRGBBlendFactor = .oneMinusSourceAlpha
        target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: d)
    }()

    static let quadPipeline: MTLRenderPipelineState? = {
        guard let (device, _, _) = sharedResources,
              let library = try? device.makeLibrary(source: source, options: nil) else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "liveQuadVertex")
        d.fragmentFunction = library.makeFunction(name: "liveQuadFragment")
        guard d.vertexFunction != nil, d.fragmentFunction != nil else { return nil }
        let target = d.colorAttachments[0]!
        target.pixelFormat = .bgra8Unorm
        target.isBlendingEnabled = true
        target.rgbBlendOperation = .add
        target.alphaBlendOperation = .add
        target.sourceRGBBlendFactor = .one
        target.sourceAlphaBlendFactor = .one
        target.destinationRGBBlendFactor = .oneMinusSourceAlpha
        target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: d)
    }()

    static let quadSampler: MTLSamplerState? = {
        guard let (device, _, _) = sharedResources else { return nil }
        let desc = MTLSamplerDescriptor()
        desc.minFilter = .linear
        desc.magFilter = .linear
        desc.mipFilter = .notMipmapped
        desc.sAddressMode = .clampToEdge
        desc.tAddressMode = .clampToEdge
        return device.makeSamplerState(descriptor: desc)
    }()

    static let pencilPipeline: MTLRenderPipelineState? = {
        guard let (device, _, _) = sharedResources,
              let library = try? device.makeLibrary(source: source, options: nil) else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "inkVertex")
        d.fragmentFunction = library.makeFunction(name: "pencilDustFragment")
        guard d.vertexFunction != nil, d.fragmentFunction != nil else { return nil }
        let target = d.colorAttachments[0]!
        target.pixelFormat = .bgra8Unorm
        // Premultiplied alpha blending matches `StrokeRenderer.drawDust` overlapping organic graphite stamps 1:1!
        target.isBlendingEnabled = true
        target.rgbBlendOperation = .add
        target.alphaBlendOperation = .add
        target.sourceRGBBlendFactor = .one
        target.sourceAlphaBlendFactor = .one
        target.destinationRGBBlendFactor = .oneMinusSourceAlpha
        target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: d)
    }()

    static let laserPipeline: MTLRenderPipelineState? = {
        guard let (device, _, _) = sharedResources else { return nil }
        var library = device.makeDefaultLibrary()
        if library?.makeFunction(name: "laserFragment") == nil {
            library = try? device.makeLibrary(source: source, options: nil)
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library?.makeFunction(name: "inkVertex")
        d.fragmentFunction = library?.makeFunction(name: "laserFragment")
        guard d.vertexFunction != nil, d.fragmentFunction != nil else { return nil }
        let target = d.colorAttachments[0]!
        target.pixelFormat = .bgra8Unorm
        target.isBlendingEnabled = true
        target.rgbBlendOperation = .max
        target.alphaBlendOperation = .max
        target.destinationRGBBlendFactor = .one
        target.destinationAlphaBlendFactor = .one
        return try? device.makeRenderPipelineState(descriptor: d)
    }()
}

/// Dedicated 120fps Metal SDF laser pointer overlay (Scheme A: single-pass analytic bloom + neon rim + 0.35x pure white core).
/// Zero CoreAnimation offscreen shadow rasterization; `.max` blending yields exact min(d) union across intersections.
final class MetalLaserView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }

    private struct Uniforms {
        var transform = SIMD4<Float>()
        var color = SIMD4<Float>()
        var style = SIMD4<Float>()
    }

    private struct ColoredLaserStroke {
        var color: SIMD4<Float>
        var vertexCount: Int
        var buffer: MTLBuffer?
        var vertices: [InkGPUVertex]
    }

    private var committedStrokes = [ColoredLaserStroke]()
    private var activeVertices = [InkGPUVertex]()
    private var activeVertexBuffer: MTLBuffer?
    private var activeVertexBufferCapacity: Int = 0
    private var activeColor = SIMD4<Float>(1, 0.12, 0.1, 1)
    private var uniforms = Uniforms()
    private var link: CADisplayLink?
    private var hasPresented = false
    private let frameSemaphore = DispatchSemaphore(value: 3)
    private var fadeGeneration = 0
    private var expires: CFTimeInterval = .greatestFiniteMagnitude
    private var isFading = false
    var onDidClear: (() -> Void)?

    static var isSupported: Bool {
        MetalLiveInkView.sharedResources != nil && MetalLiveInkView.laserPipeline != nil
    }

    var hasActiveContent: Bool {
        !committedStrokes.isEmpty || !activeVertices.isEmpty
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil { stopScheduling() }
        super.willMove(toWindow: newWindow)
    }

    func stopScheduling() {
        link?.invalidate()
        link = nil
    }

    func clear() {
        fadeGeneration &+= 1
        stopScheduling()
        layer.removeAnimation(forKey: "laserFade")
        layer.opacity = 1
        isFading = false
        expires = .greatestFiniteMagnitude
        isHidden = true
        hasPresented = false
        committedStrokes.removeAll(keepingCapacity: false)
        activeVertices.removeAll(keepingCapacity: false)
        activeVertexBuffer = nil
        activeVertexBufferCapacity = 0
        if metal.device != nil {
            metal.drawableSize = CGSize(width: 1, height: 1)
        }
        onDidClear?()
    }

    private func configureSurface(area: CGRect, density: CGFloat, origin: CGPoint, sx: CGFloat, sy: CGFloat) -> CGFloat? {
        guard let (device, _, _) = MetalLiveInkView.sharedResources,
              MetalLiveInkView.laserPipeline != nil,
              !area.isEmpty, area.width > 0.5, area.height > 0.5 else { return nil }
        let clampedDensity = min(density, 4096.0 / max(area.width, area.height, 1.0))
        guard clampedDensity > 0.1 else { return nil }

        if metal.device == nil {
            metal.device = device
            metal.isOpaque = false
            metal.maximumDrawableCount = 3
            metal.presentsWithTransaction = !hasPresented
            metal.framebufferOnly = true
            metal.pixelFormat = .bgra8Unorm
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }
        if frame != area { frame = area }
        let size = CGSize(width: max(1, ceil(area.width * clampedDensity)),
                          height: max(1, ceil(area.height * clampedDensity)))
        if metal.drawableSize != size { metal.drawableSize = size }
        let mapW = max(0.5, area.width)
        let mapH = max(0.5, area.height)
        uniforms.transform = SIMD4<Float>(
            Float(2 * sx / mapW),
            Float(-2 * sy / mapH),
            Float(2 * (origin.x - area.minX) / mapW - 1),
            Float(1 - 2 * (origin.y - area.minY) / mapH)
        )
        return clampedDensity
    }

    private func setColor(_ color: UIColor) {
        var r: CGFloat = 1, g: CGFloat = 0.12, b: CGFloat = 0.1, a: CGFloat = 1
        if !color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var w: CGFloat = 1
            if color.getWhite(&w, alpha: &a) { r = w; g = w; b = w }
        }
        activeColor = SIMD4<Float>(Float(r), Float(g), Float(b), 1.0)
        uniforms.color = activeColor
    }

    func prepareForStroke(isTrail: Bool, color: UIColor) {
        fadeGeneration &+= 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !isTrail || (isFading && CACurrentMediaTime() >= expires) {
            committedStrokes.removeAll(keepingCapacity: true)
        }
        activeVertices.removeAll(keepingCapacity: true)
        layer.removeAnimation(forKey: "laserFade")
        layer.opacity = 1
        isFading = false
        expires = .greatestFiniteMagnitude
        CATransaction.commit()
        setColor(color)
    }

    func updateDot(at point: InkPoint, diameter: CGFloat, color: UIColor,
                   area: CGRect, density: CGFloat, origin: CGPoint, sx: CGFloat, sy: CGFloat) -> Bool {
        guard let clampedDensity = configureSurface(area: area, density: density, origin: origin, sx: sx, sy: sy) else {
            return false
        }
        setColor(color)
        activeVertices.removeAll(keepingCapacity: true)
        let d = Double(diameter)
        let pad = d * 0.5 * 3.3 + Double(1.5 / max(clampedDensity * min(sx, sy), 0.01))
        MetalLiveInkView.appendCapsules([point], [d], padding: pad, into: &activeVertices)
        requestRender()
        return true
    }

    func updateTrail(points: [InkPoint], widths: [Double], color: UIColor,
                     area: CGRect, density: CGFloat, origin: CGPoint, sx: CGFloat, sy: CGFloat) -> Bool {
        guard !points.isEmpty,
              let clampedDensity = configureSurface(area: area, density: density, origin: origin, sx: sx, sy: sy) else {
            return false
        }
        setColor(color)
        activeVertices.removeAll(keepingCapacity: true)
        let maxW = widths.max() ?? 4.0
        let pad = maxW * 0.5 * 3.3 + Double(1.5 / max(clampedDensity * min(sx, sy), 0.01))
        MetalLiveInkView.appendCapsules(points, widths, padding: pad, into: &activeVertices)
        requestRender()
        return true
    }

    /// O(1) incremental laser trail update: keeps the already-locked prefix vertices intact
    /// and rebuilds only the trailing tail segments, returning the new locked prefix vertex count.
    func updateTrailTail(prefixVertexCount: Int, lockSegmentCount: Int,
                         tailPoints: [InkPoint], tailWidths: [Double], color: UIColor,
                         area: CGRect, density: CGFloat, origin: CGPoint, sx: CGFloat, sy: CGFloat) -> Int? {
        guard !tailPoints.isEmpty,
              let clampedDensity = configureSurface(area: area, density: density, origin: origin, sx: sx, sy: sy) else {
            return nil
        }
        setColor(color)
        let keepCount = min(max(0, prefixVertexCount), activeVertices.count)
        if activeVertices.count > keepCount {
            activeVertices.removeLast(activeVertices.count - keepCount)
        }
        let maxW = tailWidths.max() ?? 4.0
        let pad = maxW * 0.5 * 3.3 + Double(1.5 / max(clampedDensity * min(sx, sy), 0.01))
        var newLockedVerts = keepCount
        if lockSegmentCount > 0 && lockSegmentCount < tailPoints.count {
            let lockedPts = Array(tailPoints[0...lockSegmentCount])
            let lockedW = Array(tailWidths[0...lockSegmentCount])
            MetalLiveInkView.appendCapsules(lockedPts, lockedW, padding: pad, into: &activeVertices)
            newLockedVerts = activeVertices.count
            let remPts = Array(tailPoints[lockSegmentCount...])
            let remW = Array(tailWidths[lockSegmentCount...])
            if remPts.count >= 2 {
                MetalLiveInkView.appendCapsules(remPts, remW, padding: pad, into: &activeVertices)
            }
        } else {
            MetalLiveInkView.appendCapsules(tailPoints, tailWidths, padding: pad, into: &activeVertices)
        }
        requestRender()
        return newLockedVerts
    }

    func syncTransform(area: CGRect, density: CGFloat, origin: CGPoint, sx: CGFloat, sy: CGFloat) {
        guard !isHidden, hasActiveContent else { return }
        guard configureSurface(area: area, density: density, origin: origin, sx: sx, sy: sy) != nil else { return }
        scheduleDisplayLink()
    }

    func holdFade() {
        guard !committedStrokes.isEmpty || !activeVertices.isEmpty else { return }
        fadeGeneration &+= 1
        isFading = false
        expires = .greatestFiniteMagnitude
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "laserFade")
        layer.opacity = 1
        CATransaction.commit()
        scheduleDisplayLink()
    }

    func endStroke(isTrail: Bool, fadeBeginTime: CFTimeInterval? = nil) {
        if !isTrail {
            clear()
            return
        }
        if !activeVertices.isEmpty {
            let vCount = activeVertices.count
            let bytes = vCount * MemoryLayout<InkGPUVertex>.stride
            var bakedBuf: MTLBuffer? = nil
            if bytes >= 4096, let (device, _, _) = MetalLiveInkView.sharedResources,
               let buf = device.makeBuffer(length: bytes, options: .storageModeShared) {
                activeVertices.withUnsafeBytes { buf.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
                bakedBuf = buf
            }
            committedStrokes.append(ColoredLaserStroke(
                color: activeColor,
                vertexCount: vCount,
                buffer: bakedBuf,
                vertices: bakedBuf == nil ? activeVertices : []
            ))
            activeVertices.removeAll(keepingCapacity: true)
            // High safety ceiling (~400-600 continuous characters) so multi-word laser writing
            // NEVER abruptly deletes earlier words on pen-up while still bounding extreme memory use.
            let maxVerts = 240_000
            var totalVerts = committedStrokes.reduce(0) { $0 + $1.vertexCount }
            while totalVerts > maxVerts && committedStrokes.count > 1 {
                totalVerts -= committedStrokes.removeFirst().vertexCount
            }
        }
        guard !committedStrokes.isEmpty else { clear(); return }
        scheduleDisplayLink()

        // Always bump generation and remove any prior fade animation BEFORE opening the new
        // transaction so replacing an existing animation can never fire a stale completion block
        // that immediately calls `clear()` on pen-up.
        fadeGeneration &+= 1
        let gen = fadeGeneration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "laserFade")
        layer.opacity = 1
        CATransaction.commit()

        let now = CACurrentMediaTime()
        let targetBegin = max(now, fadeBeginTime ?? (now + 0.45))
        let duration: CFTimeInterval = 1.10

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        isFading = true
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.fadeGeneration == gen else { return }
            self.clear()
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        fade.beginTime = layer.convertTime(targetBegin, from: nil)
        fade.fillMode = .backwards
        fade.duration = duration
        expires = targetBegin + duration
        layer.opacity = 0
        layer.add(fade, forKey: "laserFade")
        CATransaction.commit()
    }

    private func requestRender() {
        if !hasPresented {
            presentFrame()
        } else {
            scheduleDisplayLink()
        }
    }

    private func scheduleDisplayLink() {
        guard link == nil else { return }
        let tick = CADisplayLink(target: self, selector: #selector(presentFrame))
        let hz = Float(window?.screen.maximumFramesPerSecond ?? 60)
        tick.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, hz), maximum: hz, preferred: hz)
        tick.add(to: .main, forMode: .common)
        link = tick
    }

    @objc private func presentFrame() {
        link?.invalidate()
        link = nil
        guard hasActiveContent else { return }
        guard let (device, queue, _) = MetalLiveInkView.sharedResources,
              let pipeline = MetalLiveInkView.laserPipeline else {
            clear()
            return
        }
        guard frameSemaphore.wait(timeout: .now()) == .success else {
            scheduleDisplayLink()
            return
        }
        if metal.presentsWithTransaction == hasPresented {
            metal.presentsWithTransaction = !hasPresented
        }
        guard let drawable = metal.nextDrawable() else {
            frameSemaphore.signal()
            scheduleDisplayLink()
            return
        }
        guard let command = queue.makeCommandBuffer() else {
            frameSemaphore.signal()
            clear()
            return
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            frameSemaphore.signal()
            clear()
            return
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)

        for stroke in committedStrokes {
            guard stroke.vertexCount > 0 else { continue }
            uniforms.color = stroke.color
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            if let buf = stroke.buffer {
                encoder.setVertexBuffer(buf, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: stroke.vertexCount)
            } else if !stroke.vertices.isEmpty {
                let bytes = stroke.vertices.count * MemoryLayout<InkGPUVertex>.stride
                stroke.vertices.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: bytes, index: 0) }
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: stroke.vertices.count)
            }
        }
        if !activeVertices.isEmpty {
            uniforms.color = activeColor
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            let bytes = activeVertices.count * MemoryLayout<InkGPUVertex>.stride
            if bytes < 4096 {
                activeVertices.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: bytes, index: 0) }
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: activeVertices.count)
            } else {
                if activeVertexBuffer == nil || activeVertexBufferCapacity < bytes {
                    let cap = max(bytes, max(16384, activeVertexBufferCapacity * 2))
                    activeVertexBuffer = device.makeBuffer(length: cap, options: .storageModeShared)
                    activeVertexBufferCapacity = activeVertexBuffer != nil ? cap : 0
                }
                if let buf = activeVertexBuffer {
                    activeVertices.withUnsafeBytes { buf.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
                    encoder.setVertexBuffer(buf, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: activeVertices.count)
                }
            }
        }

        encoder.endEncoding()
        let sem = frameSemaphore
        command.addCompletedHandler { _ in sem.signal() }
        if !hasPresented {
            command.commit()
            command.waitUntilScheduled()
            drawable.present()
        } else {
            command.present(drawable)
            command.commit()
        }
        hasPresented = true
        if isHidden { isHidden = false }
    }
}
