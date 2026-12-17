import UIKit

/// Draws vector strokes (and notebook templates) into any CGContext whose
/// coordinate system is PDF points with a top-left origin — used identically
/// for the on-screen canvas cache and for flattened PDF export.
enum StrokeRenderer {

    static func drawPage(template: PageTemplate, strokes: [InkStroke],
                         in rect: CGRect, context: CGContext, includeGrain: Bool = true) {
        drawTemplate(template, in: rect, context: context)
        // Highlighter always underneath other ink (Notability behaviour).
        for stroke in strokes where stroke.tool == .highlighter {
            draw(stroke, context: context, includeGrain: includeGrain)
        }
        for stroke in strokes where stroke.tool != .highlighter {
            draw(stroke, context: context, includeGrain: includeGrain)
        }
    }

    static func draw(_ stroke: InkStroke, context: CGContext, includeGrain: Bool = true) {
        guard stroke.points.count >= 1 else { return }
        let step = max(1.2, stroke.baseWidth * 0.35)
        let points = BrushMath.resample(stroke.points, step: step)
        guard points.count >= 2 else {
            // Single tap: draw a dot.
            let point = stroke.points[0]
            let radius = max(stroke.baseWidth / 2, 0.6)
            context.setFillColor(UIColor(hex: stroke.colorHex)
                .withAlphaComponent(CGFloat(BrushMath.alpha(for: stroke, point: point))).cgColor)
            context.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                           width: radius * 2, height: radius * 2))
            return
        }
        let widths = BrushMath.widths(for: stroke, resampled: points)
        let polygon = BrushMath.ribbonPolygon(points: points, widths: widths)
        guard polygon.count >= 3 else { return }

        let baseColor = UIColor(hex: stroke.colorHex)
        // Average alpha keeps the fill single-pass; pencil alpha variation is
        // carried mostly by width + grain, which reads better than banding.
        let averageAlpha = points.reduce(0.0) { $0 + BrushMath.alpha(for: stroke, point: $1) }
            / Double(points.count)
        context.setFillColor(baseColor.withAlphaComponent(CGFloat(averageAlpha)).cgColor)

        context.beginPath()
        context.move(to: polygon[0])
        for point in polygon.dropFirst() { context.addLine(to: point) }
        context.closePath()
        context.fillPath()

        // Round caps (highlighter keeps square caps like a real marker).
        if stroke.tool != .highlighter {
            for (point, width) in [(points.first!, widths.first!), (points.last!, widths.last!)] {
                let radius = width / 2
                context.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                               width: width, height: width))
            }
        }

        if stroke.tool == .pencil && includeGrain {
            drawPencilGrain(stroke: stroke, points: points, widths: widths,
                            color: baseColor, context: context)
        }
    }

    /// Graphite grain: deterministic speckles scattered across the ribbon.
    private static func drawPencilGrain(stroke: InkStroke, points: [InkPoint],
                                        widths: [Double], color: UIColor,
                                        context: CGContext) {
        var seed: UInt64 = 0
        for byte in stroke.id.uuidString.utf8 { seed = seed &* 31 &+ UInt64(byte) }
        var rng = SplitMix64(seed: seed)
        for (index, point) in points.enumerated() {
            let width = widths[index]
            let count = max(1, Int(width * 1.1))
            for _ in 0..<count {
                let angle = rng.nextDouble() * 2 * Double.pi
                let radius = (rng.nextDouble() + rng.nextDouble()) / 2 * width / 2
                let x = point.x + cos(angle) * radius
                let y = point.y + sin(angle) * radius
                let size = 0.4 + rng.nextDouble() * 0.8
                let alpha = 0.10 + rng.nextDouble() * 0.20
                context.setFillColor(color.withAlphaComponent(CGFloat(alpha)).cgColor)
                context.fillEllipse(in: CGRect(x: x - size / 2, y: y - size / 2,
                                               width: size, height: size))
            }
        }
    }

    // MARK: Notebook templates

    static func drawTemplate(_ template: PageTemplate, in rect: CGRect, context: CGContext) {
        guard template != .none else { return }
        let spacing: CGFloat = 28
        let lineColor = UIColor(red: 0.62, green: 0.74, blue: 0.92, alpha: 0.55)
        let marginColor = UIColor(red: 0.95, green: 0.55, blue: 0.55, alpha: 0.5)
        context.saveGState()
        context.setStrokeColor(lineColor.cgColor)
        context.setLineWidth(0.6)

        switch template {
        case .lined, .grid:
            var y = rect.minY + spacing * 2
            while y < rect.maxY - spacing / 2 {
                context.move(to: CGPoint(x: rect.minX, y: y))
                context.addLine(to: CGPoint(x: rect.maxX, y: y))
                y += spacing
            }
            context.strokePath()
            if template == .grid {
                var x = rect.minX + spacing
                while x < rect.maxX - spacing / 2 {
                    context.move(to: CGPoint(x: x, y: rect.minY))
                    context.addLine(to: CGPoint(x: x, y: rect.maxY))
                    x += spacing
                }
                context.strokePath()
            } else {
                context.setStrokeColor(marginColor.cgColor)
                let marginX = rect.minX + 64
                context.move(to: CGPoint(x: marginX, y: rect.minY))
                context.addLine(to: CGPoint(x: marginX, y: rect.maxY))
                context.strokePath()
            }
        case .dotted:
            context.setFillColor(lineColor.cgColor)
            var y = rect.minY + spacing
            while y < rect.maxY - spacing / 2 {
                var x = rect.minX + spacing
                while x < rect.maxX - spacing / 2 {
                    context.fillEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                    x += spacing
                }
                y += spacing
            }
        case .none:
            break
        }
        context.restoreGState()
    }
}

/// Eraser logic shared by canvas and view model.
enum EraserEngine {
    /// Returns updated strokes after erasing at `center` (PDF points).
    static func erase(strokes: [InkStroke], center: CGPoint, radius: Double,
                      mode: EraserMode, highlighterOnly: Bool) -> [InkStroke] {
        var result: [InkStroke] = []
        for stroke in strokes {
            if highlighterOnly && stroke.tool != .highlighter {
                result.append(stroke)
                continue
            }
            switch mode {
            case .whole:
                if !BrushMath.strokeHit(stroke, center: center, radius: radius) {
                    result.append(stroke)
                }
            case .partial:
                result.append(contentsOf: split(stroke, center: center, radius: radius))
            }
        }
        return result
    }

    /// Removes points inside the eraser circle, splitting the stroke into
    /// the surviving runs (each run becomes its own stroke).
    private static func split(_ stroke: InkStroke, center: CGPoint, radius: Double) -> [InkStroke] {
        let reach = radius + stroke.baseWidth / 2
        var runs: [[InkPoint]] = []
        var current: [InkPoint] = []
        for point in stroke.points {
            if hypot(point.x - center.x, point.y - center.y) <= reach {
                if current.count >= 2 { runs.append(current) }
                current = []
            } else {
                current.append(point)
            }
        }
        if current.count >= 2 { runs.append(current) }
        if runs.count == 1 && runs[0].count == stroke.points.count {
            return [stroke] // untouched
        }
        return runs.map { run in
            var copy = stroke
            copy.id = UUID()
            copy.points = run
            return copy
        }
    }
}
