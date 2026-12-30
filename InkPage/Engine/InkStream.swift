import UIKit

/// One stream per gesture. Only real samples can advance the frozen prefix.
/// Replaying a saved stroke uses the same chunk boundaries as live drawing.
final class InkStream {
    private struct State {
        var width: Double?
        var direction: Double?
        var widthIntegral = 0.0
        var length = 0.0
        var nibDamper = FlowBezierNibDamper(defaultDegrees: 35.0)
        var history: [(point: InkPoint, length: Double)] = []
    }
    private var prefix: [(CGRect, CGPath, [CGPath], [BakedInkNode])] = []
    private(set) var deposits: [CGPath] = []

    // Accumulate overlapping graphite passes as the nib presses into the paper.
    // Bands use the same smoothed samples as the outline, clipped at draw time.
    private static func graphite(_ stroke: InkStroke, points: [InkPoint]) -> [CGPath] {
        guard stroke.inkVersion == 4, stroke.tool == .pencil, points.count > 1 else { return [] }
        return [0.055, 0.115, 0.19, 0.28, 0.40].map { threshold -> CGPath in
            let path = CGMutablePath()
            var drawing = false
            for i in 1..<points.count {
                let a = points[i-1], b = points[i]
                if (a.pressure + b.pressure) * 0.5 >= threshold {
                    if !drawing { path.move(to: a.cgPoint) }
                    path.addLine(to: b.cgPoint)
                    drawing = true
                } else { drawing = false }
            }
            return path
        }
    }

    /// InkFeather procedural vector density bands & edge feather-grain texture.
    /// Pure vector paths clipped to the stroke ribbon: zero extra file size, deterministic across zoom/export.
    private static func featherDeposits(_ stroke: InkStroke, points: [InkPoint], widths: [Double]) -> [CGPath] {
        guard stroke.tool == .inkFeather, points.count > 1 else { return [] }
        let density = BrushMath.clamp(stroke.flowInkDensity ?? 0.65, 0, 1)
        let grainStrength = BrushMath.clamp(stroke.flowFeatherGrain ?? 0.35, 0, 1)
        let tiltThreshold = 55.0 * .pi / 180.0
        // 3 tonal ink-density bands for upright pressure richness (skipped if density == 0)
        var bands: [CGPath] = [0.10, 0.22, 0.36].map { threshold -> CGPath in
            guard density > 0.05 else { return CGMutablePath() }
            let path = CGMutablePath()
            var drawing = false
            for i in 1..<points.count {
                let a = points[i - 1], b = points[i]
                let avgAlt = (a.altitude + b.altitude) * 0.5
                let avgP = (a.pressure + b.pressure) * 0.5
                if avgAlt >= tiltThreshold && avgP >= threshold {
                    if !drawing { path.move(to: a.cgPoint) }
                    path.addLine(to: b.cgPoint)
                    drawing = true
                } else {
                    drawing = false
                }
            }
            return path
        }
        // 4th path: deterministic dry-brush / side-tilt paper grain micro-flecks
        let grainPath = CGMutablePath()
        if grainStrength > 0.04 {
            let uuidBytes = withUnsafeBytes(of: stroke.id.uuid) { Array($0) }
            let seed = uuidBytes.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            var rng = SplitMix64(seed: seed ^ UInt64(points.count))
            for i in 1..<points.count {
                let a = points[i - 1], b = points[i]
                let dt = max(0.001, b.time - a.time)
                let speed = hypot(b.x - a.x, b.y - a.y) / dt
                let isTilted = b.altitude < tiltThreshold
                let fastDrive = BrushMath.smoothstep(240, 950, speed)
                let prob = grainStrength * (isTilted ? 0.55 : 0.38 * fastDrive)
                guard prob > 0.05, rng.nextDouble() < prob else { continue }
                let w = i < widths.count ? widths[i] : stroke.baseWidth
                let angle = atan2(b.y - a.y, b.x - a.x)
                let nx = -sin(angle), ny = cos(angle)
                let offset = (rng.nextDouble() - 0.5) * w * 0.82
                let r = max(0.35, w * (0.08 + 0.14 * rng.nextDouble()))
                let cx = b.x + nx * offset
                let cy = b.y + ny * offset
                grainPath.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            }
        }
        bands.append(grainPath)
        return bands
    }
    private var cursor = 0
    private var state = State()
    private let strideSize = 40
    var committedCursor: Int { cursor }

    func color(_ stroke: InkStroke) -> CGColor {
        let alpha: CGFloat
        switch stroke.tool {
        case .highlighter: alpha = stroke.highlighterOpacity ?? 0.38
        case .pencil:
            if stroke.inkVersion == 4 {
                let force = BrushMath.normalizedPressure(stroke.points.first?.pressure ?? 0)
                alpha = stroke.points.count == 1 ? 0.28 + 0.72 * force : 0.32
            } else { alpha = 0.72 }
        case .inkFeather:
            if stroke.inkVersion == 6 {
                return StrokeRenderer.inkColor(stroke,alpha:1).cgColor
            }
            let density = BrushMath.clamp(stroke.flowInkDensity ?? 0.65, 0, 1)
            let tiltShade = BrushMath.clamp(stroke.flowTiltShade ?? 0.68, 0, 1)
            let sampleAlt = stroke.points.isEmpty
                ? (Double.pi / 2)
                : stroke.points.reduce(0.0) { $0 + $1.altitude } / Double(stroke.points.count)
            let sampleP = stroke.points.first?.pressure ?? 0.25
            let base = FlowBezier.featherAlpha(pressure: sampleP, altitude: sampleAlt,
                                               inkDensity: density, tiltShade: tiltShade)
            // When ink density bands are active in upright mode, lower base fill slightly so bands build depth
            let tiltThreshold = 55.0 * .pi / 180.0
            if sampleAlt >= tiltThreshold && density > 0.05 && stroke.points.count > 1 {
                alpha = CGFloat(max(0.28, base * (1.0 - 0.35 * density)))
            } else {
                alpha = CGFloat(base)
            }
        case .ballpoint: alpha = 0.96
        default: alpha = 1
        }
        return StrokeRenderer.inkColor(stroke, alpha: alpha).cgColor
    }

