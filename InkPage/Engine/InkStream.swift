import UIKit

/// One stream per gesture. Only real samples can advance the frozen prefix.
/// Replaying a saved stroke uses the same chunk boundaries as live drawing.
final class InkStream {
    private struct State {
        var width: Double?
        var length = 0.0
    }
    private var prefix: [(CGRect, CGPath, [CGPath])] = []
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
    private var cursor = 0
    private var state = State()
    private let strideSize = 40

    func color(_ stroke: InkStroke) -> CGColor {
        let alpha: CGFloat
        switch stroke.tool {
        case .highlighter: alpha = stroke.highlighterOpacity ?? 0.38
        case .pencil:
            if stroke.inkVersion == 4 {
                let force = BrushMath.normalizedPressure(stroke.points.first?.pressure ?? 0)
                alpha = stroke.points.count == 1 ? 0.28 + 0.72 * force : 0.32
            } else { alpha = 0.72 }
        case .ballpoint: alpha = 0.96
        default: alpha = 1
        }
        return StrokeRenderer.inkColor(stroke, alpha: alpha).cgColor
    }

    func path(_ stroke: InkStroke, predictions: [InkPoint], finished: Bool, clip: CGRect) -> CGPath {
        let real = stroke.points
        let result = CGMutablePath()
        deposits = []
        let bands = stroke.inkVersion == 4 ? (0..<5).map { _ in CGMutablePath() } : []
        func merge(_ paths: [CGPath]) {
            for (band, path) in zip(bands, paths) where !path.isEmpty { band.addPath(path) }
        }
        guard real.count + predictions.count > 1 else { return result }
        // Leave room for the two spline neighbours and the lift profile.
        while real.count > cursor + strideSize + 16 {
            let end = cursor + strideSize
            var grain = [CGPath]()
            let segment = Self.build(stroke, from: cursor, to: end, predictions: [],
                                     finished: false, state: &state, grain: &grain)
            prefix.append((segment.boundingBoxOfPath, segment, grain))
            cursor = end
        }
        for (box, segment, grain) in prefix where box.intersects(clip) {
            merge(grain)
            result.addPath(segment)
        }
        var grain = [CGPath]()
        var scratch = state
        let end = real.count + predictions.count - 1
        result.addPath(Self.build(stroke, from: cursor, to: end, predictions: predictions,
                                  finished: finished, state: &scratch, grain: &grain))
        merge(grain)
        deposits = bands
        return result
    }

