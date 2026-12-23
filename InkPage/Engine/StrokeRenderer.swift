import SwiftUI
import UIKit

/// Draws vector strokes (and notebook templates) into any CGContext whose
/// coordinate system is PDF/world points with a top-left origin — used identically
/// for the on-screen canvas cache and for flattened PDF export.
enum StrokeRenderer {
    // Check the full value: editing geometry can preserve a stroke's ID.
    private final class Ribbon {
        let source: InkStroke
        let path: CGPath
        let color: CGColor
        let deposits: [CGPath]

        init(_ source: InkStroke, path: CGPath, color: CGColor, deposits: [CGPath] = []) {
            self.deposits = deposits
            self.source = source
            self.path = path
            self.color = color
        }

        func translationOffset(for stroke: InkStroke) -> CGPoint? {
            if source == stroke { return .zero }
            guard source.points.count == stroke.points.count,
                  let a0 = source.points.first,
                  let b0 = stroke.points.first,
                  source.tool == stroke.tool,
                  source.colorHex == stroke.colorHex,
                  source.baseWidth == stroke.baseWidth,
                  source.pressureSensitivity == stroke.pressureSensitivity,
                  source.nibAngleDegrees == stroke.nibAngleDegrees,
                  source.followsPencil == stroke.followsPencil,
                  source.tipSharpness == stroke.tipSharpness,
                  source.velocityThinning == stroke.velocityThinning,
                  source.tiltShading == stroke.tiltShading,
                  source.minWidthFactor == stroke.minWidthFactor,
                  source.shapeKind == stroke.shapeKind,
                  source.centeredPressure == stroke.centeredPressure,
                  source.shapeFilled == stroke.shapeFilled,
                  source.shapeRoundedCorners == stroke.shapeRoundedCorners,
                  source.lineStyle == stroke.lineStyle,
                  source.highlighterOpacity == stroke.highlighterOpacity,
                  source.graphiteSeed == stroke.graphiteSeed,
                  source.pencilOpacity == stroke.pencilOpacity,
                  source.inkVersion == stroke.inkVersion,
                  source.calibratedPressure == stroke.calibratedPressure,
                  source.restedAtLift == stroke.restedAtLift,
                  source.landingWidthRatio == stroke.landingWidthRatio,
                  source.flowFlex == stroke.flowFlex,
                  source.flowTaper == stroke.flowTaper,
                  source.flowChisel == stroke.flowChisel,
                  source.flowInkDensity == stroke.flowInkDensity,
                  source.flowTiltShade == stroke.flowTiltShade,
                  source.flowFeatherGrain == stroke.flowFeatherGrain else {
                return nil
            }
            let dx = b0.x - a0.x
            let dy = b0.y - a0.y
            for i in 0..<source.points.count {
                let a = source.points[i]
                let b = stroke.points[i]
                if abs((b.x - a.x) - dx) > 1e-4 || abs((b.y - a.y) - dy) > 1e-4 ||
                   a.pressure != b.pressure || a.altitude != b.altitude ||
                   a.azimuth != b.azimuth || a.time != b.time {
                    return nil
                }
            }
            return CGPoint(x: dx, y: dy)
        }

        func fill(in context: CGContext) {
            context.setFillColor(color)
            context.beginPath()
            context.addPath(path)
            context.fillPath()
            StrokeRenderer.drawGraphite(source, outline: path, deposits: deposits, context: context)
        }

        func fill(in context: CGContext, offset: CGPoint) {
            if offset == .zero {
                fill(in: context)
                return
            }
            context.saveGState()
            context.translateBy(x: offset.x, y: offset.y)
            fill(in: context)
            context.restoreGState()
        }
    }

    static func drawGraphite(_ stroke: InkStroke, outline: CGPath, deposits: [CGPath], context: CGContext) {
        guard !deposits.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(outline)
        context.clip()
        if stroke.tool == .inkFeather {
            let density = BrushMath.clamp(stroke.flowInkDensity ?? 0.65, 0, 1)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(stroke.baseWidth * 2.2)
            // First 3 bands: pressure-driven ink density layers
            let bandAlpha = CGFloat(0.18 * density)
            if bandAlpha > 0.01 {
                context.setStrokeColor(inkColor(stroke, alpha: bandAlpha).cgColor)
                for path in deposits.prefix(3) where !path.isEmpty {
                    context.addPath(path)
                    context.strokePath()
                }
            }
            // Last path: subtle dry-brush / paper grain micro-flecks (lightly lifts edge pigment)
            if deposits.count >= 4, !deposits[3].isEmpty {
                context.setBlendMode(.destinationOut)
                context.setFillColor(UIColor.black.withAlphaComponent(0.32).cgColor)
                context.addPath(deposits[3])
                context.fillPath()
            }
            return
        }
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(stroke.baseWidth * 2.35)
        context.setStrokeColor(inkColor(stroke, alpha: 0.44).cgColor)
        for path in deposits where !path.isEmpty {
            context.addPath(path)
            context.strokePath()
        }
    }

    private static let ribbons: NSCache<NSUUID, Ribbon> = {
        let cache = NSCache<NSUUID, Ribbon>()
        cache.totalCostLimit = 32 * 1024 * 1024
        cache.countLimit = 6000
        return cache
    }()


    static func drawPage(template: PageTemplate, strokes: [InkStroke],
                         in rect: CGRect, context: CGContext, includeGrain: Bool = true) {
        drawPage(template: template, content: PageContent(strokes: strokes),
                 in: rect, context: context, includeGrain: includeGrain)
    }

    /// Draw order: template, then per layer (bottom to top):
    /// images -> highlighter -> ink -> text -> tape.
    /// Optional `cullRect` skips off-screen items on huge infinite whiteboards.
    static func drawPage(template: PageTemplate, content: PageContent,
                         layers: [InkLayer] = [],
                         in rect: CGRect,
                         cullRect: CGRect? = nil,
                         context: CGContext, includeGrain: Bool = true, infiniteBoard: Bool = false,
                         replay: InkReplay? = nil,
                         dimmedStrokeIDs: Set<UUID> = [],
                         dimmedTapeIDs: Set<UUID> = [],
                         dimmedMarkupIDs: Set<UUID> = [],
                         paperStyle: PaperStyle? = nil,
                         nightPaper: Bool = false,
                         preferSprites: Bool = false,
                         spatialIndex: EraseGrid? = nil) {
        let effectiveStyle = paperStyle ?? PaperStyle(template: template)
        drawTemplate(effectiveStyle, in: rect, context: context, infiniteBoard: infiniteBoard, nightPaper: nightPaper)
        let effectiveLayers = layers.isEmpty ? [InkLayer(name: "图层 1")] : layers
        let visibleRect = cullRect?.insetBy(dx: -80, dy: -80)

        let ids = Set(effectiveLayers.map(\.id))
        let first = effectiveLayers[0].id
        func owner(_ id: UUID?) -> UUID {
            guard let id, ids.contains(id) else { return first }
            return id
        }
        let sourceStrokes: [InkStroke]
        if let visibleRect, let spatialIndex, !content.ranked {
            sourceStrokes = spatialIndex.visible(in: visibleRect)
        } else {
            sourceStrokes = content.strokes
        }
        let grouped = Dictionary(grouping: sourceStrokes) { owner($0.layerID) }
        for layer in effectiveLayers where layer.visible {
            let strokes = grouped[layer.id] ?? []
            context.saveGState()
            context.setAlpha(CGFloat(layer.opacity))
            func paint(_ stroke: InkStroke) {
                let dimmed = dimmedStrokeIDs.contains(stroke.id)
                if dimmed {
                    context.saveGState()
                    context.setAlpha(CGFloat(layer.opacity) * 0.20)
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                }
                defer {
                    if dimmed {
                        context.endTransparencyLayer()
                        context.restoreGState()
                    }
                }
                let effOpacity = CGFloat(layer.opacity) * (dimmed ? 0.20 : 1.0)
                guard let replay, let onset = replay.offset(stroke),
                      replay.elapsed - onset < (stroke.points.last?.time ?? 0) else {
                    if stroke.tool == .pencil, [7,8,9].contains(stroke.inkVersion ?? 0), stroke.shapeKind == nil {
                        if infiniteBoard {
                            drawDust(stroke,context:context,opacity: dimmed ? 1.0 : effOpacity, preferSprites: preferSprites)
                        } else {
                            paintGraphite(stroke,context, dimmed ? 1.0 : effOpacity, preferSprites: preferSprites)
                        }
                        return
                    }
                    draw(stroke, context: context, includeGrain: includeGrain, preferSprites: preferSprites)
                    return
                }
                let cursor = replay.elapsed - onset
                if stroke.tool == .pencil && (stroke.inkVersion == 7 || stroke.inkVersion == 8 || stroke.inkVersion == 9 || stroke.inkVersion == 11) && stroke.shapeKind == nil {
                    drawDust(stroke, context: context, cursor: cursor, opacity: effOpacity, preferSprites: preferSprites)
                    return
                }
                var future = stroke
                if cursor >= 0, stroke.shapeKind == nil, stroke.tool != .shape,
                   let i = stroke.points.firstIndex(where: { $0.time > cursor }), i > 0 {
                    var p = stroke.points[i-1]
                    let b = stroke.points[i]
                    let f = (cursor - p.time) / max(0.000001, b.time - p.time)
                    p.x += (b.x - p.x) * f
                    p.y += (b.y - p.y) * f
                    p.pressure += (b.pressure - p.pressure) * f
                    p.time = cursor
                    var past = stroke
                    past.points = Array(stroke.points[..<i]) + [p]
                    future.points = [p] + Array(stroke.points[i...])
                    draw(past, context: context, includeGrain: includeGrain, cacheGeometry: false)
                }
                context.saveGState()
                context.setAlpha(effOpacity * 0.22)
                draw(future, context: context, includeGrain: includeGrain, cacheGeometry: cursor < 0)
                context.restoreGState()
            }
            let inLayer: (UUID?) -> Bool = { id in
                (id ?? effectiveLayers.first?.id) == layer.id
                    || (id != nil && !effectiveLayers.contains { $0.id == id }
                        && layer.id == effectiveLayers.first?.id)
            }
            for markup in content.pdfMarkups where inLayer(markup.layerID) {
                let box = markup.unionBounds
                if let visibleRect, !box.isNull, !box.intersects(visibleRect) { continue }
                let dimmed = dimmedMarkupIDs.contains(markup.id)
                if dimmed {
                    context.saveGState()
                    context.setAlpha(CGFloat(layer.opacity) * 0.20)
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                }
                drawPDFMarkup(markup, context: context)
                if dimmed {
                    context.endTransparencyLayer()
                    context.restoreGState()
                }
            }
            if content.ranked {
                var order: [UUID:Int] = [:]
                for (i,id) in content.stackOrder(inLayer).enumerated() { order[id] = i }
                enum Part { case ink(InkStroke), photo(ImageAnnotation), box(TextAnnotation), tape(TapeAnnotation) }
                var entries: [(Int,Part)] = []
                for v in strokes { entries.append((order[v.id] ?? 0,.ink(v))) }
                for v in content.images where inLayer(v.layerID) { entries.append((order[v.id] ?? 0,.photo(v))) }
                for v in content.texts where inLayer(v.layerID) { entries.append((order[v.id] ?? 0,.box(v))) }
                for v in content.tapes where inLayer(v.layerID) { entries.append((order[v.id] ?? 0,.tape(v))) }
                for (_,part) in entries.sorted(by: { $0.0 < $1.0 }) {
                    switch part {
                    case .ink(let v):
                        if let visibleRect, !InkGeometry.strokeBounds(v).intersects(visibleRect) { continue }
                        paint(v)
                    case .photo(let v):
                        if let visibleRect, !rotatedBounds(CGRect(x:v.x,y:v.y,width:v.width,height:v.height),v.rotation).intersects(visibleRect) { continue }
                        drawImage(v,context:context)
                    case .box(let v): drawText(v,context:context)
                    case .tape(let v):
                        let dimmed = dimmedTapeIDs.contains(v.id)
                        if dimmed { context.saveGState(); context.setAlpha(CGFloat(layer.opacity) * 0.20) }
                        drawTape(v,context:context)
                        if dimmed { context.restoreGState() }
                    }
                }
                context.restoreGState()
                continue
            }
            for image in content.images where image.aboveContent != true && inLayer(image.layerID) {
                let imgRect = rotatedBounds(CGRect(x: image.x, y: image.y, width: image.width, height: image.height), image.rotation)
                if let visibleRect, !imgRect.intersects(visibleRect) { continue }
                drawImage(image, context: context)
            }
            for stroke in strokes
            where stroke.tool == .highlighter {
                if let visibleRect, !InkGeometry.strokeBounds(stroke).intersects(visibleRect) { continue }
                paint(stroke)
            }
            // Batched uniform-ballpoint fast path for dense vectorized ink (20k–50k strokes/page):
            // merges consecutive same-color, same-width strokes into one CGContext path draw.
            var batchActive = false
            var batchColorHex = ""
            var batchWidth: CGFloat = 0
            func flushVectorBatch() {
                guard batchActive else { return }
                context.strokePath()
                context.restoreGState()
                batchActive = false
            }
            for stroke in strokes
            where stroke.tool != .highlighter {
                if let visibleRect, !InkGeometry.strokeBounds(stroke).intersects(visibleRect) { continue }
                if stroke.inkVersion == 12,
                   stroke.tool == .ballpoint,
                   stroke.lineStyle == .uniform,
                   stroke.shapeKind == nil,
                   replay == nil,
                   !dimmedStrokeIDs.contains(stroke.id),
                   !stroke.points.isEmpty {
                    let qWidth = max(0.35, (CGFloat(stroke.baseWidth) * 4.0).rounded() / 4.0)
                    if !batchActive || stroke.colorHex != batchColorHex || abs(qWidth - batchWidth) > 0.01 {
                        flushVectorBatch()
                        context.saveGState()
                        context.setStrokeColor(UIColor(hex: stroke.colorHex).withAlphaComponent(0.98).cgColor)
                        context.setLineCap(.round)
                        context.setLineJoin(.round)
                        context.setLineWidth(qWidth)
                        context.beginPath()
                        batchColorHex = stroke.colorHex
                        batchWidth = qWidth
                        batchActive = true
                    }
                    let firstPt = stroke.points[0].cgPoint
                    context.move(to: firstPt)
                    if stroke.points.count == 1 {
                        context.addLine(to: CGPoint(x: firstPt.x + 0.01, y: firstPt.y))
                    } else {
                        for p in stroke.points.dropFirst() {
                            context.addLine(to: p.cgPoint)
                        }
                    }
                    continue
                }
                flushVectorBatch()
                paint(stroke)
            }
            flushVectorBatch()
            for text in content.texts where inLayer(text.layerID) {
                if let visibleRect, !actualTextRect(text).intersects(visibleRect) { continue }
                drawText(text, context: context)
            }
            for tape in content.tapes where inLayer(tape.layerID) {
                if let visibleRect {
                    let tapeBounds = InkGeometry.bounds(of: tape.points.map(\.cgPoint))
                        .insetBy(dx: -tape.width, dy: -tape.width)
                    if !tapeBounds.intersects(visibleRect) { continue }
                }
                let dimmed = dimmedTapeIDs.contains(tape.id)
                if dimmed { context.saveGState(); context.setAlpha(CGFloat(layer.opacity) * 0.20) }
                drawTape(tape, context: context)
                if dimmed { context.restoreGState() }
            }
            for image in content.images where image.aboveContent == true && inLayer(image.layerID) {
                let imgRect = rotatedBounds(CGRect(x: image.x, y: image.y, width: image.width, height: image.height), image.rotation)
                if let visibleRect, !imgRect.intersects(visibleRect) { continue }
                drawImage(image, context: context)
            }
            context.restoreGState()
        }
    }

