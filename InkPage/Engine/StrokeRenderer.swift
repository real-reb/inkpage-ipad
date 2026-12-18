import UIKit

/// Draws vector strokes (and notebook templates) into any CGContext whose
/// coordinate system is PDF points with a top-left origin — used identically
/// for the on-screen canvas cache and for flattened PDF export.
enum StrokeRenderer {

    static func drawPage(template: PageTemplate, strokes: [InkStroke],
                         in rect: CGRect, context: CGContext, includeGrain: Bool = true) {
        drawPage(template: template, content: PageContent(strokes: strokes),
                 in: rect, context: context, includeGrain: includeGrain)
    }

    /// Draw order: template, then per layer (bottom to top):
    /// highlighter (under ink) -> images -> ink -> text -> tape.
    /// Hidden layers are skipped; layer opacity multiplies alpha.
    /// Everything except inserted images is vector paths/text, so PDF
    /// export stays resolution-independent.
    static func drawPage(template: PageTemplate, content: PageContent,
                         layers: [InkLayer] = [],
                         in rect: CGRect, context: CGContext, includeGrain: Bool = true) {
        drawTemplate(template, in: rect, context: context)
        let effectiveLayers = layers.isEmpty ? [InkLayer(name: "图层 1")] : layers
        for layer in effectiveLayers where layer.visible {
            context.saveGState()
            context.setAlpha(CGFloat(layer.opacity))
            let inLayer: (UUID?) -> Bool = { id in
                (id ?? effectiveLayers.first?.id) == layer.id
                    || (id != nil && !effectiveLayers.contains { $0.id == id }
                        && layer.id == effectiveLayers.first?.id)
            }
            for stroke in content.strokes
            where stroke.tool == .highlighter && inLayer(stroke.layerID) {
                draw(stroke, context: context, includeGrain: includeGrain)
            }
            for image in content.images where inLayer(image.layerID) {
                drawImage(image, context: context)
            }
            for stroke in content.strokes
            where stroke.tool != .highlighter && inLayer(stroke.layerID) {
                draw(stroke, context: context, includeGrain: includeGrain)
            }
            for text in content.texts where inLayer(text.layerID) {
                drawText(text, context: context)
            }
            for tape in content.tapes where inLayer(tape.layerID) {
                drawTape(tape, context: context)
            }
            context.restoreGState()
        }
    }

    private static let imageCache = NSCache<NSString, UIImage>()

    static func uiImage(for annotation: ImageAnnotation) -> UIImage? {
        let key = annotation.id.uuidString as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        guard let data = Data(base64Encoded: annotation.imageBase64),
              let image = UIImage(data: data) else { return nil }
        imageCache.setObject(image, forKey: key)
        return image
    }

    static func drawImage(_ annotation: ImageAnnotation, context: CGContext) {
        guard let image = uiImage(for: annotation), let cgImage = image.cgImage else { return }
        let rect = CGRect(x: annotation.x, y: annotation.y,
                          width: annotation.width, height: annotation.height)
        context.saveGState()
        // Context is top-left origin; flip back for the bitmap.
        context.translateBy(x: 0, y: rect.minY * 2 + rect.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(cgImage, in: rect)
        context.restoreGState()
    }

    static func textAttributes(_ annotation: TextAnnotation) -> [NSAttributedString.Key: Any] {
        let font = annotation.bold
            ? UIFont.boldSystemFont(ofSize: annotation.fontSize)
            : UIFont.systemFont(ofSize: annotation.fontSize)
        return [.font: font, .foregroundColor: UIColor(hex: annotation.colorHex)]
    }

    static func textHeight(_ annotation: TextAnnotation) -> Double {
        let rect = (annotation.text as NSString).boundingRect(
            with: CGSize(width: annotation.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: textAttributes(annotation), context: nil)
        return max(annotation.fontSize * 1.3, rect.height)
    }

    static func drawText(_ annotation: TextAnnotation, context: CGContext) {
        UIGraphicsPushContext(context)
        let rect = CGRect(x: annotation.x, y: annotation.y,
                          width: annotation.width, height: textHeight(annotation) + 4)
        (annotation.text as NSString).draw(with: rect,
                                           options: [.usesLineFragmentOrigin, .usesFontLeading],
                                           attributes: textAttributes(annotation),
                                           context: nil)
        UIGraphicsPopContext()
    }

    static func drawTape(_ tape: TapeAnnotation, context: CGContext) {
        let points = tape.points.map(\.cgPoint)
        guard points.count > 1 else { return }
        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(tape.width)
        let color = UIColor(hex: tape.colorHex)
        context.setStrokeColor(color.withAlphaComponent(tape.revealed ? 0.18 : 0.92).cgColor)
        context.beginPath()
        context.move(to: points[0])
        for point in points.dropFirst() { context.addLine(to: point) }
        context.strokePath()
        if !tape.revealed {
            context.setStrokeColor(UIColor.white.withAlphaComponent(0.35).cgColor)
            context.setLineWidth(2)
            context.setLineDash(phase: 0, lengths: [7, 9])
            context.beginPath()
            context.move(to: points[0])
            for point in points.dropFirst() { context.addLine(to: point) }
            context.strokePath()
            context.setLineDash(phase: 0, lengths: [])
        }
        context.restoreGState()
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
            let count = max(2, Int(width * 2.4))
            for _ in 0..<count {
                let angle = rng.nextDouble() * 2 * Double.pi
                let radius = (rng.nextDouble() + rng.nextDouble()) / 2 * width / 2
                let x = point.x + cos(angle) * radius
                let y = point.y + sin(angle) * radius
                let size = 0.5 + rng.nextDouble() * 1.1
                let alpha = 0.22 + rng.nextDouble() * 0.38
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
