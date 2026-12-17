import Foundation
import UIKit

/// Core brush mathematics: One Euro filtering, Catmull-Rom resampling,
/// pressure / velocity / nib-direction width model, ribbon polygons.
/// See docs/BRUSH_ALGORITHM.md for the derivation and parameter choices.
enum BrushMath {

    static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        min(max(value, lower), upper)
    }

    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * t
    }

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        guard edge1 > edge0 else { return x < edge0 ? 0 : 1 }
        let t = clamp((x - edge0) / (edge1 - edge0), 0, 1)
        return t * t * (3 - 2 * t)
    }

    // MARK: Pressure curve

    /// p' = p^γ, γ mapped from sensitivity so low sensitivity needs a firmer
    /// press to reach full width, high sensitivity blooms early (brush-like).
    static func shapedPressure(_ pressure: Double, sensitivity: Double) -> Double {
        let gamma = lerp(1.6, 0.55, clamp(sensitivity, 0, 1))
        return pow(clamp(pressure, 0, 1), gamma)
    }

    // MARK: Width model

    /// Width (PDF points) for one resampled point of a stroke.
    /// - Parameters:
    ///   - direction: stroke direction angle in radians at this point.
    ///   - velocity: speed in points/second at this point.
    static func width(for stroke: InkStroke, point: InkPoint,
                      direction: Double, velocity: Double) -> Double {
        let p = shapedPressure(point.pressure, sensitivity: stroke.pressureSensitivity)
        switch stroke.tool {
        case .fountainPen:
            let nib = stroke.nibAngleDegrees * Double.pi / 180
            let nibFactor = 0.30 + 0.70 * abs(sin(direction - nib))
            var velocityFactor = 1.0
            if stroke.velocityThinning {
                velocityFactor = clamp(1.15 - velocity / 2500, 0.55, 1.10)
            }
            return stroke.baseWidth * (0.25 + 1.35 * p) * nibFactor * velocityFactor
        case .ballpoint:
            return stroke.baseWidth * (0.92 + 0.08 * p)
        case .pencil:
            let tilt = clamp(1 - point.altitude / (Double.pi / 2), 0, 1)
            return stroke.baseWidth * (0.55 + 0.75 * p) * (1 + 0.8 * tilt)
        case .highlighter:
            let nib = stroke.nibAngleDegrees * Double.pi / 180
            let nibFactor = 0.85 + 0.15 * abs(sin(direction - nib))
            return stroke.baseWidth * nibFactor
        case .eraser, .hand:
            return stroke.baseWidth
        }
    }

    static func alpha(for stroke: InkStroke, point: InkPoint) -> Double {
        switch stroke.tool {
        case .pencil:
            return 0.25 + 0.65 * shapedPressure(point.pressure, sensitivity: stroke.pressureSensitivity)
        case .highlighter:
            return 0.38
        case .ballpoint:
            return 0.96
        default:
            return 1
        }
    }

    // MARK: Resampling (Catmull-Rom, arc-length step)

    static func resample(_ points: [InkPoint], step: Double) -> [InkPoint] {
        guard points.count > 2 else { return points }
        var result: [InkPoint] = [points[0]]
        for i in 0..<(points.count - 1) {
            let p0 = points[max(i - 1, 0)]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = points[min(i + 2, points.count - 1)]
            let distance = hypot(p2.x - p1.x, p2.y - p1.y)
            let subdivisions = max(1, min(24, Int(ceil(distance / max(step, 0.5)))))
            for s in 1...subdivisions {
                let t = Double(s) / Double(subdivisions)
                result.append(catmullRom(p0, p1, p2, p3, t))
                if result.count >= 6000 { return result }
            }
        }
        return result
    }

    private static func catmullRom(_ p0: InkPoint, _ p1: InkPoint,
                                   _ p2: InkPoint, _ p3: InkPoint, _ t: Double) -> InkPoint {
        func spline(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double {
            let t2 = t * t
            let t3 = t2 * t
            return 0.5 * ((2 * b) + (-a + c) * t
                          + (2 * a - 5 * b + 4 * c - d) * t2
                          + (-a + 3 * b - 3 * c + d) * t3)
        }
        func linear(_ a: Double, _ b: Double) -> Double { a + (b - a) * t }
        return InkPoint(
            x: spline(p0.x, p1.x, p2.x, p3.x),
            y: spline(p0.y, p1.y, p2.y, p3.y),
            pressure: clamp(linear(p1.pressure, p2.pressure), 0, 1),
            altitude: linear(p1.altitude, p2.altitude),
            azimuth: linear(p1.azimuth, p2.azimuth),
            time: linear(p1.time, p2.time)
        )
    }

    // MARK: Ribbon polygon

    /// Computes per-point widths (with end taper) for resampled points.
    static func widths(for stroke: InkStroke, resampled points: [InkPoint]) -> [Double] {
        guard !points.isEmpty else { return [] }
        // Cumulative arc length for taper.
        var lengths: [Double] = [0]
        for i in 1..<points.count {
            lengths.append(lengths[i - 1] + hypot(points[i].x - points[i - 1].x,
                                                  points[i].y - points[i - 1].y))
        }
        let total = lengths.last ?? 0
        let taperLength = min(12, total * 0.15)
        let minTaper = 1 - 0.85 * clamp(stroke.tipSharpness, 0, 1)

        return points.enumerated().map { index, point in
            let prev = points[max(index - 1, 0)]
            let next = points[min(index + 1, points.count - 1)]
            let direction = atan2(next.y - prev.y, next.x - prev.x)
            let dt = max(next.time - prev.time, 0.001)
            let velocity = hypot(next.x - prev.x, next.y - prev.y) / dt
            var w = width(for: stroke, point: point, direction: direction, velocity: velocity)
            if stroke.tool != .highlighter, taperLength > 0.5 {
                let fromStart = smoothstep(0, taperLength, lengths[index])
                let fromEnd = smoothstep(0, taperLength, total - lengths[index])
                w *= lerp(minTaper, 1, min(fromStart, fromEnd))
            }
            return max(w, 0.2)
        }
    }

    /// Left/right offset outline of the stroke as a closed polygon.
    static func ribbonPolygon(points: [InkPoint], widths: [Double]) -> [CGPoint] {
        guard points.count >= 2, points.count == widths.count else { return [] }
        var left: [CGPoint] = []
        var right: [CGPoint] = []
        left.reserveCapacity(points.count)
        right.reserveCapacity(points.count)
        for i in points.indices {
            let prev = points[max(i - 1, 0)]
            let next = points[min(i + 1, points.count - 1)]
            var dx = next.x - prev.x
            var dy = next.y - prev.y
            let length = max(hypot(dx, dy), 0.0001)
            dx /= length
            dy /= length
            let half = widths[i] / 2
            // Normal vector (-dy, dx)
            left.append(CGPoint(x: points[i].x - dy * half, y: points[i].y + dx * half))
            right.append(CGPoint(x: points[i].x + dy * half, y: points[i].y - dx * half))
        }
        return left + right.reversed()
    }

    // MARK: Geometry helpers (eraser hit testing)

    static func distance(from point: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> Double {
        let abx = b.x - a.x
        let aby = b.y - a.y
        let lengthSquared = abx * abx + aby * aby
        guard lengthSquared > 0 else {
            return hypot(point.x - a.x, point.y - a.y)
        }
        let t = clamp(((point.x - a.x) * abx + (point.y - a.y) * aby) / lengthSquared, 0, 1)
        let projX = a.x + t * abx
        let projY = a.y + t * aby
        return hypot(point.x - projX, point.y - projY)
    }

    static func strokeHit(_ stroke: InkStroke, center: CGPoint, radius: Double) -> Bool {
        let reach = radius + stroke.baseWidth
        guard stroke.points.count >= 2 else {
            guard let only = stroke.points.first else { return false }
            return hypot(center.x - only.x, center.y - only.y) <= reach
        }
        for i in 0..<(stroke.points.count - 1) {
            if distance(from: center,
                        toSegment: stroke.points[i].cgPoint,
                        stroke.points[i + 1].cgPoint) <= reach {
                return true
            }
        }
        return false
    }
}

/// One Euro Filter (Casiez et al.): strong smoothing at low speed to kill
/// hand tremor, weak smoothing at high speed to avoid lag/tailing.
struct OneEuroFilter {
    private var previousValue: Double?
    private var previousDerivative: Double = 0
    private var previousTime: Double?

    mutating func reset() {
        previousValue = nil
        previousDerivative = 0
        previousTime = nil
    }

    mutating func filter(_ value: Double, timestamp: Double,
                         minCutoff: Double, beta: Double) -> Double {
        guard let prevValue = previousValue, let prevTime = previousTime else {
            previousValue = value
            previousTime = timestamp
            return value
        }
        let dt = max(timestamp - prevTime, 1.0 / 480.0)
        let derivative = (value - prevValue) / dt
        let derivativeAlpha = Self.alpha(cutoff: 1.0, dt: dt)
        let smoothedDerivative = derivativeAlpha * derivative
            + (1 - derivativeAlpha) * previousDerivative
        let cutoff = minCutoff + beta * abs(smoothedDerivative)
        let valueAlpha = Self.alpha(cutoff: cutoff, dt: dt)
        let result = valueAlpha * value + (1 - valueAlpha) * prevValue
        previousValue = result
        previousDerivative = smoothedDerivative
        previousTime = timestamp
        return result
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2 * Double.pi * cutoff)
        return 1.0 / (1.0 + tau / dt)
    }

    /// Maps the user-facing stabilization slider (0...1) to filter params.
    static func parameters(stabilization: Double) -> (minCutoff: Double, beta: Double) {
        let s = BrushMath.clamp(stabilization, 0, 1)
        return (minCutoff: BrushMath.lerp(6.0, 0.7, s),
                beta: BrushMath.lerp(0.030, 0.004, s))
    }
}

/// Deterministic RNG so pencil grain looks identical on screen and in export.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextDouble() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}