    private static let imageCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    static func uiImage(for annotation: ImageAnnotation) -> UIImage? {
        let key = annotation.id.uuidString as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        guard let data = Data(base64Encoded: annotation.imageBase64),
              let image = UIImage(data: data) else { return nil }
        let decoded = image.preparingForDisplay() ?? image
        let bytes = decoded.cgImage.map { $0.bytesPerRow * $0.height } ?? data.count
        imageCache.setObject(decoded, forKey: key, cost: bytes)
        return decoded
    }

    static func drawImage(_ annotation: ImageAnnotation, context: CGContext) {
        guard let image = uiImage(for: annotation), let cgImage = image.cgImage else { return }
        let rect = CGRect(x: annotation.x, y: annotation.y,
                          width: annotation.width, height: annotation.height)
        let activeCrop = annotation.cropRect?.clamped() ?? .full
        let sourceImage: CGImage
        if !activeCrop.isFull {
            let fullBounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
            let pixelRect = CGRect(
                x: floor(activeCrop.x * Double(cgImage.width)),
                y: floor(activeCrop.y * Double(cgImage.height)),
                width: max(1, round(activeCrop.width * Double(cgImage.width))),
                height: max(1, round(activeCrop.height * Double(cgImage.height)))
            ).intersection(fullBounds)
            sourceImage = (!pixelRect.isEmpty ? cgImage.cropping(to: pixelRect) : nil) ?? cgImage
        } else {
            sourceImage = cgImage
        }
        context.saveGState()
        rotate(annotation.rotation, origin: rect.origin, context: context)
        context.translateBy(x: rect.midX, y: rect.midY)
        context.scaleBy(x: annotation.mirroredX == true ? -1 : 1, y: annotation.mirroredY == true ? 1 : -1)
        if let mask = annotation.cropMaskPoints, mask.count >= 3 {
            let maskPath = CGMutablePath()
            let cw = max(activeCrop.width, 0.0001)
            let ch = max(activeCrop.height, 0.0001)
            for (idx, pt) in mask.enumerated() {
                let u = (pt.x - activeCrop.x) / cw
                let v = (pt.y - activeCrop.y) / ch
                let local = CGPoint(x: (u - 0.5) * rect.width, y: (0.5 - v) * rect.height)
                if idx == 0 { maskPath.move(to: local) } else { maskPath.addLine(to: local) }
            }
            maskPath.closeSubpath()
            context.addPath(maskPath)
            context.clip()
        } else if annotation.roundedMedia == true {
            let box = CGRect(x:-rect.width/2,y:-rect.height/2,width:rect.width,height:rect.height)
            context.addPath(UIBezierPath(roundedRect:box,cornerRadius:min(12,min(rect.width,rect.height)*0.08)).cgPath)
            context.clip()
        }
        context.draw(sourceImage, in: CGRect(x: -rect.width/2, y: -rect.height/2, width: rect.width, height: rect.height))
        context.restoreGState()
    }

    private static func rotate(_ angle: Double?, origin: CGPoint, context: CGContext) {
        guard let angle else { return }
        context.translateBy(x: origin.x, y: origin.y)
        context.rotate(by: angle)
        context.translateBy(x: -origin.x, y: -origin.y)
    }

    static func rotatedBounds(_ rect: CGRect, _ angle: Double?) -> CGRect {
        guard let angle else { return rect }
        return CGRect(origin: .zero, size: rect.size).applying(CGAffineTransform(rotationAngle: angle))
            .offsetBy(dx: rect.minX, dy: rect.minY)
    }