    func path(_ stroke: InkStroke, predictions: [InkPoint], finished: Bool, clip: CGRect) -> CGPath {
        let real = stroke.points
        let result = CGMutablePath()
        deposits = []
        let bandCount = stroke.inkVersion == 4 ? 5 : (stroke.tool == .inkFeather && stroke.inkVersion != 6 ? 4 : 0)
        let bands = (0..<bandCount).map { _ in CGMutablePath() }
        func merge(_ paths: [CGPath]) {
            for (band, path) in zip(bands, paths) where !path.isEmpty { band.addPath(path) }
        }
        guard real.count + predictions.count > 1 else { return result }
        // Leave room for the two spline neighbours and the lift profile.
        while real.count > cursor + strideSize + 16 {
            let end = cursor + strideSize
            var grain = [CGPath]()
            var chunkSpine = [BakedInkNode]()
            let segment = Self.build(stroke, from: cursor, to: end, predictions: [],
                                     finished: false, state: &state, grain: &grain, spineOut: &chunkSpine)
            prefix.append((segment.boundingBoxOfPath, segment, grain, chunkSpine))
            cursor = end
        }
        for (box, segment, grain, _) in prefix where box.intersects(clip) {
            merge(grain)
            result.addPath(segment)
        }
        var grain = [CGPath]()
        var unusedSpine = [BakedInkNode]()
        var scratch = state
        let end = real.count + predictions.count - 1
        result.addPath(Self.build(stroke, from: cursor, to: end, predictions: predictions,
                                  finished: finished, state: &scratch, grain: &grain, spineOut: &unusedSpine))
        merge(grain)
        deposits = bands
        return result
    }

    /// Freezes the exact committed geometry from this live stream (reusing its frozen prefix & damper state)
    /// and returns a compact persisted spine so cache eviction, app relaunch, zoom, and export never drift.
    func bake(_ stroke: InkStroke) -> (path: CGPath, deposits: [CGPath], spine: [BakedInkNode]) {
        let real = stroke.points
        let result = CGMutablePath()
        deposits = []
        let bandCount = stroke.inkVersion == 4 ? 5 : (stroke.tool == .inkFeather && stroke.inkVersion != 6 ? 4 : 0)
        let bands = (0..<bandCount).map { _ in CGMutablePath() }
        func merge(_ paths: [CGPath]) {
            for (band, path) in zip(bands, paths) where !path.isEmpty { band.addPath(path) }
        }
        guard real.count > 1 else { return (result, [], []) }
        while real.count > cursor + strideSize + 16 {
            let end = cursor + strideSize
            var grain = [CGPath]()
            var chunkSpine = [BakedInkNode]()
            let segment = Self.build(stroke, from: cursor, to: end, predictions: [],
                                     finished: false, state: &state, grain: &grain, spineOut: &chunkSpine)
            prefix.append((segment.boundingBoxOfPath, segment, grain, chunkSpine))
            cursor = end
        }
        var fullSpine = [BakedInkNode]()
        for (_, segment, grain, chunkSpine) in prefix {
            merge(grain)
            result.addPath(segment)
            if !chunkSpine.isEmpty {
                if let last = fullSpine.last, let first = chunkSpine.first,
                   hypot(last.x - first.x, last.y - first.y) < 0.01 {
                    fullSpine.append(contentsOf: chunkSpine.dropFirst())
                } else {
                    fullSpine.append(contentsOf: chunkSpine)
                }
            }
        }
        var grain = [CGPath]()
        var tailSpine = [BakedInkNode]()
        var scratch = state
        let end = real.count - 1
        // Always use finished: false so lifted geometry matches the last live frame identically.
        result.addPath(Self.build(stroke, from: cursor, to: end, predictions: [],
                                  finished: false, state: &scratch, grain: &grain, spineOut: &tailSpine))
        merge(grain)
        if !tailSpine.isEmpty {
            if let last = fullSpine.last, let first = tailSpine.first,
               hypot(last.x - first.x, last.y - first.y) < 0.01 {
                fullSpine.append(contentsOf: tailSpine.dropFirst())
            } else {
                fullSpine.append(contentsOf: tailSpine)
            }
        }
        deposits = bands
        let finalPath = fullSpine.count >= 2 ? Self.ribbonPath(from: fullSpine, aspect: BrushMath.calligraphyAspect(for: stroke)) : result
        return (finalPath, bands, fullSpine)
    }

