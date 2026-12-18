import UIKit

/// One stream per gesture. Only real samples can advance the frozen prefix.
/// Replaying a saved stroke uses the same chunk boundaries as live drawing.
final class InkStream {
    private struct State {
        var width: Double?
        var length = 0.0
    }
    private var prefix: [(CGRect, CGPath)] = []
    private var cursor = 0
    private var state = State()
    private let strideSize = 40

    func color(_ stroke: InkStroke) -> CGColor {
        let alpha: CGFloat
        switch stroke.tool {
        case .highlighter: alpha = stroke.highlighterOpacity ?? 0.38
        case .pencil: alpha = 0.72
        case .ballpoint: alpha = 0.96
        default: alpha = 1
        }
        return StrokeRenderer.inkColor(stroke, alpha: alpha).cgColor
    }

    func path(_ stroke: InkStroke, predictions: [InkPoint], finished: Bool, clip: CGRect) -> CGPath {
        let real = stroke.points
        let result = CGMutablePath()
        guard real.count + predictions.count > 1 else { return result }
        // Leave room for the two spline neighbours and the lift profile.
        while real.count > cursor + strideSize + 16 {
            let end = cursor + strideSize
            let segment = Self.build(stroke, from: cursor, to: end, predictions: [],
                                     finished: false, state: &state)
            prefix.append((segment.boundingBoxOfPath, segment))
            cursor = end
        }
        for (box, segment) in prefix where box.intersects(clip) {
            result.addPath(segment)
        }
        var scratch = state
        let end = real.count + predictions.count - 1
        result.addPath(Self.build(stroke, from: cursor, to: end, predictions: predictions,
                                  finished: finished, state: &scratch))
        return result
    }

    private static func build(_ stroke: InkStroke, from start: Int, to end: Int,
                              predictions: [InkPoint], finished: Bool, state: inout State) -> CGPath {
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
        let startIndex = start
        for i in startIndex..<end {
            let a = sample(i-1), b = sample(i), c = sample(i+1), d = sample(i+2)
            let distance = hypot(c.x-b.x, c.y-b.y)
            let n = max(1, min(24, Int(ceil(distance / step))))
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
                state.length += hypot(p.x-last.x, p.y-last.y)
                lengths.append(state.length)
                points.append(p)
            }
        }
        let path = CGMutablePath()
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
        let last = sample(end), prior = sample(max(0, end-3))
        let speed = hypot(last.x-prior.x, last.y-prior.y) / max(0.002, last.time-prior.time)
        let release = max(BrushMath.smoothstep(0.015, 0.18, prior.pressure-last.pressure),
                          BrushMath.smoothstep(140, 800, speed))
        let canLift = finished && stroke.tool == .fountainPen && stroke.restedAtLift != true
        let taper = min(10, min(state.length * 0.32, state.length - phase))
        let strength = canLift ? sharp * release * BrushMath.smoothstep(1, 6, state.length) : 0
        for (i,p) in points.enumerated() {
            let a = points[max(0,i-1)]
            let b = i == points.count-1 ? sample(end+1) : points[i+1]
            let v = hypot(b.x-a.x, b.y-a.y) / max(0.001, b.time-a.time)
            let direction = atan2(b.y-a.y, b.x-a.x)
            var w = BrushMath.width(for: stroke, point: p, direction: direction, velocity: v)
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
                    let lift = 1 - BrushMath.smoothstep(0, taper, state.length-lengths[i])
                    w *= 1 - 0.88 * strength * lift
                }
            }
            widths.append(max(0.2,w))
        }
        path.addLines(between: BrushMath.ribbonPolygon(points: points, widths: widths))
        path.closeSubpath()
        return path
    }
}