    static func annotationFont(size: CGFloat, bold: Bool, italic: Bool) -> UIFont {
        let font = bold ? UIFont.boldSystemFont(ofSize:size) : UIFont.systemFont(ofSize:size)
        guard italic, let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic)) else { return font }
        return UIFont(descriptor:descriptor,size:size)
    }

    static func textAttributes(_ annotation: TextAnnotation) -> [NSAttributedString.Key: Any] {
        let font = annotationFont(size:annotation.fontSize,bold:annotation.bold,italic:annotation.italic == true)
        return [.font:font,.foregroundColor:UIColor(hex:annotation.colorHex),
                .underlineStyle:annotation.underline == true ? NSUnderlineStyle.single.rawValue : 0]
    }

    static func styledText(_ annotation: TextAnnotation, scale: CGFloat = 1) -> NSAttributedString {
        var copy = annotation
        copy.fontSize *= scale
        let value = NSMutableAttributedString(string:copy.text,attributes:textAttributes(copy))
        for run in copy.runs ?? [] where run.start >= 0 && run.start <= value.length && run.count > 0 && run.count <= value.length-run.start {
            value.setAttributes(run.attributes(copy.fontSize),range:NSRange(location:run.start,length:run.count))
        }
        // Align text baselines cleanly onto BoxPaper ruled/grid lines when lined/grid pattern is active.
        if let paper = copy.paper, paper.isRuledPattern {
            let step = CGFloat(paper.spacing) * scale
            let full = NSRange(location: 0, length: value.length)
            value.enumerateAttributes(in: full) { attrs, range, _ in
                let font = attrs[.font] as? UIFont ?? UIFont.systemFont(ofSize: copy.fontSize)
                let style = (attrs[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                style.minimumLineHeight = step
                if font.lineHeight <= step * 1.12 {
                    style.maximumLineHeight = step
                }
                value.addAttribute(.paragraphStyle, value: style, range: range)
                if font.lineHeight <= step * 1.12 {
                    value.addAttribute(.baselineOffset, value: max(1.0 * scale, (step - font.lineHeight) * 0.18), range: range)
                }
            }
        }
        return value
    }

    private static let textSizeCache: NSCache<NSString, NSValue> = {
        let cache = NSCache<NSString, NSValue>()
        cache.countLimit = 1024
        return cache
    }()

    private static func measuredTextSize(_ annotation: TextAnnotation) -> CGSize {
        let insets = annotation.paper?.contentInsets ?? .zero
        let innerWidth = max(12, annotation.width - insets.left - insets.right)
        let key = "\(annotation.runs?.hashValue ?? 0)-\(annotation.text.hashValue)-\(Int(innerWidth * 2))-\(Int(annotation.fontSize * 4))-\(annotation.bold ? 1 : 0)-\(annotation.italic == true)" as NSString
        if let cached = textSizeCache.object(forKey: key) {
            return cached.cgSizeValue
        }
        let rect = styledText(annotation).boundingRect(
            with: CGSize(width: innerWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil)
        let size = rect.size
        textSizeCache.setObject(NSValue(cgSize: size), forKey: key)
        return size
    }

    static func textHeight(_ annotation: TextAnnotation) -> Double {
        let size = measuredTextSize(annotation)
        let insets = annotation.paper?.contentInsets ?? .zero
        return max(annotation.minimumHeight ?? 0, annotation.fontSize * 1.3 + insets.top + insets.bottom, ceil(size.height) + insets.top + insets.bottom)
    }

    /// Tight actual rendered bounding rectangle of `TextAnnotation`, avoiding the overly wide
    /// default container width so lasso selection and search highlight fit the real characters.
    static func actualTextRect(_ annotation: TextAnnotation) -> CGRect {
        let measured = measuredTextSize(annotation)
        let insets = annotation.paper?.contentInsets ?? .zero
        let hasDeco = annotation.paper?.hasVisibleDecoration == true
        let isEmptyText = annotation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let w = (hasDeco || isEmptyText)
            ? max(48, annotation.width)
            : min(annotation.width, max(annotation.fontSize, ceil(measured.width) + 4 + insets.left + insets.right))
        let h = max(annotation.minimumHeight ?? 0, annotation.fontSize * 1.3 + insets.top + insets.bottom, ceil(measured.height) + 2 + insets.top + insets.bottom, isEmptyText ? 28 : 0)
        return rotatedBounds(CGRect(x: annotation.x, y: annotation.y, width: w, height: h), annotation.rotation)
    }

    static func drawText(_ annotation: TextAnnotation, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        rotate(annotation.rotation, origin: CGPoint(x: annotation.x, y: annotation.y), context: context)
        UIGraphicsPushContext(context)
        let rect = CGRect(x: annotation.x, y: annotation.y,
                          width: annotation.width, height: textHeight(annotation) + 4)
        annotation.paper?.draw(rect, in: context)
        let insets = annotation.paper?.contentInsets ?? .zero
        let textRect = rect.inset(by: insets)
        if !annotation.text.isEmpty {
            styledText(annotation).draw(with: textRect,
                                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                                        context: nil)
        }
        UIGraphicsPopContext()
    }

    static func drawPDFMarkup(_ markup: PDFTextMarkup, context: CGContext) {
        guard !markup.rects.isEmpty else { return }
        let baseColor = UIColor(hex: markup.colorHex)
        context.saveGState()
        defer { context.restoreGState() }
        switch markup.kind {
        case .highlight:
            context.setFillColor(baseColor.withAlphaComponent(CGFloat(BrushMath.clamp(markup.opacity, 0.05, 1.0))).cgColor)
            for rect in markup.rects where !rect.isEmpty {
                // Full glyph coverage (slightly padded top/bottom & sides so glyphs & punctuation are completely covered).
                let padY = max(1.2, rect.height * 0.09)
                let band = rect.insetBy(dx: -1.0, dy: -padY)
                let cr = min(2.4, band.height * 0.14)
                context.addPath(UIBezierPath(roundedRect: band, cornerRadius: cr).cgPath)
            }
            context.fillPath()
        case .underline:
            context.setStrokeColor(baseColor.withAlphaComponent(0.92).cgColor)
            context.setLineCap(.round)
            for rect in markup.rects where !rect.isEmpty {
                let lw = max(1.4, rect.height * 0.085)
                context.setLineWidth(lw)
                let y = rect.maxY - 0.3
                context.beginPath()
                context.move(to: CGPoint(x: rect.minX, y: y))
                context.addLine(to: CGPoint(x: rect.maxX, y: y))
                context.strokePath()
            }
        case .strikethrough:
            context.setStrokeColor(baseColor.withAlphaComponent(0.92).cgColor)
            context.setLineCap(.round)
            for rect in markup.rects where !rect.isEmpty {
                let lw = max(1.4, rect.height * 0.085)
                context.setLineWidth(lw)
                let y = rect.midY + rect.height * 0.04
                context.beginPath()
                context.move(to: CGPoint(x: rect.minX, y: y))
                context.addLine(to: CGPoint(x: rect.maxX, y: y))
                context.strokePath()
            }
        }
    }

    /// Builds a smooth ribbon path for a tape stroke:
    /// - Follows Apple Pencil azimuth angle when drawn with Pencil (falls back to stroke normal for finger/legacy tapes).
    /// - Caps both ends with a subtle 5% curved arc & softly rounded corners (not a rigid 90° rectangle).
    /// - Returns the ribbon outline plus left/right edge paths and dominant direction normal for directional edge shading.
    private static func buildTapeRibbonGeometry(_ tape: TapeAnnotation) -> (
        stripPath: CGPath,
        shadowEdgePath: CGPath,
        highlightEdgePath: CGPath,
        shadowNormal: CGPoint
    )? {
        let samples = tape.points
        guard samples.count > 1 else { return nil }
        let width = max(4, CGFloat(tape.width))
        let halfW = width * 0.5
        let pts = samples.map(\.cgPoint)
        let n = pts.count

        // Snapped straight-line tape: clean 35% rounded arc caps on both ends.
        if tape.shapeKind == .line, tape.isFilledShape != true, let a = pts.first, let b = pts.last {
            let dx = b.x - a.x
            let dy = b.y - a.y
            let segLen = hypot(dx, dy)
            if segLen > 1e-3 {
                let angle = atan2(dy, dx)
                let mid = CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
                let rect = CGRect(x: -segLen * 0.5, y: -halfW, width: segLen, height: width)
                let cornerR = min(width * 0.35, min(halfW, segLen * 0.45))
                var xform = CGAffineTransform(translationX: mid.x, y: mid.y).rotated(by: angle)
                let strip = CGPath(roundedRect: rect, cornerWidth: cornerR, cornerHeight: cornerR, transform: &xform)

                var nx = -dy / segLen
                var ny = dx / segLen
                if nx * 0.45 + ny * 0.89 < 0 {
                    nx = -nx
                    ny = -ny
                }
                let shadowNormal = CGPoint(x: nx, y: ny)
                let localN = CGPoint(x: -dy / segLen, y: dx / segLen)
                let topIsShadow = (localN.x * shadowNormal.x + localN.y * shadowNormal.y) >= 0
                let sSign: CGFloat = topIsShadow ? 1 : -1
                let hSign: CGFloat = -sSign

                let sRail = CGMutablePath()
                sRail.move(to: CGPoint(x: a.x + localN.x * halfW * sSign, y: a.y + localN.y * halfW * sSign))
                sRail.addLine(to: CGPoint(x: b.x + localN.x * halfW * sSign, y: b.y + localN.y * halfW * sSign))

                let hRail = CGMutablePath()
                hRail.move(to: CGPoint(x: a.x + localN.x * halfW * hSign, y: a.y + localN.y * halfW * hSign))
                hRail.addLine(to: CGPoint(x: b.x + localN.x * halfW * hSign, y: b.y + localN.y * halfW * hSign))

                return (strip, sRail, hRail, shadowNormal)
            }
        }

        // 1. Compute smoothed unit stroke tangents at every sample.
        var tangents: [CGPoint] = []
        tangents.reserveCapacity(n)
        for i in 0..<n {
            let a = pts[max(0, i - 1)]
            let b = pts[min(n - 1, i + 1)]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let len = hypot(dx, dy)
            if len > 1e-4 {
                tangents.append(CGPoint(x: dx / len, y: dy / len))
            } else if let prev = tangents.last {
                tangents.append(prev)
            } else {
                tangents.append(CGPoint(x: 1, y: 0))
            }
        }

        // 2. Determine whether Apple Pencil azimuth orientation was captured.
        let usesPencilAngle = samples.contains { $0.pressure > 0.75 || abs($0.azimuth) > 1e-4 }
        var nibs: [CGPoint] = []
        nibs.reserveCapacity(n)
        for i in 0..<n {
            var v: CGPoint
            if usesPencilAngle {
                let az = CGFloat(samples[i].azimuth)
                // Vertical nib bar rotated by Apple Pencil azimuth (perpendicular to pencil barrel).
                v = CGPoint(x: -sin(az), y: cos(az))
            } else {
                let t = tangents[i]
                v = CGPoint(x: -t.y, y: t.x)
            }
            if let prev = nibs.last {
                if v.x * prev.x + v.y * prev.y < 0 {
                    v = CGPoint(x: -v.x, y: -v.y)
                }
                // Gentle angular smoothing so hand micro-jitter doesn't serrate edges.
                let sx = prev.x * 0.62 + v.x * 0.38
                let sy = prev.y * 0.62 + v.y * 0.38
                let sl = hypot(sx, sy)
                if sl > 1e-4 {
                    v = CGPoint(x: sx / sl, y: sy / sl)
                }
            }
            nibs.append(v)
        }

        // 3. Build left & right offset rails, ensuring a minimum thickness even if dragging nearly parallel to the nib.
        let minRailHalf = max(2.0, width * 0.11)
        var leftPts: [CGPoint] = []
        var rightPts: [CGPoint] = []
        leftPts.reserveCapacity(n)
        rightPts.reserveCapacity(n)
        for i in 0..<n {
            let t = tangents[i]
            let nb = nibs[i]
            let perpSin = abs(t.x * nb.y - t.y * nb.x)
            let p = pts[i]
            if usesPencilAngle && perpSin < 0.22 {
                // Blend slightly toward stroke perpendicular only near degenerate parallel drag so ribbon stays solid.
                var pn = CGPoint(x: -t.y, y: t.x)
                if pn.x * nb.x + pn.y * nb.y < 0 { pn = CGPoint(x: -pn.x, y: -pn.y) }
                let minScale = minRailHalf / halfW
                let effX = nb.x * halfW + pn.x * (halfW * minScale * (1 - perpSin / 0.22))
                let effY = nb.y * halfW + pn.y * (halfW * minScale * (1 - perpSin / 0.22))
                leftPts.append(CGPoint(x: p.x + effX, y: p.y + effY))
                rightPts.append(CGPoint(x: p.x - effX, y: p.y - effY))
            } else {
                leftPts.append(CGPoint(x: p.x + nb.x * halfW, y: p.y + nb.y * halfW))
                rightPts.append(CGPoint(x: p.x - nb.x * halfW, y: p.y - nb.y * halfW))
            }
        }

        // 4. Construct closed ribbon path with subtle 5% curved end caps (not flat 90° corners).
        let capBow = max(1.4, width * 0.05)
        let cornerInset = min(capBow, width * 0.05)

        func shift(_ p: CGPoint, along dir: CGPoint, by d: CGFloat) -> CGPoint {
            CGPoint(x: p.x + dir.x * d, y: p.y + dir.y * d)
        }

        let startTan = tangents[0]
        let endTan = tangents[n - 1]
        let startOut = CGPoint(x: -startTan.x, y: -startTan.y)
        let endOut = endTan

        let strip = CGMutablePath()
        let startLeftIn = shift(leftPts[0], along: startTan, by: cornerInset)
        let startRightIn = shift(rightPts[0], along: startTan, by: cornerInset)
        let startCapCtrl = shift(pts[0], along: startOut, by: capBow * 1.45)

        let endLeftIn = shift(leftPts[n - 1], along: CGPoint(x: -endTan.x, y: -endTan.y), by: cornerInset)
        let endRightIn = shift(rightPts[n - 1], along: CGPoint(x: -endTan.x, y: -endTan.y), by: cornerInset)
        let endCapCtrl = shift(pts[n - 1], along: endOut, by: capBow * 1.45)

        // Start curved cap (right -> left with 5% outward arc)
        strip.move(to: startRightIn)
        strip.addQuadCurve(to: shift(rightPts[0], along: nibs[0], by: cornerInset), control: rightPts[0])
        strip.addQuadCurve(to: shift(leftPts[0], along: CGPoint(x: -nibs[0].x, y: -nibs[0].y), by: cornerInset), control: startCapCtrl)
        strip.addQuadCurve(to: startLeftIn, control: leftPts[0])

        // Left rail (smooth midpoint quadratic curves)
        if n > 2 {
            for i in 1..<(n - 1) {
                let mid = CGPoint(x: (leftPts[i].x + leftPts[i + 1].x) * 0.5,
                                  y: (leftPts[i].y + leftPts[i + 1].y) * 0.5)
                strip.addQuadCurve(to: mid, control: leftPts[i])
            }
        }
        strip.addLine(to: endLeftIn)

        // End curved cap (left -> right with 5% outward arc)
        strip.addQuadCurve(to: shift(leftPts[n - 1], along: CGPoint(x: -nibs[n - 1].x, y: -nibs[n - 1].y), by: cornerInset), control: leftPts[n - 1])
        strip.addQuadCurve(to: shift(rightPts[n - 1], along: nibs[n - 1], by: cornerInset), control: endCapCtrl)
        strip.addQuadCurve(to: endRightIn, control: rightPts[n - 1])

        // Right rail back to start
        if n > 2 {
            for i in stride(from: n - 2, through: 1, by: -1) {
                let mid = CGPoint(x: (rightPts[i].x + rightPts[i - 1].x) * 0.5,
                                  y: (rightPts[i].y + rightPts[i - 1].y) * 0.5)
                strip.addQuadCurve(to: mid, control: rightPts[i])
            }
        }
        strip.addLine(to: startRightIn)
        strip.closeSubpath()

        // 5. Compute dominant stroke direction normal biased toward bottom-right light falloff.
        let overallDx = pts[n - 1].x - pts[0].x
        let overallDy = pts[n - 1].y - pts[0].y
        let overallLen = hypot(overallDx, overallDy)
        var shadowNormal: CGPoint
        if overallLen > 1e-3 {
            var nx = -overallDy / overallLen
            var ny = overallDx / overallLen
            // Consistent top-left light source -> shadow falls toward +X/+Y side.
            if nx * 0.45 + ny * 0.89 < 0 {
                nx = -nx
                ny = -ny
            }
            shadowNormal = CGPoint(x: nx, y: ny)
        } else {
            shadowNormal = CGPoint(x: 0.35, y: 0.94)
        }

        // Choose which rail faces the shadow side vs light side.
        let avgNib = nibs[n / 2]
        let leftIsShadowSide = (avgNib.x * shadowNormal.x + avgNib.y * shadowNormal.y) >= 0
        let shadowRail = leftIsShadowSide ? leftPts : rightPts
        let highlightRail = leftIsShadowSide ? rightPts : leftPts

        func makeRailPath(_ rail: [CGPoint]) -> CGPath {
            let p = CGMutablePath()
            p.move(to: rail[0])
            if rail.count > 2 {
                for i in 1..<(rail.count - 1) {
                    let mid = CGPoint(x: (rail[i].x + rail[i + 1].x) * 0.5,
                                      y: (rail[i].y + rail[i + 1].y) * 0.5)
                    p.addQuadCurve(to: mid, control: rail[i])
                }
            }
            p.addLine(to: rail[rail.count - 1])
            return p
        }

        return (strip, makeRailPath(shadowRail), makeRailPath(highlightRail), shadowNormal)
    }

    private static func buildFilledRoundedTapePath(_ points: [CGPoint]) -> CGPath? {
        var verts = points
        if verts.count >= 2, let first = verts.first, let last = verts.last,
           hypot(first.x - last.x, first.y - last.y) < 0.5 {
            verts.removeLast()
        }
        guard verts.count >= 3 else { return nil }
        let path = CGMutablePath()
        // Low-vertex polygons (triangle/rect/pentagon/hexagon): apply smooth rounded corners automatically.
        if verts.count <= 8 {
            let n = verts.count
            var minEdge = CGFloat.greatestFiniteMagnitude
            for i in 0..<n {
                let a = verts[i], b = verts[(i + 1) % n]
                minEdge = min(minEdge, hypot(b.x - a.x, b.y - a.y))
            }
            let radius = min(14.0, max(2.0, minEdge * 0.22))
            let startMid = CGPoint(x: (verts[n - 1].x + verts[0].x) * 0.5,
                                   y: (verts[n - 1].y + verts[0].y) * 0.5)
            path.move(to: startMid)
            for i in 0..<n {
                let curr = verts[i]
                let next = verts[(i + 1) % n]
                let nextMid = CGPoint(x: (curr.x + next.x) * 0.5, y: (curr.y + next.y) * 0.5)
                path.addArc(tangent1End: curr, tangent2End: nextMid, radius: radius)
            }
            path.closeSubpath()
            return path
        }
        // Pre-rounded shapes or ellipses (> 8 sampled vertices)
        path.move(to: verts[0])
        for p in verts.dropFirst() { path.addLine(to: p) }
        path.closeSubpath()
        return path
    }

    static func drawTape(_ tape: TapeAnnotation, context: CGContext) {
        if tape.isFilledShape == true, let fillPath = buildFilledRoundedTapePath(tape.points.map(\.cgPoint)) {
            let fillBounds = fillPath.boundingBoxOfPath
            guard !fillBounds.isNull, !fillBounds.isEmpty else { return }
            let width = max(4, CGFloat(tape.width))
            let base = UIColor(hex: tape.colorHex)
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            let hasHSB = base.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            let darkerEdge = hasHSB
                ? UIColor(hue: h, saturation: min(1, s * 1.15), brightness: max(0.16, b * 0.68), alpha: 1)
                : base

            if tape.revealed {
                context.saveGState()
                context.addPath(fillPath)
                context.setStrokeColor(darkerEdge.withAlphaComponent(0.55).cgColor)
                context.setLineWidth(1.15)
                context.setLineJoin(.round)
                context.setLineDash(phase: 0, lengths: [5, 4])
                context.strokePath()
                context.restoreGState()
                return
            }

            // Covered rounded filled tape patch: 100% opaque body + soft edge shadow + sparse diagonal sheen.
            let shadowDist = min(3.8, max(1.4, width * 0.07))
            let shadowBlur = min(5.5, max(2.2, width * 0.12))
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: shadowDist * 0.55, height: shadowDist),
                blur: shadowBlur,
                color: UIColor.black.withAlphaComponent(0.16).cgColor
            )
            context.addPath(fillPath)
            context.setFillColor(base.withAlphaComponent(1.0).cgColor)
            context.fillPath()
            context.restoreGState()

            context.saveGState()
            context.addPath(fillPath)
            context.clip()
            let stripeStep = max(18.0, width * 0.85)
            let bandWidth = max(3.6, stripeStep * 0.24)
            let diagSpan = fillBounds.height
            context.setStrokeColor(UIColor.white.withAlphaComponent(0.16).cgColor)
            context.setLineWidth(bandWidth)
            context.beginPath()
            var x = fillBounds.minX - diagSpan
            while x <= fillBounds.maxX + diagSpan {
                context.move(to: CGPoint(x: x, y: fillBounds.maxY))
                context.addLine(to: CGPoint(x: x + diagSpan, y: fillBounds.minY))
                x += stripeStep
            }
            context.strokePath()

            // Soft inner edge highlight.
            context.addPath(fillPath)
            context.setStrokeColor(UIColor.white.withAlphaComponent(0.24).cgColor)
            context.setLineWidth(2.2)
            context.setLineJoin(.round)
            context.strokePath()
            context.restoreGState()

            // Crisp outer hairline contour.
            context.saveGState()
            context.addPath(fillPath)
            context.setStrokeColor(darkerEdge.withAlphaComponent(0.25).cgColor)
            context.setLineWidth(0.85)
            context.setLineJoin(.round)
            context.strokePath()
            context.restoreGState()
            return
        }

        guard let geom = buildTapeRibbonGeometry(tape) else { return }
        let stripPath = geom.stripPath
        let stripBounds = stripPath.boundingBoxOfPath
        guard !stripBounds.isNull, !stripBounds.isEmpty else { return }
        let width = max(4, CGFloat(tape.width))
        let base = UIColor(hex: tape.colorHex)

        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        let hasHSB = base.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let darkerEdge = hasHSB
            ? UIColor(hue: h, saturation: min(1, s * 1.15), brightness: max(0.16, b * 0.68), alpha: 1)
            : base

        if tape.revealed {
            context.saveGState()
            context.addPath(stripPath)
            context.setStrokeColor(darkerEdge.withAlphaComponent(0.55).cgColor)
            context.setLineWidth(1.1)
            context.setLineJoin(.round)
            context.setLineDash(phase: 0, lengths: [5, 4])
            context.strokePath()
            context.restoreGState()
            return
        }

        // 1. Direction- & thickness-scaled soft paper edge shadow + 100% opaque matte body (zero text bleed-through!).
        let shadowDist = min(3.8, max(0.9, width * 0.068))
        let shadowBlur = min(5.2, max(1.6, width * 0.115))
        let shadowOffset = CGSize(
            width: geom.shadowNormal.x * shadowDist + 0.35,
            height: geom.shadowNormal.y * shadowDist + 0.45
        )
        let shadowAlpha = min(0.22, max(0.10, 0.09 + width * 0.0028))

        context.saveGState()
        context.setShadow(offset: shadowOffset, blur: shadowBlur, color: UIColor.black.withAlphaComponent(shadowAlpha).cgColor)
        context.addPath(stripPath)
        context.setFillColor(base.withAlphaComponent(1.0).cgColor)
        context.fillPath()
        context.restoreGState()

        // 2. Clipped interior: airy sparse diagonal sheen + directional edge shading (no center dashed line).
        context.saveGState()
        context.addPath(stripPath)
        context.clip()

        let stripeStep = max(18.0, width * 0.85)
        let bandWidth = max(3.6, stripeStep * 0.24)
        let diagSpan = stripBounds.height
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.16).cgColor)
        context.setLineWidth(bandWidth)
        context.beginPath()
        var x = stripBounds.minX - diagSpan
        while x <= stripBounds.maxX + diagSpan {
            context.move(to: CGPoint(x: x, y: stripBounds.maxY))
            context.addLine(to: CGPoint(x: x + diagSpan, y: stripBounds.minY))
            x += stripeStep
        }
        context.strokePath()

        // Directional inner highlight on the light-facing edge & subtle shade on the shadow-facing edge.
        let bevelWidth = min(3.6, max(1.4, width * 0.085))
        context.addPath(geom.highlightEdgePath)
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.28).cgColor)
        context.setLineWidth(bevelWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()

        context.addPath(geom.shadowEdgePath)
        context.setStrokeColor(darkerEdge.withAlphaComponent(0.18).cgColor)
        context.setLineWidth(bevelWidth * 1.1)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()

        // 3. Crisp subtle outer rim contour.
        context.saveGState()
        context.addPath(stripPath)
        context.setStrokeColor(darkerEdge.withAlphaComponent(0.24).cgColor)
        context.setLineWidth(0.8)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()
    }

    // Unit-space vector stamps. Seed by sample order, so a redraw, zoom or
    // export places the exact same grains. No filled ribbon beneath the dust.
    private static let fineDust = makeDust(0)
    private static let mediumDust = makeDust(1)
    private static let texturedDust = makeDust(3)
    private static let broadDust = makeDust(2)

    private static func tier(_ width: Double) -> Int {
        width >= 6 ? 2 : (width >= 3 ? 1 : 0)
    }

    private static func particles(_ level: Int) -> [CGPath] {
        switch level {
        case 3: return texturedDust
        case 2: return broadDust
        case 1: return mediumDust
        default: return fineDust
        }
    }

    private static func makeDust(_ level: Int) -> [CGPath] {
        (0..<64).map { key in
            let path = CGMutablePath()
            var seed = UInt64(key + 1)
            func random() -> Double {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return Double(seed >> 32) / 4294967296.0
            }
            let count = level == 3 ? 9 + (key / 8) * 7 : (4 + (key / 8) * 5) * (level + 1)
            let phase = level == 0 ? 0 : random() * 2 * Double.pi
            for i in 0..<count {
                // Jittered golden angle keeps the core populated without a grid.
                let angle = level == 0 ? 2 * Double.pi * random()
                    : phase + Double(i) * 2.39996323 + (random() - 0.5) * 0.48
                let u = level == 0 ? random() : (Double(i) + random()) / Double(count)
                let grainSize = level == 3 ? 0.019 + 0.054 * pow(random(), 1.6) : 0.0
                let radius = level == 3 ? (0.5 - grainSize) * pow(u, 0.56) : 0.47 * pow(u, level == 0 ? 0.61 : 0.69)
                let x = radius * cos(angle), y = radius * sin(angle)
                let r = level == 3 ? grainSize : (0.032 + random() * 0.051) * (level == 2 ? 0.71 : (level == 1 ? 0.83 : 1))
                let start = random() * 2 * Double.pi
                let gap = random() < 0.62 ? 0.28 + 1.4 * random() : 0
                let center = CGPoint(x:x,y:y)
                path.move(to:CGPoint(x:x+r*cos(start),y:y+r*sin(start)))
                path.addArc(center:center,radius:r,startAngle:start,
                            endAngle:start+2*Double.pi-gap,clockwise:false)
                if gap > 0 {
                    let bite = r * (0.08 + 0.62 * random())
                    path.addLine(to:CGPoint(x:x+bite*cos(start-gap/2),y:y+bite*sin(start-gap/2)))
                }
                path.closeSubpath()
            }
            return path
        }
    }

    static func graphiteSwatch(width:CGFloat, color:Color, density:Double = 0.82) -> some View {
        let clampedDensity = BrushMath.clamp(density, 0.2, 1.0)
        return Canvas { context,size in
            let d = min(11,max(1.6,width))
            let level = 0
            let dust = particles(level)
            let steps = Int((size.width-d)/max(0.4,d*(level == 0 ? 0.25 : 0.22)))
            for i in 0...steps {
                let x = d/2 + CGFloat(i)*((size.width-d)/CGFloat(max(1,steps)))
                let transform = CGAffineTransform(a:d,b:0,c:0,d:d,tx:x,ty:size.height/2)
                let stamp = Path(dust[24 + ((i*5) & 7)]).applying(transform)
                context.fill(stamp,with:.color(color.opacity(0.58 * clampedDensity)))
            }
        }.frame(width:26,height:16)
    }

    static func graphiteLivePreview(width: CGFloat, color: Color, density: Double,
                                    pressureSensitivity: Double, variablePressure: Bool) -> some View {
        let clampedDensity = BrushMath.clamp(density, 0.2, 1.0)
        let clampedSens = BrushMath.clamp(pressureSensitivity, 0, 1)
        let baseW = min(13.0, max(3.6, width * 2.4))
        return Canvas { context, size in
            guard size.width > 24, size.height > 12 else { return }
            let dust = particles(3)
            let padX: CGFloat = 20
            let span = size.width - padX * 2
            let cy = size.height * 0.48
            let amp = size.height * 0.22
            let steps = 76
            for i in 0...steps {
                let t = Double(i) / Double(steps)
                let x = padX + span * CGFloat(t)
                let y = cy - CGFloat(sin(t * .pi * 2)) * amp
                let rawP = 0.12 + 0.88 * t
                let f = variablePressure ? BrushMath.shapedPressure(rawP, sensitivity: clampedSens) : 0.72
                let wFactor = variablePressure ? (0.68 + 0.72 * f) : 1.0
                let d = baseW * CGFloat(wFactor)
                let band = min(4, Int(f * 5))
                let key = band * 8 + ((i * 5) & 7)
                let alpha = (variablePressure ? (0.10 + 0.52 * f) : 0.56) * clampedDensity
                let transform = CGAffineTransform(a: d, b: 0, c: 0, d: d, tx: x, ty: y)
                let stamp = Path(dust[key]).applying(transform)
                context.fill(stamp, with: .color(color.opacity(BrushMath.clamp(alpha, 0.04, 0.95))))
            }
        }
    }

    // Build only the pressure/seed variants used on screen. High pressure
    // must never switch thousands of stamps to individual vector paths.
    private final class DustAtlas {
        let paths: [CGPath]
        let color: CGColor
        let side: Int
        let images = NSCache<NSNumber, CGImage>()
        init(_ paths: [CGPath], color: CGColor, side: Int) {
            self.paths = paths
            self.color = color
            self.side = side
        }
        func image(_ key: Int) -> CGImage? {
            let id = NSNumber(value:key)
            if let image = images.object(forKey:id) { return image }
            guard let c = CGContext(data:nil, width:side, height:side, bitsPerComponent:8,
                                    bytesPerRow:0, space:CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            let d = CGFloat(side)
            c.translateBy(x:d/2,y:d/2)
            c.scaleBy(x:d/1.28,y:d/1.28)
            c.setFillColor(color)
            c.addPath(paths[key])
            c.fillPath()
            guard let image = c.makeImage() else { return nil }
            images.setObject(image,forKey:id)
            return image
        }
    }
    private static let atlases:NSCache<NSString,DustAtlas> = {
        let cache = NSCache<NSString,DustAtlas>()
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 16
        return cache
    }()

    private static func atlas(_ hex:String, ink:CGColor, level:Int, side:Int) -> DustAtlas {
        let id = "\(hex)-\(level)-\(side)" as NSString
        if let existing = atlases.object(forKey:id) { return existing }
        let value = DustAtlas(particles(level),color:ink,side:side)
        atlases.setObject(value,forKey:id,cost:side*side*4*64)
        return value
    }

    // Append-only, scoped to one live stroke. Resume with the exact stamp
    // phase and seed index even when a dirty rect skips a whole block.
    final class DustStream {
        fileprivate var blocks: [(box: CGRect, next: Double, index: Int)] = []
        fileprivate var step = 0.0
    }

    private final class GraphiteTile {
        let stroke: InkStroke
        let image: UIImage
        init(_ stroke:InkStroke, _ image:UIImage) {
            self.stroke = stroke
            self.image = image
        }
    }
    private static let graphiteCache: NSCache<NSString,GraphiteTile> = {
        let c = NSCache<NSString,GraphiteTile>()
        c.totalCostLimit = 64 * 1024 * 1024
        c.countLimit = 128
        return c
    }()

    // World-aligned cells, exact backing density. Never rasterize vector export.
    private static func paintGraphite(_ stroke:InkStroke, _ context:CGContext, _ opacity:CGFloat, preferSprites: Bool = false) {
        if preferSprites {
            drawDust(stroke,context:context,opacity:opacity,preferSprites:true)
            return
        }
        let scale = hypot(context.ctm.a,context.ctm.b)
        guard context.width > 0, scale.isFinite, scale > 0, stroke.points.count >= 12 else {
            drawDust(stroke,context:context,opacity:opacity,preferSprites:preferSprites)
            return
        }
        let pad = stroke.baseWidth * 2
        let area = InkGeometry.strokeBounds(stroke).insetBy(dx:-pad,dy:-pad).intersection(context.boundingBoxOfClipPath)
        guard !area.isEmpty, opacity > 0 else { return }
        let side = 512 / scale
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(opacity)
        for y in Int(floor(area.minY/side))..<Int(ceil(area.maxY/side)) {
            for x in Int(floor(area.minX/side))..<Int(ceil(area.maxX/side)) {
                let cell = CGRect(x:CGFloat(x)*side,y:CGFloat(y)*side,width:side,height:side)
                let key = "\(stroke.id):\(scale):\(x):\(y)" as NSString
                if let tile = graphiteCache.object(forKey:key), tile.stroke == stroke {
                    tile.image.draw(in:cell)
                    continue
                }
                let test = cell.insetBy(dx:-pad,dy:-pad)
                guard zip(stroke.points,stroke.points.dropFirst()).contains(where: { a,b in
                    CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x)+0.001,height:abs(a.y-b.y)+0.001).intersects(test)
                }) else { continue }
                let format = UIGraphicsImageRendererFormat()
                format.scale = scale
                format.preferredRange = .standard
                let image = UIGraphicsImageRenderer(size:cell.size,format:format).image { renderer in
                    renderer.cgContext.translateBy(x:-cell.minX,y:-cell.minY)
                    drawDust(stroke,context:renderer.cgContext)
                }
                graphiteCache.setObject(GraphiteTile(stroke,image),forKey:key,cost:512*512*4)
                image.draw(in:cell)
            }
        }
    }

    static func drawDust(_ stroke:InkStroke, context:CGContext, cursor: Double = .infinity, opacity: CGFloat = 1, stream: DustStream? = nil, preferSprites: Bool = false) {
        guard let first = stroke.points.first else { return }
        let clip = context.boundingBoxOfClipPath.insetBy(dx:-2*stroke.baseWidth,dy:-2*stroke.baseWidth)
        let ink = UIColor(hex:stroke.colorHex)
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(ink.cgColor)
        let pixelScale = hypot(context.ctm.a,context.ctm.b)
        let level = stroke.inkVersion == 11 ? 3 : (stroke.inkVersion == 8 ? tier(stroke.baseWidth) : 0)
        let dust = particles(level)
        let footprint = stroke.baseWidth * pixelScale * 2.88
        let side = footprint <= 16 ? 16 : (footprint <= 32 ? 32 : (footprint <= 64 ? 64 : (footprint <= 128 ? 128 : 256)))
        let sprites = (context.width > 0 || stream != nil || preferSprites)
            ? atlas(stroke.colorHex,ink:ink.cgColor,level:level,side:side) : nil
        if sprites != nil { context.interpolationQuality = .low }
        let soft = stroke.inkVersion == 9 || stroke.inkVersion == 11
        func stamp(_ p:InkPoint, _ index:Int) {
            guard clip.contains(p.cgPoint) else { return }
            let f = BrushMath.pencilPressureFactor(for: stroke, pressure: p.pressure)
            let band = soft ? min(4,Int(f * 5)) : min(7,Int(f * 8))
            let width = BrushMath.width(for:stroke,point:p,direction:0,velocity:0)
            var hash = UInt32(truncatingIfNeeded:index) &+ (stroke.graphiteSeed ?? 0)
            hash = (hash ^ (hash >> 16)) &* 0x7feb352d
            hash = (hash ^ (hash >> 15)) &* 0x846ca68b
            let key = band * 8 + Int(hash >> 29)
            let baseAlpha: Double
            if stroke.pencilOpacity != nil || !BrushMath.pencilHasPressure(stroke) {
                let density = BrushMath.clamp(stroke.pencilOpacity ?? 1.0, 0.2, 1.0)
                if !BrushMath.pencilHasPressure(stroke) {
                    baseAlpha = (soft ? 0.56 : 0.68) * density
                } else {
                    baseAlpha = (soft ? (0.10 + 0.52 * f) : (0.13 + 0.77 * f)) * density
                }
            } else {
                baseAlpha = soft ? (0.12 + 0.48 * f) : (0.13 + 0.77 * f)
            }
            context.setAlpha(CGFloat(baseAlpha) * opacity * (p.time > cursor ? 0.22 : 1))
            if let image = sprites?.image(key) {
                let r = width * 0.64
                context.draw(image,in:CGRect(x:p.x-r,y:p.y-r,width:r*2,height:r*2))
                return
            }
            context.saveGState()
            context.translateBy(x:p.x,y:p.y)
            context.scaleBy(x:width,y:width)
            context.addPath(dust[key])
            context.fillPath()
            context.restoreGState()
        }
        stamp(first,0)
        let step = max(0.04,stroke.baseWidth * (level == 0 ? 0.25 : 0.22))
        var next = step
        var idx = 1
        if let stream, stream.step != step {
            stream.blocks.removeAll(keepingCapacity: true)
            stream.step = step
        }
        var i = 1
        var box = CGRect.null
        while i < stroke.points.count {
            let block = (i-1) / 32
            if let stream, (i-1) % 32 == 0, block < stream.blocks.count {
                let cached = stream.blocks[block]
                if !cached.box.intersects(clip) {
                    next = cached.next
                    idx = cached.index
                    i += 32
                    continue
                }
            }
            let a = stroke.points[i-1], b = stroke.points[i]
            let segment = CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(b.x-a.x)+0.01,height:abs(b.y-a.y)+0.01)
            if let stream, block == stream.blocks.count { box = box.union(segment) }
            defer {
                if let stream, i % 32 == 0, block == stream.blocks.count {
                    stream.blocks.append((box, next, idx))
                    box = .null
                }
                i += 1
            }
            let dx = b.x-a.x, dy = b.y-a.y
            let length = hypot(dx,dy)
            guard length > 0, length.isFinite else { continue }
            let count = max(0, Int(floor((length-next)/step)) + 1)
            if count > 0 && segment.intersects(clip) {
                for j in 0..<count {
                    let t = (next + Double(j)*step)/length
                    var p = a
                    p.x += dx*t
                    p.y += dy*t
                    p.pressure += (b.pressure-a.pressure)*t
                    p.altitude += (b.altitude-a.altitude)*t
                    p.time += (b.time-a.time)*t
                    stamp(p,idx+j)
                }
            }
            next += Double(count)*step-length
            idx += count
        }
    }

    static func freeze(_ stroke: InkStroke, stream: InkStream) {
        let path = stream.path(stroke, predictions: [], finished: true, clip: .infinite)
        let ribbon = Ribbon(stroke, path: path, color: stream.color(stroke), deposits: stream.deposits)
        ribbons.setObject(ribbon, forKey: stroke.id as NSUUID, cost: 1024 + stroke.points.count * (stroke.inkVersion == 4 ? 1280 : 320))
    }

    static func draw(_ stroke: InkStroke, context: CGContext, includeGrain: Bool = true, cacheGeometry: Bool = true, preferSprites: Bool = false) {
        guard !stroke.points.isEmpty else { return }
        if stroke.tool == .pencil && (stroke.inkVersion == 7 || stroke.inkVersion == 8 || stroke.inkVersion == 9 || stroke.inkVersion == 11) && stroke.shapeKind == nil { drawDust(stroke,context:context,preferSprites:preferSprites); return }

        // 1) Crisp geometric rendering for shapes (no Catmull-Rom spline distortion!).
        if stroke.tool == .shape || stroke.shapeKind != nil {
            drawShape(stroke, context: context)
            return
        }

        if stroke.inkVersion == 12 && stroke.tool == .ballpoint && stroke.lineStyle == .uniform && !stroke.points.isEmpty {
            context.saveGState()
            context.setStrokeColor(UIColor(hex: stroke.colorHex).withAlphaComponent(0.98).cgColor)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(max(0.35, CGFloat(stroke.baseWidth)))
            context.beginPath()
            let firstPt = stroke.points[0].cgPoint
            context.move(to: firstPt)
            if stroke.points.count == 1 {
                context.addLine(to: CGPoint(x: firstPt.x + 0.01, y: firstPt.y))
            } else {
                for p in stroke.points.dropFirst() { context.addLine(to: p.cgPoint) }
            }
            context.strokePath()
            context.restoreGState()
            return
        }
        if !includeGrain && stroke.points.count > 1 && stroke.tool != .highlighter {
            context.saveGState()
            context.setStrokeColor(UIColor(hex: stroke.colorHex).cgColor)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(stroke.baseWidth)
            context.beginPath()
            context.move(to:stroke.points[0].cgPoint)
            for p in stroke.points.dropFirst() { context.addLine(to:p.cgPoint) }
            context.strokePath()
            context.restoreGState()
            return
        }
        if stroke.points.count == 1, let ratio = stroke.landingWidthRatio ?? (stroke.inkVersion == 4 ? 1.0 : nil) {
            let center = stroke.points[0].cgPoint
            let radius = stroke.baseWidth * ratio * 0.5
            context.setFillColor(InkStream().color(stroke))
            context.fillEllipse(in: CGRect(x: center.x-radius, y: center.y-radius, width: radius*2, height: radius*2))
            return
        }
        if (stroke.inkVersion == 2 || stroke.inkVersion == 3 || stroke.inkVersion == 4 || stroke.inkVersion == 5 || stroke.tool == .aeroPen || stroke.tool == .inkFeather), stroke.points.count > 1 {
            if cacheGeometry, let cached = ribbons.object(forKey: stroke.id as NSUUID),
               let offset = cached.translationOffset(for: stroke) {
                cached.fill(in: context, offset: offset)
                return
            }
            let stream = InkStream()
            let path = stream.path(stroke, predictions: [], finished: true, clip: .infinite)
            let ribbon = Ribbon(stroke, path: path, color: stream.color(stroke), deposits: stream.deposits)
            ribbon.fill(in: context)
            if cacheGeometry {
                ribbons.setObject(ribbon, forKey: stroke.id as NSUUID,
                                  cost: 1024 + stroke.points.count * (stroke.inkVersion == 4 ? 1280 : 320))
            }
            return
        }

        // 2) Smooth, round-ended, round-joined highlighter (supports solid / dashed / dotted).
        if stroke.tool == .highlighter {
            drawStyledPath(stroke, alpha: stroke.highlighterOpacity ?? 0.38, style: stroke.lineStyle ?? .uniform, context: context)
            return
        }

        // 2b) Dashed, dotted, or uniform-width style chosen in Notability brush popover.
        if let style = stroke.lineStyle, style != .variable {
            let baseAlpha = stroke.tool == .ballpoint ? 0.96 : (stroke.tool == .pencil ? 0.72 : 1.0)
            drawStyledPath(stroke, alpha: baseAlpha, style: style, context: context)
            return
        }

        if cacheGeometry, let cached = ribbons.object(forKey: stroke.id as NSUUID),
           let offset = cached.translationOffset(for: stroke) {
            cached.fill(in: context, offset: offset)
            return
        }
        // 3) Variable-width ribbon strokes (fountain pen, ballpoint, pencil).
        let step = max(1.2, stroke.baseWidth * 0.35)
        let points = BrushMath.resample(stroke.points, step: step)
        guard points.count >= 2 else {
            let point = stroke.points[0]
            let radius = max(BrushMath.width(for: stroke, point: point, direction: 0, velocity: 0) / 2, 0.2)
            context.setFillColor(inkColor(stroke, alpha: BrushMath.alpha(for: stroke, point: point)).cgColor)
            context.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                           width: radius * 2, height: radius * 2))
            return
        }
        let widths = BrushMath.widths(for: stroke, resampled: points)
        let polygon = BrushMath.ribbonPolygon(points: points, widths: widths)
        guard polygon.count >= 3 else { return }

        let averageAlpha = points.reduce(0.0) { $0 + BrushMath.alpha(for: stroke, point: $1) }
            / Double(points.count)
        let path = CGMutablePath()
        path.addLines(between: polygon)
        path.closeSubpath()
        let color = inkColor(stroke, alpha: averageAlpha).cgColor
        let ribbon = Ribbon(stroke, path: path, color: color)
        ribbon.fill(in: context)
        if cacheGeometry {
            let cost = 512 + polygon.count * 32 + stroke.points.count * MemoryLayout<InkPoint>.stride
            ribbons.setObject(ribbon, forKey: stroke.id as NSUUID, cost: cost)
        }

    }

    private static func drawStyledPath(_ stroke: InkStroke, alpha: CGFloat,
                                       style: StrokeLineStyle, context: CGContext) {
        let baseColor = inkColor(stroke, alpha: alpha)
        let step = max(1.4, stroke.baseWidth * 0.25)
        let points = BrushMath.resample(stroke.points, step: step)
        context.saveGState()
        if points.count < 2 {
            let p = stroke.points[0]
            let r = stroke.baseWidth / 2
            context.setFillColor(baseColor.cgColor)
            context.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
            context.restoreGState()
            return
        }
        context.setStrokeColor(baseColor.cgColor)
        context.setLineWidth(CGFloat(stroke.baseWidth))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        switch style {
        case .dashed:
            let dash = CGFloat(max(4.5, stroke.baseWidth * 2.8))
            let gap = CGFloat(max(3.5, stroke.baseWidth * 2.2))
            context.setLineDash(phase: 0, lengths: [dash, gap])
        case .dotted:
            let gap = CGFloat(max(3.5, stroke.baseWidth * 2.2))
            context.setLineDash(phase: 0, lengths: [0.01, gap])
        case .uniform, .variable:
            break
        }
        context.beginPath()
        context.move(to: points[0].cgPoint)
        for p in points.dropFirst() {
            context.addLine(to: p.cgPoint)
        }
        context.strokePath()
        context.setLineDash(phase: 0, lengths: [])
        context.restoreGState()
    }

    private final class CachedShapePath {
        let source: InkStroke
        let path: CGPath
        init(_ source: InkStroke, path: CGPath) {
            self.source = source
            self.path = path
        }
    }

    private static let shapePaths: NSCache<NSUUID, CachedShapePath> = {
        let cache = NSCache<NSUUID, CachedShapePath>()
        cache.countLimit = 2048
        return cache
    }()

    /// Builds a reusable `CGPath` for any shape stroke (used by both cached rendering and 120fps GPU preview).
    static func shapeCGPath(for stroke: InkStroke) -> CGPath {
        if let cached = shapePaths.object(forKey: stroke.id as NSUUID), cached.source == stroke {
            return cached.path
        }
        let pts = stroke.points.map(\.cgPoint)
        let path = CGMutablePath()
        guard !pts.isEmpty else { return path }
        if pts.count == 5,
           hypot(pts[1].x - pts[3].x, pts[1].y - pts[3].y) < 0.01 {
            path.move(to: pts[0])
            path.addLine(to: pts[1])
            path.move(to: pts[2])
            path.addLine(to: pts[1])
            path.addLine(to: pts[4])
        } else {
            let isClosed = pts.count >= 4
                && hypot(pts.first!.x - pts.last!.x, pts.first!.y - pts.last!.y) < 0.5
            path.move(to: pts[0])
            let endIndex = isClosed ? (pts.count - 1) : pts.count
            for i in 1..<endIndex {
                path.addLine(to: pts[i])
            }
            if isClosed { path.closeSubpath() }
        }
        shapePaths.setObject(CachedShapePath(stroke, path: path), forKey: stroke.id as NSUUID)
        return path
    }

    private static func drawShape(_ stroke: InkStroke, context: CGContext) {
        let pts = stroke.points.map(\.cgPoint)
        guard !pts.isEmpty else { return }
        let alpha: CGFloat
        switch stroke.tool {
        case .highlighter: alpha = stroke.highlighterOpacity ?? 0.38
        case .pencil: alpha = 0.25 + 0.75 * (stroke.points.first?.pressure ?? 0.5)
        default: alpha = 1
        }
        let color = inkColor(stroke, alpha: alpha)
        context.saveGState()
        context.setStrokeColor(color.cgColor)
        context.setFillColor(color.cgColor)
        context.setLineWidth(CGFloat(stroke.baseWidth))
        context.setLineCap(.round)
        if let style = stroke.lineStyle {
            switch style {
            case .dashed:
                context.setLineDash(phase: 0, lengths: [CGFloat(max(5, stroke.baseWidth * 3.0)),
                                                        CGFloat(max(3.5, stroke.baseWidth * 2.2))])
            case .dotted:
                context.setLineDash(phase: 0, lengths: [0.01, CGFloat(max(3.5, stroke.baseWidth * 2.2))])
            case .uniform, .variable:
                break
            }
        }

        if pts.count == 1 {
            let r = stroke.baseWidth / 2
            context.fillEllipse(in: CGRect(x: pts[0].x - r, y: pts[0].y - r, width: r * 2, height: r * 2))
            context.restoreGState()
            return
        }

        let isClosed = pts.count >= 4
            && hypot(pts.first!.x - pts.last!.x, pts.first!.y - pts.last!.y) < 0.5
        let rounded = stroke.shapeRoundedCorners ?? false
        if isClosed && !rounded && (stroke.shapeKind == .rectangle || stroke.shapeKind == .triangle || pts.count <= 6) {
            context.setLineJoin(.miter)
            context.setMiterLimit(8)
        } else {
            context.setLineJoin(.round)
        }

        context.beginPath()
        context.addPath(shapeCGPath(for: stroke))
        context.drawPath(using: stroke.shapeFilled == true ? .fillStroke : .stroke)
        context.restoreGState()
    }

    // A fixed paper-space tile keeps graphite stable across redraws and new stroke IDs.
    private static let graphiteTiles: NSCache<NSString, UIColor> = {
        let cache = NSCache<NSString, UIColor>()
        cache.countLimit = 32
        return cache
    }()

    static func inkColor(_ stroke: InkStroke, alpha: CGFloat) -> UIColor {
        let color = UIColor(hex: stroke.colorHex)
        if stroke.tool == .inkFeather && stroke.inkVersion == 6 {
            let grain = BrushMath.clamp(stroke.flowFeatherGrain ?? 0.44,0,1)
            let density = BrushMath.clamp(stroke.flowInkDensity ?? 0.89,0,1)
            let key = "feather6-\(stroke.colorHex)-\(grain)-\(density)" as NSString
            if let cached = graphiteTiles.object(forKey:key) { return cached.withAlphaComponent(alpha) }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 5
            format.opaque = false
            let tile = UIGraphicsImageRenderer(size:CGSize(width:96,height:96),format:format).image { render in
                let c = render.cgContext
                c.setFillColor(color.withAlphaComponent(0.55+0.45*density).cgColor)
                c.fill(CGRect(x:0,y:0,width:96,height:96))
                // Lift pigment inside the tile only. Paper and lower layers stay untouched.
                c.setBlendMode(.destinationOut)
                c.setLineCap(.round)
                var rng = SplitMix64(seed:0xB1989)
                for _ in 0..<Int(220*grain) {
                    let x = rng.nextDouble()*96, y = rng.nextDouble()*96
                    let theta = rng.nextDouble() * Double.pi
                    let length = 1.4 + 6*rng.nextDouble()
                    let dx = length*cos(theta), dy = length*sin(theta)
                    c.setStrokeColor(UIColor.black.withAlphaComponent(0.26+0.61*rng.nextDouble()).cgColor)
                    c.setLineWidth(0.10 + 0.19*rng.nextDouble())
                    c.move(to:CGPoint(x:x,y:y))
                    c.addLine(to:CGPoint(x:x+dx*0.54+0.16,y:y+dy*0.54))
                    c.addLine(to:CGPoint(x:x+dx,y:y+dy))
                    c.strokePath()
                }
                c.setFillColor(UIColor.black.withAlphaComponent(0.22).cgColor)
                for _ in 0..<Int(1900*grain) {
                    c.fillEllipse(in:CGRect(x:rng.nextDouble()*96,y:rng.nextDouble()*96,width:0.26,height:0.16))
                }
            }
            let paint = UIColor(patternImage:tile)
            graphiteTiles.setObject(paint,forKey:key)
            return paint.withAlphaComponent(alpha)
        }
        guard stroke.tool == .pencil else { return color.withAlphaComponent(alpha) }
        let graphite = stroke.inkVersion == 4
        let key = (stroke.colorHex + (graphite ? "-4" : "")) as NSString
        if let tile = graphiteTiles.object(forKey: key) { return tile.withAlphaComponent(alpha) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let tile = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: format).image { renderer in
            let cg = renderer.cgContext
            var rng = SplitMix64(seed: 0xAB739)
            cg.setFillColor(color.withAlphaComponent(graphite ? 0.15 : 0.58).cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            for _ in 0..<(graphite ? 4100 : 2400) {
                let x = rng.nextDouble() * 32, y = rng.nextDouble() * 32
                let size = graphite ? 0.12 + rng.nextDouble() * 0.39 : 0.18 + rng.nextDouble() * 0.64
                cg.setFillColor(color.withAlphaComponent(0.55 + rng.nextDouble() * 0.45).cgColor)
                cg.fillEllipse(in: CGRect(x: x, y: y, width: size * 1.35, height: size))
            }
        }
        let pattern = UIColor(patternImage: tile)
        graphiteTiles.setObject(pattern, forKey: key)
        return pattern.withAlphaComponent(alpha)
    }

    // MARK: Notebook & Whiteboard templates (world-coordinate aligned)

    private static let dotPatterns: NSCache<NSNumber,UIImage> = {
        let cache = NSCache<NSNumber,UIImage>()
        cache.totalCostLimit = 8*1024*1024
        return cache
    }()

    static func drawTemplate(_ template: PageTemplate, in rect: CGRect, context: CGContext, infiniteBoard: Bool = false) {
        drawTemplate(PaperStyle(template: template), in: rect, context: context, infiniteBoard: infiniteBoard, nightPaper: false)
    }

    static func drawTemplate(_ style: PaperStyle, in rect: CGRect, context: CGContext, infiniteBoard: Bool = false, nightPaper: Bool = false) {
        guard rect.width > 0, rect.height > 0 else { return }
        let spacing = CGFloat(max(12.0, min(64.0, style.lineSpacing)))
        let isPagedOrigin = !infiniteBoard && abs(rect.minX) < 0.01 && abs(rect.minY) < 0.01

        context.saveGState()
        defer { context.restoreGState() }

        // 1) Custom Paper Background Color (when non-white and not overridden by Night Paper)
        if !nightPaper && !style.isDefaultWhiteBackground {
            let bgColor = UIColor(hex: style.backgroundHex)
            context.setFillColor(bgColor.cgColor)
            context.fill(rect)
        }

        let darkSurface = nightPaper || style.isDarkBackground
        let lineColor: UIColor = {
            if let hex = style.lineColorHex, !hex.isEmpty {
                return UIColor(hex: hex).withAlphaComponent(0.55)
            }
            if darkSurface {
                return UIColor(white: 1.0, alpha: 0.20)
            }
            return UIColor(red: 0.56, green: 0.69, blue: 0.88, alpha: 0.56)
        }()
        let accentLineColor: UIColor = darkSurface
            ? UIColor(red: 0.96, green: 0.55, blue: 0.55, alpha: 0.50)
            : UIColor(red: 0.86, green: 0.42, blue: 0.44, alpha: 0.52)
        let strongAxisColor: UIColor = darkSurface
            ? UIColor(white: 0.92, alpha: 0.68)
            : UIColor(red: 0.22, green: 0.30, blue: 0.42, alpha: 0.72)
        let labelColor: UIColor = darkSurface
            ? UIColor(white: 0.85, alpha: 0.48)
            : UIColor(red: 0.36, green: 0.44, blue: 0.54, alpha: 0.62)

        context.setStrokeColor(lineColor.cgColor)
        context.setLineWidth(0.6)

        switch style.template {
        case .none:
            break

        case .legalPad, .mixedLines, .tripleColumn, .checklist, .monthly, .staff:
            let area = rect.insetBy(dx: rect.width * 0.06, dy: rect.height * 0.06)
            func rule(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat) {
                context.move(to: CGPoint(x: x, y: y))
                context.addLine(to: CGPoint(x: endX, y: endY))
            }
            if style.template == .monthly {
                let top = area.minY + area.height * 0.08
                for n in 0...7 {
                    let x = area.minX + CGFloat(n) * area.width / 7
                    rule(x, top, x, area.maxY)
                }
                for n in 0...6 {
                    let y = top + CGFloat(n) * (area.maxY - top) / 6
                    rule(area.minX, y, area.maxX, y)
                }
            } else if style.template == .staff {
                for y in stride(from: area.minY, through: area.maxY - spacing, by: spacing * 2.5) {
                    for n in 0..<5 {
                        let line = y + CGFloat(n) * spacing / 4
                        rule(area.minX, line, area.maxX, line)
                    }
                }
            } else {
                let columns = style.template == .tripleColumn ? 3 : 1
                let width = area.width / CGFloat(columns)
                for y in stride(from: area.minY, through: area.maxY, by: spacing) {
                    if style.template == .mixedLines && y > area.minY && y < area.midY { continue }
                    for n in 0..<columns {
                        let x = area.minX + CGFloat(n) * width
                        let gap = columns == 1 ? 0 : width * 0.04
                        rule(x + gap, y, x + width - gap, y)
                    }
                    if style.template == .checklist && y > area.minY {
                        context.addRect(CGRect(x: area.minX + 5, y: y - spacing * 0.7, width: spacing * 0.4, height: spacing * 0.4))
                    }
                }
                if style.template == .legalPad {
                    context.strokePath()
                    context.setStrokeColor(accentLineColor.cgColor)
                    let x = area.minX + area.width * 0.12
                    rule(x, area.minY, x, area.maxY)
                }
            }
            context.strokePath()

        case .lined, .grid:
            let startY = isPagedOrigin
                ? rect.minY + spacing
                : floor(rect.minY / spacing) * spacing
            let endY = rect.maxY
            let inset: CGFloat = !infiniteBoard && style.template == .lined
                ? rect.width * (UserDefaults.standard.bool(forKey: "narrowMargins") ? 0.025 : 0.06) : 0
            var y = startY
            while y <= endY {
                context.move(to: CGPoint(x: rect.minX + inset, y: y))
                context.addLine(to: CGPoint(x: rect.maxX - inset, y: y))
                y += spacing
            }
            context.strokePath()
            if style.template == .grid {
                let startX = isPagedOrigin
                    ? rect.minX + spacing
                    : floor(rect.minX / spacing) * spacing
                let endX = rect.maxX
                var x = startX
                while x <= endX {
                    context.move(to: CGPoint(x: x, y: rect.minY))
                    context.addLine(to: CGPoint(x: x, y: rect.maxY))
                    x += spacing
                }
                context.strokePath()
            }

        case .dotted:
            let density = hypot(context.ctm.a, context.ctm.b)
            if infiniteBoard, density > 0, density <= 3, abs(spacing - 28) < 0.5, !darkSurface {
                let side = spacing * 8
                let pixels = ceil(side * density)
                let key = NSNumber(value: Int(pixels))
                if let image = dotPatterns.object(forKey: key)?.cgImage {
                    context.clip(to: rect)
                    context.draw(image, in: CGRect(x: -spacing / 2, y: -spacing / 2, width: side, height: side), byTiling: true)
                    break
                }
                let format = UIGraphicsImageRendererFormat()
                format.scale = pixels / side
                format.opaque = false
                let tile = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { renderer in
                    let ctx = renderer.cgContext
                    ctx.setFillColor(lineColor.cgColor)
                    for row in 0..<8 {
                        for column in 0..<8 {
                            let x = (CGFloat(column) + 0.5) * spacing
                            let y = (CGFloat(row) + 0.5) * spacing
                            ctx.fillEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                        }
                    }
                }
                dotPatterns.setObject(tile, forKey: key, cost: Int(pixels * pixels * 4))
                if let image = tile.cgImage {
                    context.clip(to: rect)
                    context.draw(image, in: CGRect(x: -spacing / 2, y: -spacing / 2, width: side, height: side), byTiling: true)
                    break
                }
            }
            context.setFillColor(lineColor.cgColor)
            let startY = isPagedOrigin
                ? rect.minY + spacing * 0.5
                : floor(rect.minY / spacing) * spacing
            let endY = rect.maxY
            let startX = isPagedOrigin
                ? rect.minX + spacing * 0.5
                : floor(rect.minX / spacing) * spacing
            let endX = rect.maxX
            var y = startY
            var dotCount = 0
            while y <= endY && dotCount < 25000 {
                var x = startX
                while x <= endX && dotCount < 25000 {
                    context.fillEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                    x += spacing
                    dotCount += 1
                }
                y += spacing
            }

        case .cornell:
            // Classic Cornell Note Layout: Header + Cue Left Column (28%) + Main Notes + Bottom Summary (16%)
            let topH = max(58, rect.height * 0.085)
            let bottomY = rect.maxY - max(105, rect.height * 0.16)
            let cueX = rect.minX + rect.width * 0.28
            let headerY = rect.minY + topH

            // Horizontal rules in main note & summary regions
            context.setStrokeColor(lineColor.cgColor)
            context.setLineWidth(0.55)
            var y = headerY + spacing
            while y < bottomY - 4 {
                context.move(to: CGPoint(x: cueX + 8, y: y))
                context.addLine(to: CGPoint(x: rect.maxX - 18, y: y))
                y += spacing
            }
            var sy = bottomY + spacing
            while sy < rect.maxY - 12 {
                context.move(to: CGPoint(x: rect.minX + 18, y: sy))
                context.addLine(to: CGPoint(x: rect.maxX - 18, y: sy))
                sy += spacing
            }
            context.strokePath()

            // Structural dividers
            context.setStrokeColor(accentLineColor.cgColor)
            context.setLineWidth(1.1)
            context.move(to: CGPoint(x: rect.minX + 14, y: headerY))
            context.addLine(to: CGPoint(x: rect.maxX - 14, y: headerY))
            context.move(to: CGPoint(x: cueX, y: headerY))
            context.addLine(to: CGPoint(x: cueX, y: bottomY))
            context.move(to: CGPoint(x: rect.minX + 14, y: bottomY))
            context.addLine(to: CGPoint(x: rect.maxX - 14, y: bottomY))
            context.strokePath()

            drawTemplateLabel("主题 / 日期", at: CGPoint(x: rect.minX + 20, y: rect.minY + 18), color: labelColor, size: 10)
            drawTemplateLabel("线索 / 关键词", at: CGPoint(x: rect.minX + 20, y: headerY + 8), color: labelColor, size: 9.5)
            drawTemplateLabel("课堂笔记", at: CGPoint(x: cueX + 12, y: headerY + 8), color: labelColor, size: 9.5)
            drawTemplateLabel("总结复盘", at: CGPoint(x: rect.minX + 20, y: bottomY + 7), color: labelColor, size: 9.5)

        case .twoColumn:
            // Mistake / Study Two-Column Layout: Left (Question / Source) | Right (Solution / Reflection)
            let headerY = rect.minY + max(48, rect.height * 0.068)
            let midX = rect.midX

            context.setStrokeColor(lineColor.cgColor)
            context.setLineWidth(0.55)
            var y = headerY + spacing
            while y < rect.maxY - 14 {
                context.move(to: CGPoint(x: rect.minX + 16, y: y))
                context.addLine(to: CGPoint(x: midX - 10, y: y))
                context.move(to: CGPoint(x: midX + 10, y: y))
                context.addLine(to: CGPoint(x: rect.maxX - 16, y: y))
                y += spacing
            }
            context.strokePath()

            context.setStrokeColor(accentLineColor.cgColor)
            context.setLineWidth(1.1)
            context.move(to: CGPoint(x: rect.minX + 14, y: headerY))
            context.addLine(to: CGPoint(x: rect.maxX - 14, y: headerY))
            context.move(to: CGPoint(x: midX, y: headerY))
            context.addLine(to: CGPoint(x: midX, y: rect.maxY - 14))
            context.strokePath()

            drawTemplateLabel("原题 / 要点", at: CGPoint(x: rect.minX + 20, y: rect.minY + 18), color: labelColor, size: 10)
            drawTemplateLabel("解析 / 错因反思", at: CGPoint(x: midX + 14, y: rect.minY + 18), color: labelColor, size: 10)

        case .ebbinghaus:
            // Ebbinghaus Spaced Repetition Review Table (1d, 2d, 4d, 7d, 15d, 30d)
            let marginX: CGFloat = 20
            let topY = rect.minY + 56
            let tableW = rect.width - marginX * 2
            let contentColW = tableW * 0.46
            let cycles = ["1天", "2天", "4天", "7天", "15天", "30天"]
            let cycleW = (tableW - contentColW) / CGFloat(cycles.count)
            let rowH = max(24, spacing)

            drawTemplateLabel("艾宾浩斯遗忘曲线复习表", at: CGPoint(x: rect.minX + marginX, y: rect.minY + 20), color: strongAxisColor, size: 12)

            // Outer frame & header row
            context.setStrokeColor(strongAxisColor.withAlphaComponent(0.45).cgColor)
            context.setLineWidth(0.9)
            let tableBottom = rect.maxY - 22
            context.stroke(CGRect(x: rect.minX + marginX, y: topY, width: tableW, height: max(40, tableBottom - topY)))

            let headerBottom = topY + 26
            context.move(to: CGPoint(x: rect.minX + marginX, y: headerBottom))
            context.addLine(to: CGPoint(x: rect.maxX - marginX, y: headerBottom))
            context.strokePath()

            drawTemplateLabel("知识点 / 章节", at: CGPoint(x: rect.minX + marginX + 8, y: topY + 7), color: labelColor, size: 9.5)
            for (idx, title) in cycles.enumerated() {
                let cx = rect.minX + marginX + contentColW + CGFloat(idx) * cycleW
                context.setStrokeColor(lineColor.cgColor)
                context.setLineWidth(0.7)
                context.move(to: CGPoint(x: cx, y: topY))
                context.addLine(to: CGPoint(x: cx, y: tableBottom))
                context.strokePath()
                drawTemplateLabel(title, at: CGPoint(x: cx + max(4, (cycleW - 22) * 0.5), y: topY + 7), color: labelColor, size: 9)
            }

            // Review rows with subtle check boxes
            var y = headerBottom + rowH
            while y < tableBottom - 4 {
                context.setStrokeColor(lineColor.cgColor)
                context.setLineWidth(0.55)
                context.move(to: CGPoint(x: rect.minX + marginX, y: y))
                context.addLine(to: CGPoint(x: rect.maxX - marginX, y: y))
                context.strokePath()

                let boxSize: CGFloat = 9
                let boxY = y - rowH * 0.5 - boxSize * 0.5
                for idx in 0..<cycles.count {
                    let cx = rect.minX + marginX + contentColW + (CGFloat(idx) + 0.5) * cycleW - boxSize * 0.5
                    context.stroke(CGRect(x: cx, y: boxY, width: boxSize, height: boxSize))
                }
                y += rowH
            }

        case .cartesian:
            // Coordinate Grid + Bold X/Y Axes with Arrowheads & Ticks
            let gridStep = spacing
            let cx = isPagedOrigin ? rect.midX : 0
            let cy = isPagedOrigin ? rect.midY : 0

            // Minor grid
            context.setStrokeColor(lineColor.withAlphaComponent(0.42).cgColor)
            context.setLineWidth(0.5)
            var gx = cx - floor((cx - rect.minX) / gridStep) * gridStep
            while gx <= rect.maxX {
                context.move(to: CGPoint(x: gx, y: rect.minY))
                context.addLine(to: CGPoint(x: gx, y: rect.maxY))
                gx += gridStep
            }
            var gy = cy - floor((cy - rect.minY) / gridStep) * gridStep
            while gy <= rect.maxY {
                context.move(to: CGPoint(x: rect.minX, y: gy))
                context.addLine(to: CGPoint(x: rect.maxX, y: gy))
                gy += gridStep
            }
            context.strokePath()

            // Major X/Y axes
            context.setStrokeColor(strongAxisColor.cgColor)
            context.setLineWidth(1.35)
            if cy >= rect.minY && cy <= rect.maxY {
                context.move(to: CGPoint(x: rect.minX + 12, y: cy))
                context.addLine(to: CGPoint(x: rect.maxX - 12, y: cy))
                // X arrowhead
                context.move(to: CGPoint(x: rect.maxX - 20, y: cy - 4.5))
                context.addLine(to: CGPoint(x: rect.maxX - 12, y: cy))
                context.addLine(to: CGPoint(x: rect.maxX - 20, y: cy + 4.5))
            }
            if cx >= rect.minX && cx <= rect.maxX {
                context.move(to: CGPoint(x: cx, y: rect.maxY - 12))
                context.addLine(to: CGPoint(x: cx, y: rect.minY + 12))
                // Y arrowhead
                context.move(to: CGPoint(x: cx - 4.5, y: rect.minY + 20))
                context.addLine(to: CGPoint(x: cx, y: rect.minY + 12))
                context.addLine(to: CGPoint(x: cx + 4.5, y: rect.minY + 20))
            }
            context.strokePath()

            if isPagedOrigin {
                drawTemplateLabel("O", at: CGPoint(x: cx + 5, y: cy + 4), color: strongAxisColor, size: 10)
                drawTemplateLabel("x", at: CGPoint(x: rect.maxX - 22, y: cy + 7), color: strongAxisColor, size: 11)
                drawTemplateLabel("y", at: CGPoint(x: cx + 8, y: rect.minY + 14), color: strongAxisColor, size: 11)
            }

        case .logGraph:
            // Logarithmic (Log-Log) Decade Graph Paper — ideal for Bode plots & EE/Physics
            let pad: CGFloat = 24
            let plot = rect.insetBy(dx: pad, dy: pad)
            guard plot.width > 40, plot.height > 40 else { break }
            let xDecades = max(2, min(6, Int(round(plot.width / (spacing * 4.5)))))
            let yDecades = max(2, min(8, Int(round(plot.height / (spacing * 4.5)))))
            let decW = plot.width / CGFloat(xDecades)
            let decH = plot.height / CGFloat(yDecades)

            // Minor log divisions (2..9 within each decade)
            context.setStrokeColor(lineColor.withAlphaComponent(0.45).cgColor)
            context.setLineWidth(0.45)
            for d in 0..<xDecades {
                let baseX = plot.minX + CGFloat(d) * decW
                for k in 2...9 {
                    let x = baseX + CGFloat(log10(Double(k))) * decW
                    context.move(to: CGPoint(x: x, y: plot.minY))
                    context.addLine(to: CGPoint(x: x, y: plot.maxY))
                }
            }
            for d in 0..<yDecades {
                let baseY = plot.maxY - CGFloat(d) * decH
                for k in 2...9 {
                    let y = baseY - CGFloat(log10(Double(k))) * decH
                    context.move(to: CGPoint(x: plot.minX, y: y))
                    context.addLine(to: CGPoint(x: plot.maxX, y: y))
                }
            }
            context.strokePath()

            // Major decade lines
            context.setStrokeColor(strongAxisColor.withAlphaComponent(0.55).cgColor)
            context.setLineWidth(1.0)
            for d in 0...xDecades {
                let x = plot.minX + CGFloat(d) * decW
                context.move(to: CGPoint(x: x, y: plot.minY))
                context.addLine(to: CGPoint(x: x, y: plot.maxY))
            }
            for d in 0...yDecades {
                let y = plot.maxY - CGFloat(d) * decH
                context.move(to: CGPoint(x: plot.minX, y: y))
                context.addLine(to: CGPoint(x: plot.maxX, y: y))
            }
            context.strokePath()

        case .custom:
            if let customID = style.customTemplateID {
                CustomTemplateStore.shared.drawTemplate(id: customID, in: rect, context: context)
            }
        }
    }

    private static func drawTemplateLabel(_ text: String, at point: CGPoint, color: UIColor, size: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: size, weight: .medium),
            .foregroundColor: color
        ]
        (text as NSString).draw(at: point, withAttributes: attrs)
    }
}