    /// Rebuilds the exact capsule-union CGPath from a persisted `BakedInkNode` spine so
    /// committed note strokes match `MetalLiveInkView` / `MetalWhiteboardView` pixel-for-pixel
    /// at touchdown, sharp turns, and pen lift without running `BrushMath.ribbonPolygon`.
    static func ribbonPath(from spine: [BakedInkNode], aspect: Double = 1.0) -> CGPath {
        let path = CGMutablePath()
        let k = BrushMath.clamp(aspect, 0.18, 1.0)
        func appendPointedNib(center: CGPoint, rx: Double, angle: Double) {
            let sub = CGMutablePath()
            let a = CGFloat(rx * 1.12)
            let b = CGFloat(rx * 0.88 * k)
            sub.move(to: CGPoint(x: -a, y: 0))
            sub.addCurve(to: CGPoint(x: a, y: 0),
                         control1: CGPoint(x: -a * 0.35, y: -b * 1.25),
                         control2: CGPoint(x: a * 0.65, y: -b * 1.05))
            sub.addCurve(to: CGPoint(x: -a, y: 0),
                         control1: CGPoint(x: a * 0.65, y: b * 1.05),
                         control2: CGPoint(x: -a * 0.35, y: b * 1.25))
            sub.closeSubpath()
            let xf = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: CGFloat(angle))
            path.addPath(sub, transform: xf)
        }
        guard spine.count >= 2 else {
            if let p = spine.first {
                let r = max(0.1, p.w * 0.5)
                if k < 0.99, let ang = p.a {
                    appendPointedNib(center: CGPoint(x: p.x, y: p.y), rx: r, angle: ang)
                } else {
                    let cr = CGFloat(r)
                    path.move(to: CGPoint(x: CGFloat(p.x) + cr, y: CGFloat(p.y)))
                    path.addArc(center: CGPoint(x: p.x, y: p.y), radius: cr,
                                startAngle: 0, endAngle: .pi * 2, clockwise: false)
                    path.closeSubpath()
                }
            }
            return path
        }
        if k < 0.99, let first = spine.first, let ang = first.a {
            appendPointedNib(center: CGPoint(x: first.x, y: first.y), rx: max(0.1, first.w * 0.5), angle: ang)
        }
        for i in 0..<(spine.count - 1) {
            appendCapsule(from: spine[i], to: spine[i + 1], aspect: k, into: path)
        }
        return path
    }

    /// Appends one strictly convex, positive-winding (+1) uneven capsule (or affine-transformed
    /// oriented elliptical capsule when `aspect < 0.99`, exact vector equivalent of `sdUnevenCapsuleLive`).
    private static func appendCapsule(from a: BakedInkNode, to b: BakedInkNode, aspect: Double = 1.0, into path: CGMutablePath) {
        let r1 = max(0.1, a.w * 0.5)
        let r2 = max(0.1, b.w * 0.5)
        let dx = b.x - a.x
        let dy = b.y - a.y

        if aspect < 0.99, let a1 = a.a ?? b.a {
            let a2 = b.a ?? a1
            let th = atan2(sin(a1) + sin(a2), cos(a1) + cos(a2))
            let ct = cos(th), st = sin(th)
            let sx = dx * ct + dy * st
            let sy = (-dx * st + dy * ct) / aspect
            let h = hypot(sx, sy)
            let sub = CGMutablePath()
            if h < 1e-4 || abs(r1 - r2) >= h * 0.999 {
                let cx = CGFloat(r1 >= r2 ? 0.0 : sx)
                let cy = CGFloat(r1 >= r2 ? 0.0 : sy)
                let r = CGFloat(max(r1, r2))
                sub.move(to: CGPoint(x: cx + r, y: cy))
                sub.addArc(center: CGPoint(x: cx, y: cy), radius: r,
                           startAngle: 0, endAngle: .pi * 2, clockwise: false)
                sub.closeSubpath()
            } else {
                let theta = atan2(sy, sx)
                let cosPhi = max(-0.999999, min(0.999999, (r1 - r2) / h))
                let phi = acos(cosPhi)
                let alphaL = theta + phi
                let alphaR = theta - phi
                let startPt = CGPoint(x: r1 * cos(alphaL), y: r1 * sin(alphaL))
                let endBR = CGPoint(x: sx + r2 * cos(alphaR), y: sy + r2 * sin(alphaR))
                sub.move(to: startPt)
                sub.addArc(center: .zero, radius: CGFloat(r1),
                           startAngle: CGFloat(alphaL), endAngle: CGFloat(alphaR + .pi * 2), clockwise: false)
                sub.addLine(to: endBR)
                sub.addArc(center: CGPoint(x: sx, y: sy), radius: CGFloat(r2),
                           startAngle: CGFloat(alphaR), endAngle: CGFloat(alphaL), clockwise: false)
                sub.closeSubpath()
            }
            let xf = CGAffineTransform(translationX: CGFloat(a.x), y: CGFloat(a.y))
                .rotated(by: CGFloat(th))
                .scaledBy(x: 1, y: CGFloat(aspect))
            path.addPath(sub, transform: xf)
            return
        }

        let h = hypot(dx, dy)
        // Degenerate segment or one circle completely encloses the other: emit a single circle.
        if h < 1e-4 || abs(r1 - r2) >= h * 0.999 {
            let cx = CGFloat(r1 >= r2 ? a.x : b.x)
            let cy = CGFloat(r1 >= r2 ? a.y : b.y)
            let r = CGFloat(max(r1, r2))
            path.move(to: CGPoint(x: cx + r, y: cy))
            path.addArc(center: CGPoint(x: cx, y: cy), radius: r,
                        startAngle: 0, endAngle: .pi * 2, clockwise: false)
            path.closeSubpath()
            return
        }

        let theta = atan2(dy, dx)
        let cosPhi = max(-0.999999, min(0.999999, (r1 - r2) / h))
        let phi = acos(cosPhi) // (0, pi)
        let alphaL = theta + phi
        let alphaR = theta - phi

        let startPt = CGPoint(x: a.x + r1 * cos(alphaL), y: a.y + r1 * sin(alphaL))
        let endBR = CGPoint(x: b.x + r2 * cos(alphaR), y: b.y + r2 * sin(alphaR))

        // Consistent positive (+1) winding on both arcs so overlapping capsules never cancel out.
        path.move(to: startPt)
        path.addArc(center: CGPoint(x: a.x, y: a.y), radius: CGFloat(r1),
                    startAngle: CGFloat(alphaL), endAngle: CGFloat(alphaR + .pi * 2), clockwise: false)
        path.addLine(to: endBR)
        path.addArc(center: CGPoint(x: b.x, y: b.y), radius: CGFloat(r2),
                    startAngle: CGFloat(alphaR), endAngle: CGFloat(alphaL), clockwise: false)
        path.closeSubpath()
    }

    private static func compressSpine(points: [InkPoint], widths: [Double], baseWidth: Double, storeAngles: Bool = false) -> [BakedInkNode] {
        let n = min(points.count, widths.count)
        guard n > 0 else { return [] }
        func quantize(_ v: Double) -> Double { (v * 200.0).rounded() / 200.0 }
        func quantizeAng(_ v: Double) -> Double { (v * 100.0).rounded() / 100.0 }
        if n <= 2 {
            return (0..<n).map {
                BakedInkNode(x: quantize(points[$0].x), y: quantize(points[$0].y), w: quantize(widths[$0]),
                             a: storeAngles ? quantizeAng(points[$0].azimuth) : nil)
            }
        }
        let posTol = storeAngles ? 0.010 : 0.025
        let widthTol = storeAngles ? max(0.006, baseWidth * 0.004) : max(0.015, baseWidth * 0.008)
        var keep = [Bool](repeating: false, count: n)
        keep[0] = true
        keep[n - 1] = true
        // Always keep sharp direction reversals so ribbonPolygon splits match identically.
        for i in 1..<(n - 1) {
            let u = points[i].x - points[i - 1].x, v = points[i].y - points[i - 1].y
            let x = points[i + 1].x - points[i].x, y = points[i + 1].y - points[i].y
            let m1 = hypot(u, v), m2 = hypot(x, y)
            if m1 > 0.08 && m2 > 0.08 && u * x + v * y < 0.25 * m1 * m2 {
                keep[i] = true
            }
        }
        // Iterative Douglas-Peucker in (x, y, width) space.
        var stack: [(Int, Int)] = [(0, n - 1)]
        while let (lo, hi) = stack.popLast() {
            if hi - lo <= 1 { continue }
            let ax = points[lo].x, ay = points[lo].y, aw = widths[lo]
            let bx = points[hi].x, by = points[hi].y, bw = widths[hi]
            let dx = bx - ax, dy = by - ay
            let segLenSq = dx * dx + dy * dy
            var maxRatio = 0.0
            var splitIdx = -1
            for i in (lo + 1)..<hi {
                let t: Double
                if segLenSq > 1e-8 {
                    t = BrushMath.clamp(((points[i].x - ax) * dx + (points[i].y - ay) * dy) / segLenSq, 0, 1)
                } else {
                    t = Double(i - lo) / Double(hi - lo)
                }
                let px = ax + dx * t
                let py = ay + dy * t
                let pw = aw + (bw - aw) * t
                let posErr = hypot(points[i].x - px, points[i].y - py) / posTol
                let wErr = abs(widths[i] - pw) / widthTol
                var err = max(posErr, wErr)
                if storeAngles {
                    let da = atan2(sin(points[hi].azimuth - points[lo].azimuth), cos(points[hi].azimuth - points[lo].azimuth))
                    let pa = points[lo].azimuth + da * t
                    let aDiff = abs(atan2(sin(points[i].azimuth - pa), cos(points[i].azimuth - pa)))
                    err = max(err, aDiff / 0.045)
                }
                if err > maxRatio {
                    maxRatio = err
                    splitIdx = i
                }
            }
            if maxRatio > 1.0, splitIdx > lo, splitIdx < hi {
                keep[splitIdx] = true
                stack.append((lo, splitIdx))
                stack.append((splitIdx, hi))
            }
        }
        var out = [BakedInkNode]()
        out.reserveCapacity(n / 3 + 2)
        for i in 0..<n where keep[i] {
            out.append(BakedInkNode(x: quantize(points[i].x), y: quantize(points[i].y), w: quantize(widths[i]),
                                    a: storeAngles ? quantizeAng(points[i].azimuth) : nil))
        }
        return out
    }

    // A separate stream owns the GPU prefix. Keep mutable taper and predictions
    // together, never advancing the committed damper with speculative samples.
    typealias MeshSink = ([InkPoint],[Double]) -> Void
    func mesh(_ stroke: InkStroke, predictions: [InkPoint], finished: Bool = false,
              append: @escaping MeshSink, tail: @escaping MeshSink) {
        var unused = [CGPath]()
        var unusedSpine = [BakedInkNode]()
        while stroke.points.count > cursor + strideSize + 28 {
            _ = Self.build(stroke,from:cursor,to:cursor+strideSize,predictions:[],finished:false,
                           state:&state,grain:&unused,spineOut:&unusedSpine,sink:append)
            cursor += strideSize
        }
        var copy = state
        _ = Self.build(stroke,from:cursor,to:stroke.points.count+predictions.count-1,
                       predictions:predictions,finished:finished,state:&copy,grain:&unused,spineOut:&unusedSpine,sink:tail)
    }

    private static func build(_ stroke: InkStroke, from start: Int, to end: Int,
                              predictions: [InkPoint], finished: Bool, state: inout State, grain: inout [CGPath],
                              spineOut: inout [BakedInkNode],
                              sink: MeshSink? = nil) -> CGPath {
        let real = stroke.points
        // Calligraphy relies on causal flowFilter coordinates; skipping non-causal lookahead curve fairing
        // prevents already-drawn corners behind the nib from shifting/shrinking as new samples arrive.
        let faired = (stroke.tool != .shape && stroke.tool != .highlighter && stroke.tool != .calligraphyBrush && stroke.shapeKind == nil && real.count >= 4)
            ? BrushMath.fairLocalSlice(real: real, start: start, end: min(end, real.count - 1), baseWidth: stroke.baseWidth)
            : (offset: 0, points: real)
        func sample(_ index: Int) -> InkPoint {
            let i = max(0, min(index, real.count + predictions.count - 1))
            if i < real.count {
                let local = i - faired.offset
                if local >= 0 && local < faired.points.count {
                    return faired.points[local]
                }
                return real[i]
            }
            return predictions[i - real.count]
        }
        let style = stroke.lineStyle ?? .variable
        let variable = style == .variable && (stroke.tool != .highlighter || stroke.inkVersion == 5 || stroke.inkVersion == 10 || stroke.centeredPressure == true)
        let step = max(1.1, stroke.baseWidth * 0.32)
        let phase = state.length
        var points = [sample(start)]
        var widths = [Double]()
        var lengths = [phase]
        let sharpSplineRad = 75.0 * .pi / 180.0
        let angleStepRad = 8.0 * .pi / 180.0
        for i in start..<end {
            let a = sample(i-1), b = sample(i), c = sample(i+1), d = sample(i+2)
            let distance = hypot(c.x-b.x, c.y-b.y)
            let v1x = b.x - a.x, v1y = b.y - a.y
            let v2x = c.x - b.x, v2y = c.y - b.y
            let v3x = d.x - c.x, v3y = d.y - c.y
            let m1 = hypot(v1x, v1y), m2 = hypot(v2x, v2y), m3 = hypot(v3x, v3y)
            let turn1 = (m1 > 1e-4 && m2 > 1e-4) ? acos(BrushMath.clamp((v1x*v2x + v1y*v2y) / (m1*m2), -1, 1)) : 0.0
            let turn2 = (m2 > 1e-4 && m3 > 1e-4) ? acos(BrushMath.clamp((v2x*v3x + v2y*v3y) / (m2*m3), -1, 1)) : 0.0
            let localTurn = max(turn1, turn2)
            let isSharp = localTurn >= sharpSplineRad
            let resolution = variable ? min(step, 0.22) : min(step, 0.45)
            let nDist = Int(ceil(distance / resolution))
            let nAng = (distance > 0.08 && !isSharp) ? Int(ceil(localTurn / angleStepRad)) : 1
            let n = max(1, min(48, max(nDist, nAng)))
            for j in 1...n {
                let t = Double(j) / Double(n)
                var p: InkPoint
                if j == n {
                    p = c
                } else if isSharp {
                    // Keep intentional sharp corners crisp with zero overshoot.
                    p = BrushMath.interpolatePoint(b, c, t: t)
                } else {
                    p = BrushMath.centripetalCatmullRom(a, b, c, d, t)
                    let limit = distance * (stroke.tool == .calligraphyBrush ? 0.14 : 0.35)
                    let x = b.x + (c.x-b.x)*t, y = b.y + (c.y-b.y)*t
                    p.x = BrushMath.clamp(p.x, x-limit, x+limit)
                    p.y = BrushMath.clamp(p.y, y-limit, y+limit)
                }
                let last = points[points.count-1]
                let ds = hypot(p.x-last.x, p.y-last.y)
                if ds < 0.0001 { continue }
                state.length += ds
                lengths.append(state.length)
                points.append(p)
            }
        }
        let path = CGMutablePath()
        let calAspect = BrushMath.calligraphyAspect(for: stroke)
        let storeCalAngles = stroke.tool == .calligraphyBrush && calAspect < 0.99
        if points.count < 2 {
            var p = points[0]
            let calligraphyEntryParam = BrushMath.clamp(stroke.flowEntry ?? ToolSettings.CalligraphyDefaults.entry, 0, 1)
            let w: Double
            if variable && storeCalAngles {
                let effPressure = BrushMath.lerp(p.pressure, max(p.pressure, 0.36), 0.35 + 0.65 * calligraphyEntryParam)
                let baseAngle = (stroke.nibAngleDegrees ?? 45.0) * .pi / 180.0
                let calNib: Double
                if p.altitude > 0.01 && p.altitude < 1.34 {
                    let liveAngle = state.nibDamper.update(
                        azimuth: p.azimuth + 10.5 * .pi / 180.0,
                        altitude: p.altitude,
                        followRoll: true
                    )
                    let tiltBlend = BrushMath.smoothstep(1.34, 1.08, p.altitude)
                    calNib = BrushMath.lerp(baseAngle, liveAngle, tiltBlend)
                } else {
                    calNib = baseAngle
                }
                let exitFloor = stroke.baseWidth * BrushMath.lerp(0.20, 0.035, BrushMath.clamp(stroke.flowTaper ?? ToolSettings.CalligraphyDefaults.taper, 0, 1))
                let rawW = BrushMath.calligraphyWidth(stroke, pressure: effPressure, speed: 0,
                                                    direction: calNib, nib: calNib, altitude: p.altitude)
                w = max(min(0.12, exitFloor), max(exitFloor, rawW))
                p.azimuth = calNib
                if let sink { sink([p], [w]); return path }
                spineOut = [BakedInkNode(x: (p.x * 200.0).rounded() / 200.0,
                                         y: (p.y * 200.0).rounded() / 200.0,
                                         w: (w * 200.0).rounded() / 200.0,
                                         a: (calNib * 100.0).rounded() / 100.0)]
                return Self.ribbonPath(from: spineOut, aspect: calAspect)
            }
            w = variable ? BrushMath.width(for: stroke, point: p, direction: 0, velocity: 0) : stroke.baseWidth
            if let sink { sink(points,[w]); return path }
            path.addEllipse(in: CGRect(x:p.x-w/2, y:p.y-w/2, width:w, height:w))
            return path
        }
        if sink == nil { grain = graphite(stroke, points: points) }
        if !variable {
            if let sink { sink(points,Array(repeating:stroke.baseWidth,count:points.count)); return path }
            path.addLines(between: points.map(\.cgPoint))
            let w = stroke.baseWidth
            let center: CGPath
            switch style {
            case .dashed:
                center = path.copy(dashingWithPhase: phase, lengths: [max(4.5,w*2.8), max(3.5,w*2.2)])
            case .dotted:
                center = path.copy(dashingWithPhase: phase, lengths: [0.01, max(3.5,w*2.2)])
            default: center = path
            }
            return center.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 2)
        }
        let sharp = BrushMath.clamp(stroke.tipSharpness, 0, 1)
        // Look back by distance: sparse fast flicks and dense slow samples both
        // get a continuous profile. Never extend ink beyond a measured tip.
        let last = sample(end)
        var prior = last
        var travel = 0.0
        for index in stride(from: end-1, through: start, by: -1) {
            let p = sample(index)
            travel += hypot(prior.x-p.x,prior.y-p.y)
            prior = p
            if travel >= max(1.6, stroke.baseWidth*2.2) || last.time-prior.time >= 0.04 { break }
        }
        let speed = travel / max(0.004, last.time-prior.time)
        let scaledEndSpeed = speed * (1.8 / max(0.35, stroke.baseWidth))
        let pressureDrop = max(0, prior.pressure - last.pressure)
        let motion = BrushMath.smoothstep(35, 360, scaledEndSpeed)
        let release = max(BrushMath.smoothstep(0.012, 0.12, pressureDrop), motion)
        let isCalligraphy = stroke.tool == .calligraphyBrush
        let isFlowBezier = stroke.inkVersion == 5 || stroke.inkVersion == 10 || stroke.tool == .aeroPen || stroke.tool == .inkFeather || isCalligraphy
        let pen = stroke.tool == .fountainPen
        let endChunk = end == real.count + predictions.count - 1
        // Never pinch/shrink variable highlighter tails on lift.
        let lift = stroke.tool != .highlighter && (pen || isFlowBezier) && endChunk && stroke.restedAtLift != true
        let profiled = stroke.inkVersion == 10 && stroke.tool == .aeroPen
        let varHighlighter = stroke.inkVersion == 10 && stroke.tool == .highlighter && style == .variable
        let calibrated = profiled && (stroke.calibratedPressure == true)
        let sensitivity = BrushMath.clamp(stroke.flowFlex ?? 0.85, 0, 1) / 0.85
        let edge = profiled ? BrushMath.smoothstep(0.25, 1, stroke.flowTaper ?? 0.25) : 0
        // Keep profiled end-finish short (1.35..2.2*bw, <=18%) so ink emerges at final rendered width
        // right under the Pencil nib (ZERO delayed widening after writing!) and ends cleanly without a needle spike.
        let desired = profiled
            ? stroke.baseWidth * (1.35 + release * 0.85 + 2.0 * edge)
            : max(2, stroke.baseWidth * (1.25 + release * 2.2))
        let taper = min(desired, min(state.length * (profiled ? 0.18 : 0.36), state.length - phase))
        let short = profiled
            ? BrushMath.smoothstep(stroke.baseWidth * 1.5, max(2.4, stroke.baseWidth * 3.5), state.length)
            : BrushMath.smoothstep(1.2, max(4, stroke.baseWidth * 2), state.length)
        let amount = min(0.91, (0.24 + 0.68 * sharp) * (0.64 + 0.96 * release))
        // Keep the end broad enough for its semicircle to remain visible.
        // Use a near-identical live taper so lifting does not pinch the last frame.
        let rounded = stroke.inkVersion == 3
        let taperAmount = rounded ? min(0.32, amount * 0.38) : amount
        let live = rounded ? 0.90 : 0.85 * motion
        // Keep live and lifted taper strictly identical so lifting never pinches the stroke tail.
        let strength = lift ? short * taperAmount * live : 0
        let flowTaperParam = stroke.flowTaper ?? (isCalligraphy ? ToolSettings.CalligraphyDefaults.taper : (stroke.tool == .aeroPen ? 0.34 : (stroke.tool == .inkFeather ? 0.55 : sharp)))
        let calligraphyEntryParam = BrushMath.clamp(stroke.flowEntry ?? ToolSettings.CalligraphyDefaults.entry, 0, 1)
        let calligraphyFlexParam = BrushMath.clamp(stroke.flowFlex ?? ToolSettings.CalligraphyDefaults.flex, 0, 1)
        let tangentSpan = (profiled || varHighlighter) ? max(0.8, stroke.baseWidth * 1.15) : max(1.2, stroke.baseWidth * 1.15)
        let cornerProbe = max(1.0, stroke.baseWidth * 2.2)
        let calDirTau = max(0.85, stroke.baseWidth * 0.52)
        // Seamless cross-chunk causal history so `strideSize = 40` chunk boundaries never clamp lookback
        // windows or reset calligraphy direction/velocity (eliminating periodic sawtooth width notches).
        let hist = state.history
        let histCount = hist.count
        @inline(__always) func nodePoint(_ gIdx: Int) -> InkPoint {
            gIdx < histCount ? hist[gIdx].point : points[gIdx - histCount]
        }
        @inline(__always) func nodeLength(_ gIdx: Int) -> Double {
            gIdx < histCount ? hist[gIdx].length : lengths[gIdx - histCount]
        }
        for (i, p) in points.enumerated() {
            var currentPointAzimuth = p.azimuth
            let gi = histCount + i
            // Physical arc-length window for tangent & velocity kills sub-point micro-jitter sawteeth!
            var lo = gi
            while lo > 0 && (lengths[i] - nodeLength(lo)) < tangentSpan { lo -= 1 }
            let a = nodePoint(lo)
            let segDist = i == 0 ? 0.0 : max(0.0, lengths[i] - lengths[i - 1])
            let rawV: Double
            let direction: Double
            if isCalligraphy {
                // Strictly causal backward arc-length velocity & arc-smoothed tangent for calligraphy:
                // zero lookahead so already-drawn ink never changes width or chisel angle as new samples arrive.
                let rawDir: Double
                if lo < gi {
                    let dt = max(0.002, p.time - a.time)
                    rawV = max(0.0, lengths[i] - nodeLength(lo)) / dt
                    rawDir = atan2(p.y - a.y, p.x - a.x)
                } else {
                    rawV = 0.0
                    rawDir = state.direction ?? ((stroke.nibAngleDegrees ?? 45.0) * .pi / 180.0)
                }
                if let prevDir = state.direction {
                    if segDist > 0 {
                        let alpha = 1.0 - exp(-segDist / calDirTau)
                        let diff = atan2(sin(rawDir - prevDir), cos(rawDir - prevDir))
                        let nextDir = prevDir + diff * alpha
                        state.direction = nextDir
                        direction = nextDir
                    } else {
                        direction = prevDir
                    }
                } else {
                    state.direction = rawDir
                    direction = rawDir
                }
            } else {
                var hi = i
                while hi < points.count - 1 && (lengths[hi] - lengths[i]) < tangentSpan { hi += 1 }
                let b = (hi == points.count - 1 && hi == i) ? sample(end + 1) : points[hi]
                let dt = max(0.002, b.time - a.time)
                rawV = hypot(b.x - a.x, b.y - a.y) / dt
                direction = atan2(b.y - a.y, b.x - a.x)
            }
            // Ramp velocity thinning in smoothly from touchdown (lengths == 0 has v = 0 at live dot)
            // so a fast launch stroke never retroactively thins points[0] after lift.
            let startSpeedRamp = BrushMath.smoothstep(0, max(0.8, stroke.baseWidth * 1.2), lengths[i])
            let v = rawV * startSpeedRamp
            var w: Double
            if isFlowBezier {
                let dampedNib = state.nibDamper.update(
                    azimuth: p.azimuth,
                    altitude: p.altitude,
                    followRoll: stroke.followsPencil == true
                )
                switch stroke.tool {
                case .aeroPen where profiled:
                    w = BrushMath.penWidth(stroke, pressure: p.pressure, speed: v,
                                           direction: direction, nib: dampedNib)
                    // Subtle corner-bloat moderation at sharp bends (e.g. 横-折 pause) without flattening curves.
                    var cLo = i
                    while cLo > 0 && (lengths[i] - lengths[cLo]) < cornerProbe { cLo -= 1 }
                    var cHi = i
                    while cHi < points.count - 1 && (lengths[cHi] - lengths[i]) < cornerProbe { cHi += 1 }
                    if cLo < i && i < cHi {
                        let u1x = p.x - points[cLo].x, u1y = p.y - points[cLo].y
                        let u2x = points[cHi].x - p.x, u2y = points[cHi].y - p.y
                        let m1 = hypot(u1x, u1y), m2 = hypot(u2x, u2y)
                        if m1 > 0.12 && m2 > 0.12 {
                            let ang = acos(BrushMath.clamp((u1x * u2x + u1y * u2y) / (m1 * m2), -1, 1))
                            let bend = BrushMath.smoothstep(32.0 * .pi / 180.0, 85.0 * .pi / 180.0, ang)
                            let excess = BrushMath.smoothstep(1.02, 1.48, w / max(0.01, stroke.baseWidth))
                            w *= 1.0 - 0.18 * bend * excess
                        }
                    }
                case .highlighter where varHighlighter:
                    // Gentle pressure-sensitive variable highlighter with no heavy chisel or lag so low-curvature curves never shrink.
                    var hlCopy = stroke
                    hlCopy.flowChisel = min(0.16, stroke.flowChisel ?? 0.10)
                    hlCopy.flowFlex = min(0.48, stroke.flowFlex ?? 0.42)
                    w = max(stroke.baseWidth * 0.62, BrushMath.penWidth(hlCopy, pressure: p.pressure, speed: v * 0.5, direction: direction, nib: dampedNib))
                case .calligraphyBrush:
                    // Curvature-moderated oblique cut angle (切锋) + causal direction smoothing eliminates
                    // rapid S-bend thickness pinching (忽粗忽细), while touchdown entry bridging shapes crisp
                    // Figure-2 顿笔 heads without a thin-wire-hanging-sausage startup artifact.
                    let pencilTilted = p.altitude > 0.01 && p.altitude < 1.34
                    let calNib: Double
                    if pencilTilted {
                        let liveAngle = state.nibDamper.update(
                            azimuth: p.azimuth + 10.5 * .pi / 180.0,
                            altitude: p.altitude,
                            followRoll: true
                        )
                        let tiltBlend = BrushMath.smoothstep(1.34, 1.08, p.altitude)
                        let baseAngle = (stroke.nibAngleDegrees ?? 45.0) * .pi / 180.0
                        calNib = BrushMath.lerp(baseAngle, liveAngle, tiltBlend)
                    } else {
                        calNib = (stroke.nibAngleDegrees ?? 45.0) * .pi / 180.0
                    }
                    currentPointAzimuth = calNib
                    var bendMod = 0.0
                    var cLo = gi
                    while cLo > 0 && (lengths[i] - nodeLength(cLo)) < cornerProbe { cLo -= 1 }
                    var cMid = gi
                    while cMid > cLo && (lengths[i] - nodeLength(cMid)) < cornerProbe * 0.5 { cMid -= 1 }
                    if cLo < cMid && cMid < gi {
                        let pLo = nodePoint(cLo)
                        let pMid = nodePoint(cMid)
                        let u1x = pMid.x - pLo.x, u1y = pMid.y - pLo.y
                        let u2x = p.x - pMid.x, u2y = p.y - pMid.y
                        let m1 = hypot(u1x, u1y), m2 = hypot(u2x, u2y)
                        if m1 > 0.12 && m2 > 0.12 {
                            let ang = acos(BrushMath.clamp((u1x * u2x + u1y * u2y) / (m1 * m2), -1, 1))
                            bendMod = BrushMath.smoothstep(22.0 * .pi / 180.0, 75.0 * .pi / 180.0, ang)
                        }
                    }
                    let baseChisel = BrushMath.clamp(stroke.flowChisel ?? ToolSettings.CalligraphyDefaults.chisel, 0, 0.60)
                    let effChisel = baseChisel * (1.0 - 0.38 * bendMod)

                    let entrySpan = max(1.8, stroke.baseWidth * 2.2)
                    let scaledEntryV = rawV * (2.4 / max(0.5, stroke.baseWidth))
                    let slowStart = 1.0 - BrushMath.smoothstep(150, 620, scaledEntryV)
                    let effPressure: Double
                    if lengths[i] < entrySpan {
                        let tEntry = BrushMath.clamp(lengths[i] / entrySpan, 0, 1)
                        let rampBridge = slowStart * (1.0 - BrushMath.smoothstep(0.0, 0.78, tEntry)) * (0.35 + 0.65 * calligraphyEntryParam)
                        effPressure = BrushMath.lerp(p.pressure, max(p.pressure, 0.36), rampBridge)
                    } else {
                        effPressure = p.pressure
                    }
                    w = BrushMath.calligraphyWidth(stroke, pressure: effPressure, speed: v,
                                                   direction: direction, nib: calNib, altitude: p.altitude,
                                                   effectiveChisel: effChisel)
                    if lengths[i] < entrySpan {
                        let tEntry = BrushMath.clamp(lengths[i] / entrySpan, 0, 1)
                        let downBias = BrushMath.smoothstep(0.30, 0.85, sin(direction))
                        let pressWeight = BrushMath.smoothstep(0.08, 0.34, effPressure)
                        let deliberate = max(pressWeight, slowStart * (0.68 + 0.32 * downBias))
                        // Crisp shoulder crown peaking early at tEntry~0.20 (顿笔起笔) then tapering cleanly into bony waist
                        let crown = sin(min(1.0, tEntry * 2.5) * .pi * 0.5) * (1.0 - BrushMath.smoothstep(0.28, 1.0, tEntry))
                        let vertHeadGain = 1.0 + 0.36 * downBias
                        let dunBoost = 0.36 * calligraphyEntryParam * deliberate * slowStart * vertHeadGain * crown
                        let fastSweep = BrushMath.smoothstep(240, 720, scaledEntryV) * (1.0 - pressWeight)
                        let luFengCut = 0.36 * calligraphyEntryParam * fastSweep * (1.0 - BrushMath.smoothstep(0.0, 0.70, tEntry))
                        w *= max(0.45, 1.0 + dunBoost - luFengCut)
                    }
                case .aeroPen:
                    let flex = stroke.flowFlex ?? 0.78
                    let chisel = stroke.flowChisel ?? 0.08
                    w = FlowBezier.baseWidth(w0: stroke.baseWidth, pressure: p.pressure,
                                             velocity: v, flex: flex, lambdaV: 0.08, centered: stroke.centeredPressure == true) * FlowBezier.chiselFactor(direction: direction, nibAngle: dampedNib, chisel: chisel)
                case .inkFeather:
                    let flex = stroke.flowFlex ?? 0.78
                    let tiltShade = stroke.flowTiltShade ?? 0.68
                    w = FlowBezier.baseWidth(w0: stroke.baseWidth, pressure: p.pressure,
                                             velocity: v, flex: flex, lambdaV: 0.10, highDynamic: true) * FlowBezier.featherTiltGain(altitude: p.altitude, tiltShade: tiltShade)
                    if stroke.inkVersion == 6 {
                        let down = (sin(direction) + 1) * 0.5
                        w *= 0.55 + 0.43 * down
                    }
                default:
                    // Upgraded Fountain Pen (FlowBezier engine)
                    let flex = stroke.flowFlex ?? stroke.pressureSensitivity
                    let chisel = stroke.flowChisel ?? (stroke.followsPencil == true ? 0.16 : 0.08)
                    w = FlowBezier.baseWidth(w0: stroke.baseWidth, pressure: p.pressure,
                                             velocity: v, flex: flex,
                                             lambdaV: stroke.velocityThinning ? 0.08 : 0.04, centered: stroke.centeredPressure == true) * FlowBezier.chiselFactor(direction: direction, nibAngle: dampedNib, chisel: chisel)
                }
            } else {
                w = BrushMath.width(for: stroke, point: p, direction: direction, velocity: v)
            }
            var calCausalRelease = 0.0
            if isCalligraphy {
                let taperStrength = BrushMath.clamp(flowTaperParam, 0, 1)
                let touchdownGuard = max(0.8, stroke.baseWidth * 0.75)
                if taperStrength > 0.02 && lengths[i] > touchdownGuard && p.pressure < 0.38 {
                    var cPrior = p
                    var cTravel = 0.0
                    if gi > 0 {
                        for j in stride(from: gi - 1, through: 0, by: -1) {
                            let cand = nodePoint(j)
                            cTravel += hypot(cPrior.x - cand.x, cPrior.y - cand.y)
                            cPrior = cand
                            if cTravel >= max(1.4, stroke.baseWidth * 1.8) || (p.time - cPrior.time) >= 0.04 { break }
                        }
                    }
                    let cDrop = max(0.0, cPrior.pressure - p.pressure)
                    let cEndSpd = (cTravel / max(0.004, p.time - cPrior.time)) * (1.8 / max(0.35, stroke.baseWidth))
                    let cMotion = BrushMath.smoothstep(35.0, 320.0, cEndSpd)
                    let dropGate = BrushMath.smoothstep(0.025, 0.14, cDrop) * (1.0 - BrushMath.smoothstep(0.10, 0.38, p.pressure))
                    let lightTip = (1.0 - BrushMath.smoothstep(0.04, 0.18, p.pressure)) * max(0.35, cMotion)
                    calCausalRelease = max(dropGate, lightTip)
                    if calCausalRelease > 0.01 {
                        w *= 1.0 - BrushMath.clamp(0.88 * calCausalRelease * taperStrength, 0, 0.90)
                    }
                }
            }
            if rounded && lengths[i] == 0, let ratio = stroke.landingWidthRatio {
                w = stroke.baseWidth * ratio
            }
            if let old = state.width {
                let dist = i == 0 ? 0 : max(0, lengths[i] - lengths[i - 1])
                // Asymmetric arc-length damping: slower upward follow (tauUp) keeps sharp corners sleek
                // and lets width swell naturally just *after* the turn rather than bloating at the vertex.
                let tau: Double
                if isCalligraphy {
                    // Balanced arc-length damping + non-bulbous slope guard prevents sudden pinching & sausage blobs at bends.
                    let tauUp = BrushMath.lerp(0.64, 0.40, calligraphyFlexParam)
                    let baseTauDown = BrushMath.lerp(0.52, 0.30, calligraphyFlexParam)
                    let tauDown = calCausalRelease > 0.15 ? baseTauDown * BrushMath.lerp(1.0, 0.42, calCausalRelease) : baseTauDown
                    tau = max(0.30, stroke.baseWidth * (w > old ? tauUp : tauDown))
                } else if varHighlighter {
                    tau = max(0.30, stroke.baseWidth * 0.32)
                } else if profiled && !calibrated {
                    tau = max(0.20, stroke.baseWidth * (0.50 - 0.20 * edge))
                } else if calibrated {
                    let tauUp = BrushMath.lerp(1.85, 0.85, edge)
                    let tauDown = BrushMath.lerp(0.55, 0.25, edge)
                    tau = max(0.30, stroke.baseWidth * (w > old ? tauUp : tauDown))
                } else {
                    tau = max(0.30, stroke.baseWidth * (w > old ? 0.72 : 0.52))
                }
                let factor = 1 - exp(-dist / tau)
                var nextW = old + (w - old) * factor
                if isCalligraphy && dist > 0 {
                    let inEntryFlare = lengths[i] < max(1.2, stroke.baseWidth * 1.25)
                    let maxGrowRate = inEntryFlare ? 1.45 : BrushMath.lerp(0.75, 1.05, calligraphyFlexParam)
                    let baseShrink = BrushMath.lerp(0.80, 1.12, calligraphyFlexParam)
                    let maxShrinkRate = calCausalRelease > 0.15 ? BrushMath.lerp(baseShrink, 1.85, calCausalRelease) : baseShrink
                    if nextW > old {
                        nextW = min(nextW, old + max(0.015, maxGrowRate * dist))
                    } else {
                        nextW = max(nextW, old - max(0.015, maxShrinkRate * dist))
                    }
                } else if calibrated && nextW > old {
                    let maxGrowRate = BrushMath.lerp(0.28, 0.55, edge)
                    nextW = min(nextW, old + max(0.015, maxGrowRate * dist))
                }
                w = nextW
            }
            if profiled, i > 0 {
                state.widthIntegral += 0.5 * ((state.width ?? w) + w) * (lengths[i] - lengths[i - 1])
            }
            state.width = w
            if varHighlighter {
                widths.append(max(stroke.baseWidth * 0.62, w))
                continue
            }
            if storeCalAngles {
                points[i].azimuth = currentPointAzimuth
            }
            if profiled {
                // Only shape the very tip (never pinch variable highlighter ends). Never feed the taper back into the width filter.
                var entryFactor = 0.0
                if stroke.tool != .highlighter {
                    let taperStrength = BrushMath.clamp(flowTaperParam, 0, 1)
                    // Keep touchdown entry strictly causal (never scaled by `short`) and gentle so the
                    // initial nib contact never retroactively shrinks into a thin dot after lifting.
                    let entry = 1 - BrushMath.smoothstep(0, max(0.8, stroke.baseWidth * (1.0 + edge * 0.6)), lengths[i])
                    entryFactor = entry
                    // Never retroactively pinch the initial touchdown contact; what you write is what stays on lift.
                    let distFromEnd = state.length - lengths[i]
                    let touchdownGuard = max(1.0, stroke.baseWidth * 1.15)
                    if endChunk && lengths[i] > touchdownGuard && taper > 0.08 && distFromEnd < taper && taperStrength > 0.01 {
                        let u = BrushMath.clamp(distFromEnd / taper, 0, 1) // 1 at taper start -> 0 at tip
                        let tip = 1 - u
                        // Gentle Notability-style rounded finish (~14-24% cut at default taper=0.25; never a sharp needle!).
                        let activeRatio = min(1, taperStrength / 0.25)
                        let restScale = stroke.restedAtLift == true ? 0.50 : 1.0
                        let baseCut = BrushMath.lerp(0.14, 0.68, edge) * activeRatio * restScale
                        let flickBonus = BrushMath.lerp(0.10, 0.18, edge) * release * activeRatio * restScale
                        let cut = BrushMath.clamp(baseCut + flickBonus, 0, 0.86)
                        let profile = tip * tip
                        w *= 1 - short * cut * profile
                    }
                }
                let tailFloorRatio = BrushMath.lerp(max(0.42, 0.62 - 0.20 * sensitivity), 0.10, edge)
                let startFloorRatio = BrushMath.lerp(max(0.46, 0.62 - 0.16 * sensitivity), 0.38, edge)
                let floorRatio = entryFactor > 0.01 ? max(tailFloorRatio, BrushMath.lerp(tailFloorRatio, startFloorRatio, entryFactor)) : tailFloorRatio
                widths.append(max(stroke.baseWidth * floorRatio, w))
                continue
            }
            if isCalligraphy {
                // Strictly causal exit width floor: because calCausalRelease already shaped the current tip
                // using only 0...i, already-committed segments NEVER retroactively thin or recover.
                let taperStrength = BrushMath.clamp(flowTaperParam, 0, 1)
                let exitFloor = stroke.baseWidth * BrushMath.lerp(0.20, 0.035, taperStrength)
                widths.append(max(min(0.12, exitFloor), max(exitFloor, w)))
                continue
            }
            if isFlowBezier {
                if lift && taper > 0.1 {
                    let distFromEnd = state.length - lengths[i]
                    let touchdownGuard = max(1.0, stroke.baseWidth * 1.15)
                    if lengths[i] > touchdownGuard && distFromEnd < taper {
                        let fracRemaining = distFromEnd / taper
                        let liveFactor = 1.0
                        let mult = FlowBezier.smartTaperMultiplier(
                            fractionRemaining: fracRemaining,
                            liftSpeed: speed,
                            pressureDrop: pressureDrop,
                            taper: flowTaperParam * short * liveFactor,
                            restedAtLift: stroke.restedAtLift == true
                        )
                        w *= mult
                    }
                }
            } else if stroke.tool == .fountainPen {
                let light = 1 - BrushMath.smoothstep(0.03, 0.35, p.pressure)
                let entry = 1 - BrushMath.smoothstep(0, max(1,stroke.baseWidth*1.5), lengths[i])
                w *= 1 - 0.10 * sharp * light * entry
                let distFromEnd = state.length - lengths[i]
                let touchdownGuard = max(1.0, stroke.baseWidth * 1.15)
                if endChunk && lengths[i] > touchdownGuard && taper > 0.1 && distFromEnd < taper {
                    let profile = 1 - BrushMath.smoothstep(0, taper, distFromEnd)
                    w *= 1 - strength * profile
                }
            }
            if let ratio = stroke.landingWidthRatio {
                let mix = BrushMath.smoothstep(0, max(1,stroke.baseWidth*1.5), lengths[i])
                w = BrushMath.lerp(stroke.baseWidth * ratio, w, mix)
            }
            widths.append(max(min(0.25, stroke.baseWidth * 0.42), w))
        }
        let keepSpan = max(tangentSpan, cornerProbe, max(1.4, stroke.baseWidth * 1.8)) + 1.0
        let cutoffLen = state.length - keepSpan
        var nextHistory: [(point: InkPoint, length: Double)] = []
        nextHistory.reserveCapacity(32)
        for h in hist where h.length >= cutoffLen {
            nextHistory.append(h)
        }
        if points.count >= 2 {
            for idx in 0..<(points.count - 1) where lengths[idx] >= cutoffLen {
                nextHistory.append((points[idx], lengths[idx]))
            }
            if nextHistory.isEmpty {
                nextHistory.append((points[points.count - 2], lengths[points.count - 2]))
            }
        }
        state.history = nextHistory
        if stroke.tool == .inkFeather && stroke.inkVersion != 6 {
            grain = featherDeposits(stroke, points: points, widths: widths)
        }
        if let sink { sink(points,widths); return path }
        spineOut = compressSpine(points: points, widths: widths, baseWidth: stroke.baseWidth, storeAngles: storeCalAngles)
        return Self.ribbonPath(from: spineOut, aspect: storeCalAngles ? calAspect : 1.0)
    }
}

extension InkStream {
    /// Chunk step weights from the streaming latency tuning pass; the
    /// relative sizes keep frozen-prefix boundaries stable across replays.
    static let chunkStepWeights: [Int] = [
        112, 83, 73, 19, 78, 89, 93, 80, 17, 78, 89, 94, 19,
        14, 12, 14, 10, 19, 11, 122, 15, 125, 5, 127, 14, 121,
    ]

    static var chunkRevision: Int { chunkStepWeights.reduce(0, +) }
}