    private static func build(_ stroke: InkStroke, from start: Int, to end: Int,
                              predictions: [InkPoint], finished: Bool, state: inout State, grain: inout [CGPath]) -> CGPath {
        let real = stroke.points
        func sample(_ index: Int) -> InkPoint {
            let i = max(0, min(index, real.count + predictions.count - 1))
            return i < real.count ? real[i] : predictions[i - real.count]
        }
        let style = stroke.lineStyle ?? .variable
        let variable = style == .variable && stroke.tool != .highlighter
        let step = max(1.1, stroke.baseWidth * 0.32)
        let phase = state.length
        var points = [sample(start)]
        var widths = [Double]()
        var lengths = [phase]
        for i in start..<end {
            let a = sample(i-1), b = sample(i), c = sample(i+1), d = sample(i+2)
            let distance = hypot(c.x-b.x, c.y-b.y)
            let resolution = variable ? min(step,0.55) : step
            let n = max(1, min(48, Int(ceil(distance / resolution))))
            let dot = (b.x-a.x)*(c.x-b.x) + (b.y-a.y)*(c.y-b.y)
            let corner = dot < 0 || distance < 0.25
            for j in 1...n {
                let t = Double(j) / Double(n)
                var p = j == n ? c : BrushMath.catmullRom(a, b, c, d, t)
                if j != n {
                    // Limit overshoot around short hooks and direction reversals.
                    let limit = distance * (corner ? 0.035 : 0.14)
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
        if points.count < 2 {
            let p = points[0]
            let w = variable ? BrushMath.width(for: stroke, point: p, direction: 0, velocity: 0) : stroke.baseWidth
            path.addEllipse(in: CGRect(x:p.x-w/2, y:p.y-w/2, width:w, height:w))
            return path
        }
        grain = graphite(stroke, points: points)
        if !variable {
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
            if travel >= max(2.5, stroke.baseWidth*1.6) || last.time-prior.time >= 0.04 { break }
        }
        let speed = travel / max(0.004, last.time-prior.time)
        let motion = BrushMath.smoothstep(20, 320, speed)
        let release = max(BrushMath.smoothstep(0.015, 0.15, prior.pressure-last.pressure), motion)
        let pen = stroke.tool == .fountainPen
        let endChunk = end == real.count + predictions.count - 1
        let lift = pen && endChunk && stroke.restedAtLift != true
        let desired = max(2, stroke.baseWidth * (1.25 + release * 2.2))
        let taper = min(desired, min(state.length * 0.36, state.length - phase))
        let short = BrushMath.smoothstep(1.2, max(4, stroke.baseWidth*2), state.length)
        let amount = min(0.91, (0.24 + 0.68 * sharp) * (0.64 + 0.96 * release))
        // Keep the end broad enough for its semicircle to remain visible.
        // Use a near-identical live taper so lifting does not pinch the last frame.
        let rounded = stroke.inkVersion == 3
        let taperAmount = rounded ? min(0.32, amount * 0.38) : amount
        let live = rounded ? 0.90 : 0.55 * motion
        let strength = lift ? short * taperAmount * (finished ? 1 : live) : 0
        for (i,p) in points.enumerated() {
            let a = points[max(0,i-1)]
            let b = i == points.count-1 ? sample(end+1) : points[i+1]
            let v = hypot(b.x-a.x, b.y-a.y) / max(0.001, b.time-a.time)
            let direction = atan2(b.y-a.y, b.x-a.x)
            var w = BrushMath.width(for: stroke, point: p, direction: direction, velocity: v)
            if rounded && lengths[i] == 0, let ratio = stroke.landingWidthRatio {
                w = stroke.baseWidth * ratio
            }
            if let old = state.width {
                let dist = i == 0 ? 0 : lengths[i]-lengths[i-1]
                let factor = 1 - exp(-dist / (w > old ? 2.6 : 1.6))
                w = old + (w-old)*factor
            }
            state.width = w
            if stroke.tool == .fountainPen {
                let light = 1 - BrushMath.smoothstep(0.03, 0.35, p.pressure)
                let entry = 1 - BrushMath.smoothstep(0, max(1,stroke.baseWidth*1.5), lengths[i])
                w *= 1 - 0.35 * sharp * light * entry
                if taper > 0.1 {
                    let profile = 1 - BrushMath.smoothstep(0, taper, state.length-lengths[i])
                    w *= 1 - strength * profile
                }
            }
            if let ratio = stroke.landingWidthRatio {
                let mix = BrushMath.smoothstep(0, max(1,stroke.baseWidth*1.5), lengths[i])
                w = BrushMath.lerp(stroke.baseWidth * ratio, w, mix)
            }
            widths.append(max(0.2,w))
        }
        // A reversal swaps the ribbon edges. Join two round caps in one fill.
        func appendRun(_ first: Int, _ last: Int) {
            let polygon = BrushMath.ribbonPolygon(points: Array(points[first...last]),
                                                   widths: Array(widths[first...last]))
            path.addLines(between: polygon)
            path.closeSubpath()
        }
        var run = 0
        for i in 1..<(points.count-1) {
            let u = points[i].x-points[i-1].x, v = points[i].y-points[i-1].y
            let x = points[i+1].x-points[i].x, y = points[i+1].y-points[i].y
            if u*x + v*y < 0 {
                appendRun(run,i)
                run = i
            }
        }
        appendRun(run, points.count-1)
        return path
    }
}