/// Eraser logic shared by canvas and view model.
enum EraserEngine {
    /// Erases along a swept segment from `previous` (if any) to `center` so fast
    /// Apple Pencil movements never skip over strokes between touch samples.
    static func erasePath(strokes: [InkStroke], from previous: CGPoint?, to center: CGPoint,
                          radius: Double, mode: EraserMode,
                          highlighterOnly: Bool) -> [InkStroke] {
        guard let previous else {
            return erase(strokes: strokes, center: center, radius: radius,
                         mode: mode, highlighterOnly: highlighterOnly)
        }
        let dist = hypot(center.x - previous.x, center.y - previous.y)
        let step = max(1.5, radius * 0.45)
        let count = max(1, min(64, Int(ceil(dist / step))))
        var current = strokes
        for i in 1...count {
            let t = CGFloat(i) / CGFloat(count)
            let sample = CGPoint(x: previous.x + (center.x - previous.x) * t,
                                 y: previous.y + (center.y - previous.y) * t)
            current = erase(strokes: current, center: sample, radius: radius,
                            mode: mode, highlighterOnly: highlighterOnly)
        }
        return current
    }

    /// Returns updated strokes after erasing at `center` (PDF/world points).
    static func erase(strokes: [InkStroke], center: CGPoint, radius: Double,
                      mode: EraserMode, highlighterOnly: Bool) -> [InkStroke] {
        var result: [InkStroke] = []
        result.reserveCapacity(strokes.count)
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
                result.append(contentsOf: clipStroke(stroke, center: center, radius: radius))
            }
        }
        return result
    }

    /// Exact analytical segment-vs-circle clipping: splits any segment crossed by the
    /// eraser circle cleanly at the visual preview circle boundary, handles long shape
    /// edges and fast strokes accurately, and preserves untouched 1-point dots outside.
    private static func clipStroke(_ stroke: InkStroke, center: CGPoint, radius: Double) -> [InkStroke] {
        // Partial erase cuts strictly at the preview circle radius (WYSIWYG), never inflating by stroke width.
        let reach = radius

        // Quick bounding-box reject for performance.
        let bounds = InkGeometry.strokeBounds(stroke).insetBy(dx: -radius - 2, dy: -radius - 2)
        guard bounds.contains(center) else { return [stroke] }

        // Single-point dot stroke.
        if stroke.points.count == 1 {
            let p = stroke.points[0]
            let dotReach = radius + min(stroke.baseWidth * 0.35, 1.5)
            return hypot(p.x - Double(center.x), p.y - Double(center.y)) <= dotReach ? [] : [stroke]
        }

        // Normalize 5-point double-back arrow into 2 independent polylines before clipping
        // if hit, so clipping one wing doesn't leave a phantom jump.
        if stroke.tool == .shape, stroke.points.count == 5,
           hypot(stroke.points[1].x - stroke.points[3].x,
                 stroke.points[1].y - stroke.points[3].y) < 0.01 {
            if !BrushMath.strokeHit(stroke, center: center, radius: radius) {
                return [stroke]
            }
            var shaft = stroke; shaft.id = UUID(); shaft.shapeKind = .line
            shaft.points = [stroke.points[0], stroke.points[1]]
            var head = stroke; head.id = UUID(); head.shapeKind = .line
            head.points = [stroke.points[2], stroke.points[3], stroke.points[4]]
            return clipStroke(shaft, center: center, radius: radius)
                + clipStroke(head, center: center, radius: radius)
        }

        var runs: [[InkPoint]] = []
        var current: [InkPoint] = []
        var modified = false

        func flushCurrent() {
            if current.count >= 2 {
                // Discard tiny sub-pixel dust slivers (< 0.8 pt total length) so no specks remain!
                var len = 0.0
                for k in 1..<current.count {
                    len += hypot(current[k].x - current[k - 1].x, current[k].y - current[k - 1].y)
                }
                if len >= 0.8 {
                    runs.append(current)
                }
            }
            current = []
        }

        let pts = stroke.points
        for i in 0..<(pts.count - 1) {
            let a = pts[i]
            let b = pts[i + 1]

            guard let (tEnter, tExit) = BrushMath.circleIntersectionInterval(
                a: a, b: b, center: center, radius: reach
            ) else {
                // Entire segment a -> b is outside the eraser circle.
                if current.isEmpty { current.append(a) }
                current.append(b)
                continue
            }

            modified = true
            // Surviving prefix [0, tEnter]
            if tEnter > 1e-4 {
                if current.isEmpty { current.append(a) }
                current.append(BrushMath.interpolatePoint(a, b, t: tEnter))
            }
            flushCurrent()

            // Surviving suffix [tExit, 1]
            if tExit < 1 - 1e-4 {
                current.append(BrushMath.interpolatePoint(a, b, t: tExit))
                current.append(b)
            }
        }
        flushCurrent()

        if !modified {
            return [stroke]
        }

        return runs.map { run in
            var copy = stroke
            copy.id = UUID()
            if run.first != stroke.points.first { copy.landingWidthRatio = nil }
            copy.points = run
            return copy
        }
    }
}
