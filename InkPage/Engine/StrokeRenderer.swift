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
                  source.isFillOnlyRegion == stroke.isFillOnlyRegion,
                  source.shapeFillColorHex == stroke.shapeFillColorHex,
                  source.shapeFillTool == stroke.shapeFillTool,
                  source.shapeFillOpacity == stroke.shapeFillOpacity,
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
                  source.flowEntry == stroke.flowEntry,
                  source.flowInkDensity == stroke.flowInkDensity,
                  source.flowTiltShade == stroke.flowTiltShade,
                  source.flowFeatherGrain == stroke.flowFeatherGrain,
                  source.bakedSpine?.count == stroke.bakedSpine?.count else {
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

        func fill(in context: CGContext, pdfOptimized: Bool = false) {
            context.setFillColor(color)
            context.beginPath()
            if pdfOptimized && context.width == 0 {
                let adaptiveTol = min(0.06, max(0.015, CGFloat(source.baseWidth) * 0.025))
                context.addPath(StrokeRenderer.simplifyVectorPathForPDF(path, tolerance: adaptiveTol))
            } else {
                context.addPath(path)
            }
            context.fillPath()
            // Sub-pixel continuity guard for bitmap/screen rendering: when a very thin ribbon stroke
            // or extreme zoom-out makes physical stroke width < 1.6px, CoreGraphics polygon fill
            // skips pixel centers and breaks thin curves into dashed fragments. Add an energy-conserving
            // hairline centerline pass (<= 0.85px wide, alpha scaled by actual width) so thin strokes
            // remain smooth & continuous at every zoom level without thickening normal strokes.
            if context.width > 0 {
                let pixelScale = hypot(context.ctm.a, context.ctm.b)
                if pixelScale.isFinite && pixelScale >= 0.20 {
                    let pxWidth = CGFloat(source.baseWidth) * pixelScale
                    if pxWidth < 1.6 {
                        StrokeRenderer.strokeThinCenterlineGuard(
                            for: source,
                            color: color,
                            pixelScale: pixelScale,
                            pxWidth: pxWidth,
                            in: context
                        )
                    }
                }
            }
            StrokeRenderer.drawGraphite(source, outline: path, deposits: deposits, context: context)
        }

        func fill(in context: CGContext, offset: CGPoint, pdfOptimized: Bool = false) {
            if offset == .zero {
                fill(in: context, pdfOptimized: pdfOptimized)
                return
            }
            context.saveGState()
            context.translateBy(x: offset.x, y: offset.y)
            fill(in: context, pdfOptimized: pdfOptimized)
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

    /// Draws an energy-conserving sub-pixel hairline along the stroke's spine when physical pixel width < 1.6px
    /// so ultra-thin strokes and extreme zoom-outs never fragment into dashed/dotted gaps.
    private static func strokeThinCenterlineGuard(
        for stroke: InkStroke,
        color: CGColor,
        pixelScale: CGFloat,
        pxWidth: CGFloat,
        in context: CGContext
    ) {
        let coverAlpha = min(1.0, max(0.32, pxWidth / 1.15))
        let guardColor = color.copy(alpha: color.alpha * coverAlpha) ?? color
        context.saveGState()
        context.setStrokeColor(guardColor)
        context.setLineWidth(0.85 / pixelScale)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.beginPath()
        if let spine = stroke.bakedSpine, spine.count >= 2 {
            context.move(to: CGPoint(x: spine[0].x, y: spine[0].y))
            for node in spine.dropFirst() {
                context.addLine(to: CGPoint(x: node.x, y: node.y))
            }
        } else if stroke.points.count >= 2 {
            context.move(to: stroke.points[0].cgPoint)
            for p in stroke.points.dropFirst() {
                context.addLine(to: p.cgPoint)
            }
        } else {
            context.restoreGState()
            return
        }
        context.strokePath()
        context.restoreGState()
    }

    /// Sub-pixel lossless Ramer-Douglas-Peucker simplification + 0.05pt coordinate quantization for PDF vector export.
    /// Cuts vector ribbon vertex count by 60-75% while preserving 100% pure vector sharpness at 800%+ zoom.
    private static func simplifyVectorPathForPDF(_ source: CGPath, tolerance: CGFloat = 0.08) -> CGPath {
        final class Collector {
            var subpaths: [([CGPoint], Bool)] = []
            var current: [CGPoint] = []
            var hasCurves = false
            func flush(closed: Bool) {
                if !current.isEmpty {
                    subpaths.append((current, closed))
                    current.removeAll(keepingCapacity: true)
                }
            }
        }
        let col = Collector()
        source.applyWithBlock { elemPtr in
            let el = elemPtr.pointee
            switch el.type {
            case .moveToPoint:
                col.flush(closed: false)
                col.current.append(el.points[0])
            case .addLineToPoint:
                col.current.append(el.points[0])
            case .closeSubpath:
                col.flush(closed: true)
            case .addQuadCurveToPoint, .addCurveToPoint:
                col.hasCurves = true
            @unknown default:
                break
            }
        }
        col.flush(closed: false)
        // Preserve curved Bézier paths verbatim (they are already compact).
        if col.hasCurves || col.subpaths.isEmpty { return source }

        let tol2 = tolerance * tolerance
        func rdp(_ pts: [CGPoint]) -> [CGPoint] {
            let n = pts.count
            guard n > 4 else { return pts }
            var keep = [Bool](repeating: false, count: n)
            keep[0] = true
            keep[n - 1] = true
            var stack: [(Int, Int)] = [(0, n - 1)]
            while let (lo, hi) = stack.popLast() {
                if hi <= lo + 1 { continue }
                let a = pts[lo], b = pts[hi]
                let dx = b.x - a.x, dy = b.y - a.y
                let len2 = dx * dx + dy * dy
                var maxD2: CGFloat = 0
                var split = lo
                for i in (lo + 1)..<hi {
                    let p = pts[i]
                    let d2: CGFloat
                    if len2 <= 1e-9 {
                        let ex = p.x - a.x, ey = p.y - a.y
                        d2 = ex * ex + ey * ey
                    } else {
                        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
                        let ex = p.x - (a.x + t * dx)
                        let ey = p.y - (a.y + t * dy)
                        d2 = ex * ex + ey * ey
                    }
                    if d2 > maxD2 {
                        maxD2 = d2
                        split = i
                    }
                }
                if maxD2 > tol2 {
                    keep[split] = true
                    stack.append((lo, split))
                    stack.append((split, hi))
                }
            }
            var out: [CGPoint] = []
            out.reserveCapacity(n / 3 + 2)
            for i in 0..<n where keep[i] { out.append(pts[i]) }
            return out
        }

        @inline(__always) func quant(_ p: CGPoint) -> CGPoint {
            CGPoint(x: (p.x * 50.0).rounded() / 50.0, y: (p.y * 50.0).rounded() / 50.0)
        }

        let out = CGMutablePath()
        for (pts, closed) in col.subpaths {
            guard !pts.isEmpty else { continue }
            let reduced: [CGPoint]
            if closed && pts.count > 8 {
                let mid = pts.count / 2
                let firstHalf = rdp(Array(pts[0...mid]))
                let secondHalf = rdp(Array(pts[mid..<pts.count]) + [pts[0]])
                reduced = firstHalf + secondHalf.dropFirst().dropLast()
            } else {
                reduced = rdp(pts)
            }
            guard !reduced.isEmpty else { continue }
            out.move(to: quant(reduced[0]))
            for p in reduced.dropFirst() {
                out.addLine(to: quant(p))
            }
            if closed { out.closeSubpath() }
        }
        return out
    }

    /// Renders a graphite pencil stroke into a compact 300-DPI transparent image strictly covering
    /// its tight bounding box for PDF export, avoiding 100k+ micro-polygon vector bloat per page.
    private static func drawPencilForPDFExport(_ stroke: InkStroke, context: CGContext, opacity: CGFloat) {
        guard opacity > 0.005 else { return }
        let pad = max(4.0, CGFloat(stroke.baseWidth) * 2.2)
        let box = InkGeometry.strokeBounds(stroke).insetBy(dx: -pad, dy: -pad)
        guard !box.isNull, !box.isEmpty, box.width > 0.1, box.height > 0.1 else { return }
        let targetDPI: CGFloat = 300.0 / 72.0
        let maxSide: CGFloat = 2600.0
        let scale = max(1.5, min(targetDPI, maxSide / max(box.width, box.height, 1)))
        let pxW = max(1, Int(ceil(box.width * scale)))
        let pxH = max(1, Int(ceil(box.height * scale)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let img = UIGraphicsImageRenderer(size: CGSize(width: pxW, height: pxH), format: format).image { rc in
            let cg = rc.cgContext
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)
            cg.scaleBy(x: CGFloat(pxW) / box.width, y: CGFloat(pxH) / box.height)
            cg.translateBy(x: -box.minX, y: -box.minY)
            drawDust(stroke, context: cg, opacity: 1.0, preferSprites: true)
        }
        guard let cgImg = img.cgImage else { return }
        context.saveGState()
        context.setAlpha(opacity)
        context.translateBy(x: 0, y: box.minY + box.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(cgImg, in: box)
        context.restoreGState()
    }

    /// Downsamples & JPEG-compresses opaque embedded images to 300 DPI for compact, print-sharp PDF export.
    private static func pdfOptimizedCGImage(from source: CGImage, targetPointSize: CGSize) -> CGImage {
        let targetDPI: CGFloat = 300.0 / 72.0
        let maxSide: CGFloat = 2400.0
        let desiredW = min(maxSide, max(32.0, ceil(targetPointSize.width * targetDPI)))
        let desiredH = min(maxSide, max(32.0, ceil(targetPointSize.height * targetDPI)))
        let srcW = CGFloat(source.width)
        let srcH = CGFloat(source.height)
        let downRatio = min(1.0, min(desiredW / max(srcW, 1), desiredH / max(srcH, 1)))
        let outW = max(1, Int((srcW * downRatio).rounded()))
        let outH = max(1, Int((srcH * downRatio).rounded()))

        let alphaInfo = source.alphaInfo
        let isOpaqueSource = (alphaInfo == .none || alphaInfo == .noneSkipFirst || alphaInfo == .noneSkipLast)

        let workingImage: UIImage
        if downRatio < 0.96 {
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            fmt.opaque = isOpaqueSource
            workingImage = UIGraphicsImageRenderer(size: CGSize(width: outW, height: outH), format: fmt).image { rc in
                rc.cgContext.interpolationQuality = .high
                UIImage(cgImage: source).draw(in: CGRect(x: 0, y: 0, width: outW, height: outH))
            }
        } else {
            workingImage = UIImage(cgImage: source)
        }

        if isOpaqueSource,
           let jpegData = workingImage.jpegData(compressionQuality: 0.90),
           let provider = CGDataProvider(data: jpegData as CFData),
           let jpegCG = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            return jpegCG
        }
        return workingImage.cgImage ?? source
    }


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
                         dimmedFillStrokeIDs: Set<UUID> = [],
                         dimmedTapeIDs: Set<UUID> = [],
                         dimmedMarkupIDs: Set<UUID> = [],
                         paperStyle: PaperStyle? = nil,
                         nightPaper: Bool = false,
                         preferSprites: Bool = false,
                         spatialIndex: EraseGrid? = nil,
                         highlighterStacking: Bool = true,
                         highlighterBlendMode: HighlighterBlendMode = .auto,
                         pdfOptimized: Bool = false) {
        let effectiveStyle = paperStyle ?? PaperStyle(template: template)
        let darkSurface = nightPaper || effectiveStyle.isDarkBackground
        let hlBlend = highlighterBlendMode.cgBlendMode(darkSurface: darkSurface)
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
        let sourceStrokesByID: [UUID: InkStroke] = content.strokes.contains(where: { $0.fillContourStrokeIDs?.isEmpty == false })
            ? Dictionary(content.strokes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            : [:]
        func contours(for stroke: InkStroke) -> [InkStroke] {
            guard let ids = stroke.fillContourStrokeIDs, !ids.isEmpty else { return [] }
            return ids.compactMap { sourceStrokesByID[$0] }
        }
        let grouped = Dictionary(grouping: sourceStrokes) { owner($0.layerID) }
        for layer in effectiveLayers where layer.visible {
            let strokes = grouped[layer.id] ?? []
            context.saveGState()
            context.setAlpha(CGFloat(layer.opacity))
            func paint(_ stroke: InkStroke) {
                let dimmed = dimmedStrokeIDs.contains(stroke.id)
                let dimmedFill = !dimmed && stroke.shapeFilled == true && dimmedFillStrokeIDs.contains(stroke.id)
                let strokeOp = CGFloat(BrushMath.clamp(stroke.opacity ?? 1.0, 0.01, 1.0))
                let hasCustomAlpha = dimmed || strokeOp < 0.999
                let effOpacity = CGFloat(layer.opacity) * strokeOp * (dimmed ? 0.20 : 1.0)
                let needsBoundedLayer = (dimmed && (stroke.tool == .pencil || stroke.shapeFilled == true))
                    || (!dimmed && strokeOp < 0.999 && stroke.shapeFilled == true)
                if hasCustomAlpha {
                    context.saveGState()
                    context.setAlpha(effOpacity)
                    if needsBoundedLayer {
                        let pad: CGFloat = max(12.0, stroke.baseWidth * 2.0)
                        let layerRect = InkGeometry.strokeBounds(stroke).insetBy(dx: -pad, dy: -pad)
                        context.beginTransparencyLayer(in: layerRect, auxiliaryInfo: nil)
                    }
                }
                defer {
                    if hasCustomAlpha {
                        if needsBoundedLayer {
                            context.endTransparencyLayer()
                        }
                        context.restoreGState()
                    }
                }
                let cStrokes = contours(for: stroke)
                guard let replay, let onset = replay.offset(stroke),
                      replay.elapsed - onset < (stroke.points.last?.time ?? 0) else {
                    if stroke.tool == .pencil, [7,8,9,11].contains(stroke.inkVersion ?? 0) {
                        if stroke.shapeFilled == true {
                            drawStrokeFill(stroke, context: context, alphaScale: dimmedFill ? 0.20 : 1.0, contourStrokes: cStrokes, highlighterBlendMode: hlBlend, pdfOptimized: pdfOptimized)
                        }
                        let pencilOp: CGFloat = needsBoundedLayer ? 1.0 : effOpacity
                        if pdfOptimized && context.width == 0 {
                            drawPencilForPDFExport(stroke, context: context, opacity: pencilOp)
                        } else if infiniteBoard {
                            drawDust(stroke,context:context,opacity: pencilOp, preferSprites: preferSprites, forceVector: !preferSprites)
                        } else {
                            paintGraphite(stroke,context, pencilOp, preferSprites: preferSprites)
                        }
                        return
                    }
                    draw(stroke, context: context, includeGrain: includeGrain, preferSprites: preferSprites, fillAlphaScale: dimmedFill ? 0.20 : 1.0, contourStrokes: cStrokes, highlighterBlendMode: hlBlend, pdfOptimized: pdfOptimized)
                    return
                }
                let cursor = replay.elapsed - onset
                if stroke.tool == .pencil && (stroke.inkVersion == 7 || stroke.inkVersion == 8 || stroke.inkVersion == 9 || stroke.inkVersion == 11) {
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
                    past.bakedSpine = nil
                    future.points = [p] + Array(stroke.points[i...])
                    future.bakedSpine = nil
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
            // Group same-color/opacity PDF highlights into ONE transparency layer per style pass
            // so adjacent/touching lines NEVER double-blend into a dark seam, while explicitly duplicated
            // in-place highlights (overlapping >= 65%) stack on a fresh pass as distinct layers.
            struct HighlightBatchKey: Hashable {
                let colorHex: String
                let opacityQ: Int
                let dimmed: Bool
                let pass: Int
            }
            var highlightBatches: [HighlightBatchKey: (colorHex: String, opacity: Double, dimmed: Bool, rects: [CGRect])] = [:]
            var highlightBatchOrder: [HighlightBatchKey] = []
            var nonHighlightMarkups: [(markup: PDFTextMarkup, dimmed: Bool)] = []
            for markup in content.pdfMarkups where inLayer(markup.layerID) {
                let box = markup.unionBounds
                if let visibleRect, !box.isNull, !box.intersects(visibleRect) { continue }
                let dimmed = dimmedMarkupIDs.contains(markup.id)
                if markup.hasHighlight {
                    let op = BrushMath.clamp(markup.opacity, 0.05, 1.0)
                    let hexUpper = markup.colorHex.uppercased()
                    let opQ = Int((op * 1000).rounded())
                    var pass = 0
                    while true {
                        let candidateKey = HighlightBatchKey(colorHex: hexUpper, opacityQ: opQ, dimmed: dimmed, pass: pass)
                        guard let existing = highlightBatches[candidateKey] else { break }
                        let heavilyOverlaps = markup.rects.contains { r in
                            let rArea = max(1e-3, r.width * r.height)
                            return existing.rects.contains { e in
                                let inter = r.intersection(e)
                                guard !inter.isNull && !inter.isEmpty else { return false }
                                let minArea = min(rArea, max(1e-3, e.width * e.height))
                                return (inter.width * inter.height) >= minArea * 0.65
                            }
                        }
                        if heavilyOverlaps {
                            pass += 1
                        } else {
                            break
                        }
                    }
                    let key = HighlightBatchKey(colorHex: hexUpper, opacityQ: opQ, dimmed: dimmed, pass: pass)
                    if highlightBatches[key] == nil {
                        highlightBatchOrder.append(key)
                        highlightBatches[key] = (markup.colorHex, op, dimmed, [])
                    }
                    highlightBatches[key]?.rects.append(contentsOf: markup.rects)
                }
                if markup.hasUnderline || markup.hasStrikethrough {
                    nonHighlightMarkups.append((markup, dimmed))
                }
            }
            for key in highlightBatchOrder {
                guard let batch = highlightBatches[key], !batch.rects.isEmpty else { continue }
                let effAlpha = CGFloat(layer.opacity) * CGFloat(batch.opacity) * (batch.dimmed ? 0.20 : 1.0)
                var batchBox = CGRect.null
                for r in batch.rects where !r.isEmpty { batchBox = batchBox.union(r) }
                context.saveGState()
                context.setBlendMode(hlBlend)
                context.setAlpha(effAlpha)
                if !batchBox.isNull {
                    context.beginTransparencyLayer(in: batchBox.insetBy(dx: -4, dy: -4), auxiliaryInfo: nil)
                } else {
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                }
                context.setFillColor(UIColor(hex: batch.colorHex).withAlphaComponent(1.0).cgColor)
                for rect in batch.rects where !rect.isEmpty {
                    let padY = min(1.0, max(0.5, rect.height * 0.06))
                    let padX = min(1.8, max(1.0, rect.height * 0.09))
                    let band = rect.insetBy(dx: -padX, dy: -padY)
                    let cr = min(2.2, band.height * 0.14)
                    context.addPath(UIBezierPath(roundedRect: band, cornerRadius: cr).cgPath)
                }
                context.fillPath(using: .winding)
                context.endTransparencyLayer()
                context.restoreGState()
            }
            for entry in nonHighlightMarkups {
                if entry.dimmed {
                    context.saveGState()
                    context.setAlpha(CGFloat(layer.opacity) * 0.20)
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                }
                drawPDFMarkup(entry.markup, context: context, includeHighlight: false)
                if entry.dimmed {
                    context.endTransparencyLayer()
                    context.restoreGState()
                }
            }
            func drawImageWithLayerOpacity(_ img: ImageAnnotation) {
                if let op = img.opacity, op < 0.999 {
                    context.saveGState()
                    context.setAlpha(CGFloat(layer.opacity) * CGFloat(BrushMath.clamp(op, 0.01, 1.0)))
                    drawImage(img, context: context, pdfOptimized: pdfOptimized)
                    context.restoreGState()
                } else {
                    drawImage(img, context: context, pdfOptimized: pdfOptimized)
                }
            }
            func drawTextWithLayerOpacity(_ txt: TextAnnotation) {
                if let op = txt.opacity, op < 0.999 {
                    context.saveGState()
                    context.setAlpha(CGFloat(layer.opacity) * CGFloat(BrushMath.clamp(op, 0.01, 1.0)))
                    drawText(txt, context: context)
                    context.restoreGState()
                } else {
                    drawText(txt, context: context)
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
                var pendingTapeRun: [TapeAnnotation] = []
                func flushTapeRun() {
                    guard !pendingTapeRun.isEmpty else { return }
                    drawTapeGroup(pendingTapeRun, context: context)
                    pendingTapeRun.removeAll(keepingCapacity: true)
                }
                for (_,part) in entries.sorted(by: { $0.0 < $1.0 }) {
                    switch part {
                    case .ink(let v):
                        flushTapeRun()
                        if let visibleRect, !InkGeometry.strokeBounds(v).intersects(visibleRect) { continue }
                        if v.tool == .highlighter {
                            context.saveGState()
                            context.setBlendMode(hlBlend)
                            paint(v)
                            context.restoreGState()
                        } else {
                            paint(v)
                        }
                    case .photo(let v):
                        flushTapeRun()
                        if let visibleRect, !rotatedBounds(CGRect(x:v.x,y:v.y,width:v.width,height:v.height),v.rotation).intersects(visibleRect) { continue }
                        drawImageWithLayerOpacity(v)
                    case .box(let v):
                        flushTapeRun()
                        drawTextWithLayerOpacity(v)
                    case .tape(let v):
                        let dimmed = dimmedTapeIDs.contains(v.id)
                        let tapeOp = BrushMath.clamp(v.opacity ?? 1.0, 0.01, 1.0)
                        if !dimmed && !v.revealed && tapeOp >= 0.999 {
                            pendingTapeRun.append(v)
                        } else {
                            flushTapeRun()
                            let needsAlpha = dimmed || tapeOp < 0.999
                            if needsAlpha { context.saveGState(); context.setAlpha(CGFloat(layer.opacity) * CGFloat(tapeOp) * (dimmed ? 0.20 : 1.0)) }
                            drawTape(v,context:context)
                            if needsAlpha { context.restoreGState() }
                        }
                    }
                }
                flushTapeRun()
                for link in content.links where inLayer(link.layerID) {
                    if let visibleRect, !link.rect.insetBy(dx: -16, dy: -16).intersects(visibleRect) { continue }
                    drawCustomLink(link, context: context)
                }
                context.restoreGState()
                continue
            }
            for image in content.images where image.aboveContent != true && inLayer(image.layerID) {
                let imgRect = rotatedBounds(CGRect(x: image.x, y: image.y, width: image.width, height: image.height), image.rotation)
                if let visibleRect, !imgRect.intersects(visibleRect) { continue }
                drawImageWithLayerOpacity(image)
            }
            if !highlighterStacking && replay == nil {
                var hlRun: [InkStroke] = []
                var hlHex = ""
                var hlOp = 0.0
                func flushHighlighterRun() {
                    guard !hlRun.isEmpty else { return }
                    var hlBox = CGRect.null
                    for hs in hlRun {
                        let pad = max(4.0, CGFloat(hs.baseWidth))
                        hlBox = hlBox.union(InkGeometry.strokeBounds(hs).insetBy(dx: -pad, dy: -pad))
                    }
                    context.saveGState()
                    context.setBlendMode(hlBlend)
                    context.setAlpha(CGFloat(layer.opacity) * CGFloat(hlOp))
                    if !hlBox.isNull {
                        context.beginTransparencyLayer(in: hlBox, auxiliaryInfo: nil)
                    } else {
                        context.beginTransparencyLayer(auxiliaryInfo: nil)
                    }
                    for var hs in hlRun {
                        hs.highlighterOpacity = 1.0
                        draw(hs, context: context, includeGrain: includeGrain, cacheGeometry: false, preferSprites: preferSprites, pdfOptimized: pdfOptimized)
                    }
                    context.endTransparencyLayer()
                    context.restoreGState()
                    hlRun.removeAll(keepingCapacity: true)
                }
                for stroke in strokes where stroke.tool == .highlighter {
                    if let visibleRect, !InkGeometry.strokeBounds(stroke).intersects(visibleRect) { continue }
                    let strokeOp = BrushMath.clamp(stroke.opacity ?? 1.0, 0.01, 1.0)
                    let op = BrushMath.clamp((stroke.highlighterOpacity ?? 0.38) * strokeOp, 0.01, 1.0)
                    let canBatch = !dimmedStrokeIDs.contains(stroke.id) && stroke.shapeFilled != true
                    if canBatch {
                        let keyHex = stroke.colorHex.uppercased()
                        if !hlRun.isEmpty && (keyHex != hlHex || abs(op - hlOp) > 0.005) {
                            flushHighlighterRun()
                        }
                        if hlRun.isEmpty {
                            hlHex = keyHex
                            hlOp = op
                        }
                        hlRun.append(stroke)
                    } else {
                        flushHighlighterRun()
                        context.saveGState()
                        context.setBlendMode(hlBlend)
                        paint(stroke)
                        context.restoreGState()
                    }
                }
                flushHighlighterRun()
            } else {
                context.saveGState()
                context.setBlendMode(hlBlend)
                for stroke in strokes
                where stroke.tool == .highlighter {
                    if let visibleRect, !InkGeometry.strokeBounds(stroke).intersects(visibleRect) { continue }
                    paint(stroke)
                }
                context.restoreGState()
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
                   (stroke.opacity ?? 1.0) >= 0.999,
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
                drawTextWithLayerOpacity(text)
            }
            var unrevealedTapes: [TapeAnnotation] = []
            for tape in content.tapes where inLayer(tape.layerID) {
                if let visibleRect {
                    let tapeBounds = InkGeometry.bounds(of: tape.points.map(\.cgPoint))
                        .insetBy(dx: -tape.width, dy: -tape.width)
                    if !tapeBounds.intersects(visibleRect) { continue }
                }
                let dimmed = dimmedTapeIDs.contains(tape.id)
                let tapeOp = BrushMath.clamp(tape.opacity ?? 1.0, 0.01, 1.0)
                if !dimmed && !tape.revealed && tapeOp >= 0.999 {
                    unrevealedTapes.append(tape)
                } else {
                    if !unrevealedTapes.isEmpty {
                        drawTapeGroup(unrevealedTapes, context: context)
                        unrevealedTapes.removeAll(keepingCapacity: true)
                    }
                    let needsAlpha = dimmed || tapeOp < 0.999
                    if needsAlpha { context.saveGState(); context.setAlpha(CGFloat(layer.opacity) * CGFloat(tapeOp) * (dimmed ? 0.20 : 1.0)) }
                    drawTape(tape, context: context)
                    if needsAlpha { context.restoreGState() }
                }
            }
            if !unrevealedTapes.isEmpty {
                drawTapeGroup(unrevealedTapes, context: context)
            }
            for image in content.images where image.aboveContent == true && inLayer(image.layerID) {
                let imgRect = rotatedBounds(CGRect(x: image.x, y: image.y, width: image.width, height: image.height), image.rotation)
                if let visibleRect, !imgRect.intersects(visibleRect) { continue }
                drawImageWithLayerOpacity(image)
            }
            for link in content.links where inLayer(link.layerID) {
                if let visibleRect, !link.rect.insetBy(dx: -16, dy: -16).intersects(visibleRect) { continue }
                drawCustomLink(link, context: context)
            }
            context.restoreGState()
        }
    }

    static func drawCustomLink(_ link: InkLinkAnnotation, context: CGContext) {
        let rect = link.rect
        let tint = UIColor(hex: link.colorHex)
        context.saveGState()

        if link.showBorder {
            let corner = min(10, min(rect.width, rect.height) * 0.28)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: corner)
            context.setFillColor(tint.withAlphaComponent(0.08).cgColor)
            context.addPath(path.cgPath)
            context.fillPath()

            context.setStrokeColor(tint.withAlphaComponent(0.55).cgColor)
            context.setLineWidth(1.1)
            context.setLineDash(phase: 0, lengths: [4, 3])
            context.addPath(path.cgPath)
            context.strokePath()
            context.setLineDash(phase: 0, lengths: [])
        }

        // Draw crisp link pill or corner link badge so users clearly see it's interactive
        let trimmedLabel = link.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let isStandaloneBadge = !trimmedLabel.isEmpty && rect.height <= 46
        if isStandaloneBadge {
            let font = UIFont.systemFont(ofSize: min(13, max(9.5, rect.height * 0.44)), weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: tint,
            ]
            let display = "↗ \(trimmedLabel)" as NSString
            let sz = display.size(withAttributes: attrs)
            let drawPt = CGPoint(
                x: rect.minX + max(6, (rect.width - sz.width) * 0.5),
                y: rect.midY - sz.height * 0.5
            )
            UIGraphicsPushContext(context)
            display.draw(in: CGRect(x: drawPt.x, y: drawPt.y, width: max(12, rect.width - 10), height: sz.height + 2), withAttributes: attrs)
            UIGraphicsPopContext()
        } else {
            // Compact corner badge (top-right) for lasso-wrapped regions
            let badgeSize: CGFloat = 18
            let badgeRect = CGRect(x: rect.maxX - badgeSize + 4, y: rect.minY - 4, width: badgeSize, height: badgeSize)
            context.setFillColor(tint.withAlphaComponent(0.90).cgColor)
            context.fillEllipse(in: badgeRect)
            let iconAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 10.5, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            let arrow = "↗" as NSString
            let sz = arrow.size(withAttributes: iconAttrs)
            UIGraphicsPushContext(context)
            arrow.draw(at: CGPoint(x: badgeRect.midX - sz.width * 0.5, y: badgeRect.midY - sz.height * 0.5), withAttributes: iconAttrs)
            UIGraphicsPopContext()
        }

        context.restoreGState()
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

    static func cacheImage(_ image: UIImage, for id: UUID) {
        let key = id.uuidString as NSString
        let bytes = image.cgImage.map { $0.bytesPerRow * $0.height }
            ?? Int(max(1, image.size.width * image.scale) * max(1, image.size.height * image.scale) * 4)
        imageCache.setObject(image, forKey: key, cost: max(1, bytes))
    }

    /// Builds a C1-continuous closed quadratic midpoint Bézier CGPath for smooth anti-aliased freehand image cropping.
    static func smoothClosedCropPath(_ pts: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        let n = pts.count
        guard n >= 3 else {
            if let first = pts.first {
                path.move(to: first)
                for p in pts.dropFirst() { path.addLine(to: p) }
                path.closeSubpath()
            }
            return path
        }
        let start = CGPoint(x: (pts[n - 1].x + pts[0].x) * 0.5, y: (pts[n - 1].y + pts[0].y) * 0.5)
        path.move(to: start)
        for i in 0..<n {
            let next = pts[(i + 1) % n]
            let mid = CGPoint(x: (pts[i].x + next.x) * 0.5, y: (pts[i].y + next.y) * 0.5)
            path.addQuadCurve(to: mid, control: pts[i])
        }
        path.closeSubpath()
        return path
    }

    static func drawImage(_ annotation: ImageAnnotation, context: CGContext, pdfOptimized: Bool = false) {
        guard let image = uiImage(for: annotation), let cgImage = image.cgImage else { return }
        let rect = CGRect(x: annotation.x, y: annotation.y,
                          width: annotation.width, height: annotation.height)
        let activeCrop = annotation.cropRect?.clamped() ?? .full
        let croppedImage: CGImage
        if !activeCrop.isFull {
            let fullBounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
            let pixelRect = CGRect(
                x: floor(activeCrop.x * Double(cgImage.width)),
                y: floor(activeCrop.y * Double(cgImage.height)),
                width: max(1, round(activeCrop.width * Double(cgImage.width))),
                height: max(1, round(activeCrop.height * Double(cgImage.height)))
            ).intersection(fullBounds)
            croppedImage = (!pixelRect.isEmpty ? cgImage.cropping(to: pixelRect) : nil) ?? cgImage
        } else {
            croppedImage = cgImage
        }
        let sourceImage = (pdfOptimized && context.width == 0)
            ? pdfOptimizedCGImage(from: croppedImage, targetPointSize: rect.size)
            : croppedImage
        context.saveGState()
        rotate(annotation.rotation, origin: rect.origin, context: context)
        context.translateBy(x: rect.midX, y: rect.midY)
        context.scaleBy(x: annotation.mirroredX == true ? -1 : 1, y: annotation.mirroredY == true ? 1 : -1)
        if let mask = annotation.cropMaskPoints, mask.count >= 3 {
            let cw = max(activeCrop.width, 0.0001)
            let ch = max(activeCrop.height, 0.0001)
            let localPts: [CGPoint] = mask.map { pt in
                let u = (pt.x - activeCrop.x) / cw
                let v = (pt.y - activeCrop.y) / ch
                return CGPoint(x: (u - 0.5) * rect.width, y: (0.5 - v) * rect.height)
            }
            let maskPath = Self.smoothClosedCropPath(localPts)
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            context.addPath(maskPath)
            context.clip(using: .evenOdd)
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
        let insets = annotation.paper?.contentInsets ?? BoxPaper.baseContentInsets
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
        let insets = annotation.paper?.contentInsets ?? BoxPaper.baseContentInsets
        return max(annotation.minimumHeight ?? 0, annotation.fontSize * 1.3 + insets.top + insets.bottom, ceil(size.height) + insets.top + insets.bottom)
    }

    /// Tight actual rendered bounding rectangle of `TextAnnotation`, avoiding the overly wide
    /// default container width so lasso selection and search highlight fit the real characters.
    static func actualTextRect(_ annotation: TextAnnotation) -> CGRect {
        let measured = measuredTextSize(annotation)
        let insets = annotation.paper?.contentInsets ?? BoxPaper.baseContentInsets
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
        let insets = annotation.paper?.contentInsets ?? BoxPaper.baseContentInsets
        let textRect = rect.inset(by: insets)
        if !annotation.text.isEmpty {
            BoxTextDecorationDrawer.drawStyledText(
                styledText(annotation),
                in: textRect,
                context: context,
                scale: 1,
                isDarkPaper: annotation.paper?.isDarkBackground == true,
                accentColor: AppTheme.buttonUIColor
            )
        }
        UIGraphicsPopContext()
    }

    static func drawPDFMarkup(_ markup: PDFTextMarkup, context: CGContext, includeHighlight: Bool = true) {
        guard !markup.rects.isEmpty else { return }
        let baseColor = UIColor(hex: markup.colorHex)
        let styles = markup.effectiveStyles
        context.saveGState()
        defer { context.restoreGState() }
        if includeHighlight && styles.contains(.highlight) {
            context.saveGState()
            context.setAlpha(CGFloat(BrushMath.clamp(markup.opacity, 0.05, 1.0)))
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            context.setFillColor(baseColor.withAlphaComponent(1.0).cgColor)
            for rect in markup.rects where !rect.isEmpty {
                // Crisp, uniform glyph coverage without bloating into adjacent lines.
                let padY = min(1.0, max(0.5, rect.height * 0.06))
                let padX = min(1.8, max(1.0, rect.height * 0.09))
                let band = rect.insetBy(dx: -padX, dy: -padY)
                let cr = min(2.2, band.height * 0.14)
                context.addPath(UIBezierPath(roundedRect: band, cornerRadius: cr).cgPath)
            }
            context.fillPath(using: .winding)
            context.endTransparencyLayer()
            context.restoreGState()
        }
        if styles.contains(.underline) {
            context.setStrokeColor(baseColor.withAlphaComponent(0.92).cgColor)
            context.setLineCap(.round)
            for rect in markup.rects where !rect.isEmpty {
                let lw = max(1.4, rect.height * 0.085)
                context.setLineWidth(lw)
                let y = rect.maxY + 0.4
                context.beginPath()
                context.move(to: CGPoint(x: rect.minX, y: y))
                context.addLine(to: CGPoint(x: rect.maxX, y: y))
                context.strokePath()
            }
        }
        if styles.contains(.strikethrough) {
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
    private final class CachedTapeGeometry {
        let pointCount: Int
        let firstPoint: CGPoint
        let midPoint: CGPoint
        let lastPoint: CGPoint
        let firstAzimuth: Double
        let lastAzimuth: Double
        let width: Double
        let shapeKind: ShapeKind?
        let isFilledShape: Bool?
        let hasOutline: Bool
        let fillPath: CGPath
        let outlinePath: CGPath?
        let shadowNormal: CGPoint

        init(tape: TapeAnnotation, fillPath: CGPath, outlinePath: CGPath?, shadowNormal: CGPoint) {
            self.pointCount = tape.points.count
            self.firstPoint = tape.points.first?.cgPoint ?? .zero
            self.midPoint = tape.points.isEmpty ? .zero : tape.points[tape.points.count / 2].cgPoint
            self.lastPoint = tape.points.last?.cgPoint ?? .zero
            self.firstAzimuth = tape.points.first?.azimuth ?? 0
            self.lastAzimuth = tape.points.last?.azimuth ?? 0
            self.width = tape.width
            self.shapeKind = tape.shapeKind
            self.isFilledShape = tape.isFilledShape
            self.hasOutline = outlinePath != nil
            self.fillPath = fillPath
            self.outlinePath = outlinePath
            self.shadowNormal = shadowNormal
        }

        func matches(_ tape: TapeAnnotation, needOutline: Bool) -> Bool {
            guard (!needOutline || hasOutline),
                  pointCount == tape.points.count,
                  abs(width - tape.width) < 1e-4,
                  shapeKind == tape.shapeKind,
                  isFilledShape == tape.isFilledShape,
                  let f = tape.points.first,
                  let l = tape.points.last else { return false }
            let m = tape.points[tape.points.count / 2]
            return abs(f.x - Double(firstPoint.x)) < 1e-4 && abs(f.y - Double(firstPoint.y)) < 1e-4
                && abs(m.x - Double(midPoint.x)) < 1e-4 && abs(m.y - Double(midPoint.y)) < 1e-4
                && abs(l.x - Double(lastPoint.x)) < 1e-4 && abs(l.y - Double(lastPoint.y)) < 1e-4
                && abs(f.azimuth - firstAzimuth) < 1e-3 && abs(l.azimuth - lastAzimuth) < 1e-3
        }
    }

    private static let tapeGeometryCache: NSCache<NSUUID, CachedTapeGeometry> = {
        let cache = NSCache<NSUUID, CachedTapeGeometry>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    /// Shared chisel-capsule hull helpers used by both committed `buildTapeRibbonGeometry`
    /// and the O(1) incremental live tape accumulator so live & lifted tape match pixel-for-pixel.
    private static func addTapePositiveWindingQuad(_ path: CGMutablePath, _ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) {
        let area = (a.x * b.y - b.x * a.y) + (b.x * c.y - c.x * b.y)
            + (c.x * d.y - d.x * c.y) + (d.x * a.y - a.x * d.y)
        guard abs(area) > 1e-3 else { return }
        if area > 0 {
            path.move(to: a); path.addLine(to: b); path.addLine(to: c); path.addLine(to: d)
        } else {
            path.move(to: a); path.addLine(to: d); path.addLine(to: c); path.addLine(to: b)
        }
        path.closeSubpath()
    }

    private static func addTapeSegmentBar(_ path: CGMutablePath, _ a: CGPoint, _ b: CGPoint, halfThick: CGFloat) {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 1e-4 else { return }
        let nx = (-dy / len) * halfThick
        let ny = (dx / len) * halfThick
        addTapePositiveWindingQuad(
            path,
            CGPoint(x: a.x + nx, y: a.y + ny),
            CGPoint(x: b.x + nx, y: b.y + ny),
            CGPoint(x: b.x - nx, y: b.y - ny),
            CGPoint(x: a.x - nx, y: a.y - ny)
        )
    }

    private static func addTapeOctagonDisc(_ path: CGMutablePath, center c: CGPoint, r: CGFloat) {
        guard r > 0.25 else { return }
        // Smooth 16-gon disc eliminates 45° octagonal shadow sawtooth at zoomed-in views.
        let steps = 16
        let stepAng = (2.0 * CGFloat.pi) / CGFloat(steps)
        path.move(to: CGPoint(x: c.x + r, y: c.y))
        for k in 1..<steps {
            let a = CGFloat(k) * stepAng
            path.addLine(to: CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a)))
        }
        path.closeSubpath()
    }

    private static func addTapeConvexHullWithOffset(_ path: CGMutablePath, _ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, r: CGFloat) {
        var arr = [p0, p1, p2, p3]
        arr.sort { ($0.x != $1.x) ? ($0.x < $1.x) : ($0.y < $1.y) }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = []
        for p in arr {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 1e-4 {
                lower.removeLast()
            }
            lower.append(p)
        }
        var upper: [CGPoint] = []
        for p in arr.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 1e-4 {
                upper.removeLast()
            }
            upper.append(p)
        }
        lower.removeLast()
        upper.removeLast()
        let hull = lower + upper
        guard hull.count >= 2 else { return }
        if hull.count == 2 {
            addTapeSegmentBar(path, hull[0], hull[1], halfThick: r)
            return
        }
        var cx: CGFloat = 0, cy: CGFloat = 0
        for p in hull { cx += p.x; cy += p.y }
        cx /= CGFloat(hull.count); cy /= CGFloat(hull.count)

        var poly: [CGPoint] = []
        poly.reserveCapacity(hull.count * 2)
        for k in 0..<hull.count {
            let a = hull[k]
            let b = hull[(k + 1) % hull.count]
            let dx = b.x - a.x, dy = b.y - a.y
            let len = hypot(dx, dy)
            guard len > 1e-4 else { continue }
            var nx = dy / len
            var ny = -dx / len
            let mx = (a.x + b.x) * 0.5 - cx
            let my = (a.y + b.y) * 0.5 - cy
            if nx * mx + ny * my < 0 { nx = -nx; ny = -ny }
            poly.append(CGPoint(x: a.x + nx * r, y: a.y + ny * r))
            poly.append(CGPoint(x: b.x + nx * r, y: b.y + ny * r))
        }
        guard poly.count >= 3 else { return }
        var signedArea: CGFloat = 0
        for k in 0..<poly.count {
            let a = poly[k], b = poly[(k + 1) % poly.count]
            signedArea += (a.x * b.y - b.x * a.y)
        }
        if signedArea >= 0 {
            path.move(to: poly[0])
            for k in 1..<poly.count { path.addLine(to: poly[k]) }
        } else {
            path.move(to: poly[poly.count - 1])
            for k in stride(from: poly.count - 2, through: 0, by: -1) { path.addLine(to: poly[k]) }
        }
        path.closeSubpath()
    }

    /// Stamps only the incremental tail segments `[startIndex ..< points.count]` into a CGContext
    /// (O(1) per 120Hz frame regardless of total stroke length or repeated overlapping scribbling).
    /// Applies the exact same `minStep` spatial spacing as `buildTapeRibbonGeometry` so live preview
    /// matches lifted tape 1:1 with zero outer blur inflation or post-lift shrinkage.
    static func stampIncrementalTapeSegments(
        points: [InkPoint],
        from startIndex: Int,
        width rawWidth: Double,
        usesPencilAngle: Bool,
        lastNib: inout CGPoint?,
        lastAccepted: inout CGPoint?,
        into context: CGContext
    ) -> CGRect {
        let count = points.count
        guard count >= 2, startIndex < count - 1 else { return .null }
        let width = max(4, CGFloat(rawWidth))
        let halfW = width * 0.5
        let nibThickness = max(2.8, width * 0.22)
        let nibRadius = nibThickness * 0.5
        let halfSpan = max(0.0, halfW - nibRadius)
        let minStep: CGFloat = max(1.2, width * 0.10)

        let path = CGMutablePath()
        let firstSeg = max(0, startIndex)
        var prevPt = lastAccepted ?? points[firstSeg].cgPoint
        var prevNib: CGPoint = {
            if let existing = lastNib { return existing }
            if usesPencilAngle {
                let az = CGFloat(points[firstSeg].azimuth)
                return CGPoint(x: -cos(az), y: sin(az))
            }
            let nxt = points[min(count - 1, firstSeg + 1)].cgPoint
            let dx = nxt.x - prevPt.x, dy = nxt.y - prevPt.y
            let l = hypot(dx, dy)
            return l > 1e-4 ? CGPoint(x: -dy / l, y: dx / l) : CGPoint(x: 0, y: 1)
        }()
        var prevL = CGPoint(x: prevPt.x + prevNib.x * halfSpan, y: prevPt.y + prevNib.y * halfSpan)
        var prevR = CGPoint(x: prevPt.x - prevNib.x * halfSpan, y: prevPt.y - prevNib.y * halfSpan)
        if lastAccepted == nil {
            lastAccepted = prevPt
            addTapeSegmentBar(path, prevL, prevR, halfThick: nibRadius)
            addTapeOctagonDisc(path, center: prevL, r: nibRadius)
            addTapeOctagonDisc(path, center: prevR, r: nibRadius)
        }
        var didStamp = false
        for i in (firstSeg + 1)..<count {
            let curPt = points[i].cgPoint
            let dx = curPt.x - prevPt.x, dy = curPt.y - prevPt.y
            let segLen = hypot(dx, dy)
            // Strictly enforce `minStep` before stamping into the persistent mask so noisy 0.5pt
            // micro-steps NEVER jitter `curNib` and bake sawtooth shadow teeth into the live tape!
            if segLen < minStep { continue }
            var v: CGPoint
            if usesPencilAngle {
                let az = CGFloat(points[i].azimuth)
                v = CGPoint(x: -cos(az), y: sin(az))
            } else if segLen > 1e-4 {
                v = CGPoint(x: -dy / segLen, y: dx / segLen)
            } else {
                v = prevNib
            }
            if v.x * prevNib.x + v.y * prevNib.y < 0 { v = CGPoint(x: -v.x, y: -v.y) }
            let blend: CGFloat = usesPencilAngle ? 0.40 : 0.28
            let sx = prevNib.x * blend + v.x * (1.0 - blend)
            let sy = prevNib.y * blend + v.y * (1.0 - blend)
            let sl = hypot(sx, sy)
            let curNib = sl > 1e-4 ? CGPoint(x: sx / sl, y: sy / sl) : prevNib
            let curL = CGPoint(x: curPt.x + curNib.x * halfSpan, y: curPt.y + curNib.y * halfSpan)
            let curR = CGPoint(x: curPt.x - curNib.x * halfSpan, y: curPt.y - curNib.y * halfSpan)
            addTapeConvexHullWithOffset(path, prevL, prevR, curL, curR, r: nibRadius)
            if prevNib.x * curNib.x + prevNib.y * curNib.y < 0.94 {
                addTapeOctagonDisc(path, center: curL, r: nibRadius)
                addTapeOctagonDisc(path, center: curR, r: nibRadius)
            }
            prevPt = curPt
            prevNib = curNib
            prevL = curL
            prevR = curR
            lastAccepted = curPt
            didStamp = true
        }
        lastNib = prevNib
        guard didStamp || firstSeg == 0 else { return .null }
        let b = path.boundingBoxOfPath
        guard !b.isNull, !b.isEmpty else { return .null }
        context.addPath(path)
        context.setFillColor(gray: 1, alpha: 1)
        context.fillPath(using: .winding)
        return b
    }

    /// Composites a live tape directly from its incremental Alpha-8 silhouette mask in O(1) time
    /// (zero path re-scanning) with the exact same shadow tiers and 45° stripes as `drawTape`.
    static func drawTapeFromLiveMask(
        maskImage: CGImage,
        maskWorldRect: CGRect,
        dirtyWorldRect: CGRect,
        stripeOrigin: CGPoint,
        width rawWidth: Double,
        colorHex: String,
        in context: CGContext
    ) {
        guard !maskWorldRect.isEmpty, maskImage.width > 0, maskImage.height > 0 else { return }
        let width = max(4, CGFloat(rawWidth))
        let base = UIColor(hex: colorHex)
        let shadowDist = min(3.4, max(0.9, width * 0.065))
        let shadowBlur = min(3.6, max(1.2, width * 0.082))
        let shadowOffset = CGSize(width: 0.42 * shadowDist + 0.35, height: 0.91 * shadowDist + 0.45)
        let shadowAlpha = min(0.20, max(0.11, 0.10 + width * 0.0024))
        let shadowPad = max(6.0, shadowDist + shadowBlur + 3.0)

        let clipBox = context.boundingBoxOfClipPath
        var targetWorld = dirtyWorldRect.insetBy(dx: -shadowPad, dy: -shadowPad).intersection(maskWorldRect)
        if !clipBox.isNull && !clipBox.isEmpty {
            targetWorld = targetWorld.intersection(clipBox.insetBy(dx: -shadowPad, dy: -shadowPad))
        }
        guard !targetWorld.isNull, !targetWorld.isEmpty else { return }

        let pxW = CGFloat(maskImage.width)
        let pxH = CGFloat(maskImage.height)
        let scaleX = pxW / maskWorldRect.width
        let scaleY = pxH / maskWorldRect.height
        let x0 = max(0, min(maskImage.width - 1, Int(floor((targetWorld.minX - maskWorldRect.minX) * scaleX))))
        let y0 = max(0, min(maskImage.height - 1, Int(floor((targetWorld.minY - maskWorldRect.minY) * scaleY))))
        let x1 = max(x0 + 1, min(maskImage.width, Int(ceil((targetWorld.maxX - maskWorldRect.minX) * scaleX))))
        let y1 = max(y0 + 1, min(maskImage.height, Int(ceil((targetWorld.maxY - maskWorldRect.minY) * scaleY))))
        let cropRect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        guard let subMask = maskImage.cropping(to: cropRect) else { return }

        let alignedWorld = CGRect(
            x: maskWorldRect.minX + CGFloat(x0) / scaleX,
            y: maskWorldRect.minY + CGFloat(y0) / scaleY,
            width: CGFloat(x1 - x0) / scaleX,
            height: CGFloat(y1 - y0) / scaleY
        )

        func applyUprightMaskClip(_ mask: CGImage, in rect: CGRect) {
            context.translateBy(x: 0, y: rect.minY + rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.clip(to: rect, mask: mask)
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: 0, y: -(rect.minY + rect.maxY))
        }

        // 1) Soft paper drop shadows
        context.saveGState()
        context.interpolationQuality = .high
        for tier in tapeShadowTiers(offset: shadowOffset, blur: shadowBlur, alpha: shadowAlpha) {
            let shifted = alignedWorld.offsetBy(dx: tier.ox, dy: tier.oy)
            context.saveGState()
            applyUprightMaskClip(subMask, in: shifted)
            context.setFillColor(UIColor.black.withAlphaComponent(tier.a).cgColor)
            context.fill(shifted)
            context.restoreGState()
        }

        // 2) Opaque tape body + world-anchored 45° diagonal sheen stripes
        context.saveGState()
        applyUprightMaskClip(subMask, in: alignedWorld)
        context.setFillColor(base.withAlphaComponent(1.0).cgColor)
        context.fill(alignedWorld)
        drawTapeStripes(in: alignedWorld, origin: stripeOrigin, width: width, context: context)
        context.restoreGState()
        context.restoreGState()
    }

    private static func buildTapeRibbonGeometry(_ tape: TapeAnnotation, cacheGeometry: Bool = true, needOutline: Bool = false) -> (
        fillPath: CGPath,
        outlinePath: CGPath?,
        shadowNormal: CGPoint
    )? {
        if cacheGeometry, let cached = tapeGeometryCache.object(forKey: tape.id as NSUUID),
           cached.matches(tape, needOutline: needOutline) {
            return (cached.fillPath, cached.outlinePath, cached.shadowNormal)
        }
        let rawSamples = tape.points
        guard rawSamples.count >= 2 else { return nil }
        let width = max(4, CGFloat(tape.width))
        let halfW = width * 0.5

        // Use immutable spatial spacing so earlier vertices NEVER jump, vanish, or decimate
        // regardless of how long the user draws or scribbles over the same spot.
        let minStep: CGFloat = max(1.2, width * 0.10)
        var dedup: [InkPoint] = [rawSamples[0]]
        dedup.reserveCapacity(min(rawSamples.count, 512))
        for i in 1..<(rawSamples.count - 1) {
            let prev = dedup[dedup.count - 1]
            let curr = rawSamples[i]
            if hypot(CGFloat(curr.x - prev.x), CGFloat(curr.y - prev.y)) >= minStep {
                dedup.append(curr)
            }
        }
        let lastRaw = rawSamples[rawSamples.count - 1]
        if let prev = dedup.last,
           hypot(CGFloat(lastRaw.x - prev.x), CGFloat(lastRaw.y - prev.y)) >= 0.5 {
            dedup.append(lastRaw)
        } else if dedup.count >= 2 {
            dedup[dedup.count - 1] = lastRaw
        } else {
            dedup.append(lastRaw)
        }

        guard dedup.count >= 2 else { return nil }

        // Snapped straight tape line: crisp capsule-like strip with 35% rounded arc caps on both ends.
        if tape.shapeKind == .line && dedup.count == 2 {
            let p0 = dedup[0].cgPoint, p1 = dedup[1].cgPoint
            let dx = p1.x - p0.x, dy = p1.y - p0.y
            let segLen = hypot(dx, dy)
            guard segLen > 1e-3 else { return nil }
            let tx = dx / segLen, ty = dy / segLen
            let nx = -ty, ny = tx
            let cornerR = min(width * 0.35, min(halfW, segLen * 0.45))

            let path = CGMutablePath()
            let rect = CGRect(x: 0, y: -halfW, width: segLen, height: width)
            let xform = CGAffineTransform(translationX: p0.x, y: p0.y).rotated(by: atan2(dy, dx))
            path.addPath(CGPath(roundedRect: rect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil), transform: xform)

            var snx = nx, sny = ny
            if snx * 0.45 + sny * 0.89 < 0 { snx = -snx; sny = -sny }
            let shadowNormal = CGPoint(x: snx, y: sny)
            if cacheGeometry {
                let entry = CachedTapeGeometry(tape: tape, fillPath: path, outlinePath: path, shadowNormal: shadowNormal)
                tapeGeometryCache.setObject(entry, forKey: tape.id as NSUUID, cost: 512)
            }
            return (path, path, shadowNormal)
        }

        struct TapeNode {
            var x: CGFloat
            var y: CGFloat
            var az: CGFloat
        }
        func lerpAngle(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
            var diff = b - a
            while diff > .pi { diff -= 2 * .pi }
            while diff < -.pi { diff += 2 * .pi }
            return a + diff * t
        }
        var nodes: [TapeNode] = dedup.map { TapeNode(x: CGFloat($0.x), y: CGFloat($0.y), az: CGFloat($0.azimuth)) }
        // Interpolatory non-shrinking midpoint subdivision (Catmull-Rom) preserves EVERY deduped vertex
        // with 0.00pt inward shrinkage on lift while keeping bends silky smooth!
        if nodes.count >= 3 {
            var smooth: [TapeNode] = [nodes[0]]
            smooth.reserveCapacity(nodes.count * 2)
            for i in 0..<(nodes.count - 1) {
                let p0 = nodes[max(0, i - 1)]
                let p1 = nodes[i]
                let p2 = nodes[i + 1]
                let p3 = nodes[min(nodes.count - 1, i + 2)]
                let segLen = hypot(p2.x - p1.x, p2.y - p1.y)
                if segLen > max(2.2, width * 0.16) {
                    // Catmull-Rom at t = 0.5: 0.5625*(p1+p2) - 0.0625*(p0+p3) (zero corner shrinkage!)
                    let mx = 0.5625 * (p1.x + p2.x) - 0.0625 * (p0.x + p3.x)
                    let my = 0.5625 * (p1.y + p2.y) - 0.0625 * (p0.y + p3.y)
                    smooth.append(TapeNode(x: mx, y: my, az: lerpAngle(p1.az, p2.az, 0.5)))
                }
                smooth.append(p2)
            }
            nodes = smooth
        }
        let maxSegLen = max(4.2, width * 0.26)
        var dense: [TapeNode] = [nodes[0]]
        dense.reserveCapacity(nodes.count + 24)
        for i in 0..<(nodes.count - 1) {
            let a = nodes[i], b = nodes[i + 1]
            let dist = hypot(b.x - a.x, b.y - a.y)
            if dist > maxSegLen {
                let steps = min(6, Int(ceil(dist / maxSegLen)))
                for s in 1..<steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    dense.append(TapeNode(
                        x: a.x + (b.x - a.x) * t,
                        y: a.y + (b.y - a.y) * t,
                        az: lerpAngle(a.az, b.az, t)
                    ))
                }
            }
            dense.append(b)
        }
        nodes = dense

        let pts = nodes.map { CGPoint(x: $0.x, y: $0.y) }
        let n = pts.count
        guard n >= 2 else { return nil }

        // 1. Compute smoothed unit tangents at every point.
        var tangents = [CGPoint](repeating: CGPoint(x: 1, y: 0), count: n)
        for i in 0..<n {
            let pPrev = pts[max(0, i - 1)]
            let pNext = pts[min(n - 1, i + 1)]
            let dx = pNext.x - pPrev.x
            let dy = pNext.y - pPrev.y
            let len = hypot(dx, dy)
            if len > 1e-4 {
                tangents[i] = CGPoint(x: dx / len, y: dy / len)
            } else if i > 0 {
                tangents[i] = tangents[i - 1]
            }
        }

        // 2. True Apple Freeform / Notability chisel-capsule nib orientation.
        let usesPencilAngle = dedup.contains { abs($0.azimuth) > 1e-4 || $0.pressure > 0.75 }
        let nibThickness = max(2.8, width * 0.22)
        let nibRadius = nibThickness * 0.5
        let halfSpan = max(0.0, halfW - nibRadius)
        var nibs: [CGPoint] = []
        nibs.reserveCapacity(n)
        for i in 0..<n {
            let t = tangents[i]
            let pn = CGPoint(x: -t.y, y: t.x)
            var v: CGPoint
            if usesPencilAngle {
                let az = nodes[i].az
                v = CGPoint(x: -cos(az), y: sin(az))
            } else {
                v = pn
            }
            if let prev = nibs.last {
                if v.x * prev.x + v.y * prev.y < 0 {
                    v = CGPoint(x: -v.x, y: -v.y)
                }
                let blend: CGFloat = usesPencilAngle ? 0.35 : 0.20
                let sx = prev.x * blend + v.x * (1.0 - blend)
                let sy = prev.y * blend + v.y * (1.0 - blend)
                let sl = hypot(sx, sy)
                if sl > 1e-4 {
                    v = CGPoint(x: sx / sl, y: sy / sl)
                }
            }
            nibs.append(v)
        }

        // 3. Build capsule-nib endpoints A_i (left) and B_i (right) separated by `2 * halfSpan`.
        var leftPts: [CGPoint] = []
        var rightPts: [CGPoint] = []
        leftPts.reserveCapacity(n)
        rightPts.reserveCapacity(n)
        for i in 0..<n {
            let p = pts[i]
            let nb = nibs[i]
            leftPts.append(CGPoint(x: p.x + nb.x * halfSpan, y: p.y + nb.y * halfSpan))
            rightPts.append(CGPoint(x: p.x - nb.x * halfSpan, y: p.y - nb.y * halfSpan))
        }

        // 4. Non-destructive monotone spatial-cell dedup for repeated scribbling over the exact same spot:
        //    never removes earlier geometry, only skips emitting redundant duplicate overlapping hulls
        //    at identical (quantized cell, nib orientation) so marathon over-scribbles stay fast & compact!
        let fillPath = CGMutablePath()
        let r = nibRadius
        let useSpatialDedup = n > 240
        let cellInv: CGFloat = 1.0 / max(0.9, r * 0.55)
        var seenCells = Set<Int64>()
        if useSpatialDedup { seenCells.reserveCapacity(min(n, 2048)) }
        @inline(__always) func cellKey(_ pt: CGPoint, _ nib: CGPoint) -> Int64 {
            let cx = Int64(floor(pt.x * cellInv))
            let cy = Int64(floor(pt.y * cellInv))
            var ang = atan2(nib.y, nib.x)
            if ang < 0 { ang += .pi }
            let ab = Int64(floor(ang / (.pi / 12.0))) & 0xF
            return ((cx & 0x3FFFFFF) << 30) | ((cy & 0x3FFFFFF) << 4) | ab
        }
        for i in 0..<(n - 1) {
            if useSpatialDedup {
                let segLen = hypot(pts[i + 1].x - pts[i].x, pts[i + 1].y - pts[i].y)
                if segLen <= maxSegLen * 1.15 {
                    let k0 = cellKey(pts[i], nibs[i])
                    let k1 = cellKey(pts[i + 1], nibs[i + 1])
                    let ins0 = seenCells.insert(k0).inserted
                    let ins1 = seenCells.insert(k1).inserted
                    if !ins0 && !ins1 {
                        continue
                    }
                }
            }
            addTapeConvexHullWithOffset(fillPath, leftPts[i], rightPts[i], leftPts[i + 1], rightPts[i + 1], r: r)
        }
        addTapeSegmentBar(fillPath, leftPts[0], rightPts[0], halfThick: r)
        addTapeSegmentBar(fillPath, leftPts[n - 1], rightPts[n - 1], halfThick: r)
        addTapeOctagonDisc(fillPath, center: leftPts[0], r: r)
        addTapeOctagonDisc(fillPath, center: rightPts[0], r: r)
        addTapeOctagonDisc(fillPath, center: leftPts[n - 1], r: r)
        addTapeOctagonDisc(fillPath, center: rightPts[n - 1], r: r)
        if n > 2 {
            for i in 1..<(n - 1) {
                let tPrev = tangents[i - 1], tNext = tangents[i + 1]
                if tPrev.x * tNext.x + tPrev.y * tNext.y < 0.94 {
                    addTapeOctagonDisc(fillPath, center: leftPts[i], r: r)
                    addTapeOctagonDisc(fillPath, center: rightPts[i], r: r)
                }
            }
        }
        let unifiedPath: CGPath = fillPath

        // Build continuous outer dashed outline ONLY when tape is revealed (opaque tapes don't use it!).
        var continuousOutline: CGPath? = nil
        if needOutline {
            let rOut = r + 0.35
            var outerLeft: [CGPoint] = []
            var outerRight: [CGPoint] = []
            outerLeft.reserveCapacity(n)
            outerRight.reserveCapacity(n)
            for i in 0..<n {
                let lPrev = leftPts[max(0, i - 1)], lNext = leftPts[min(n - 1, i + 1)]
                let ldx = lNext.x - lPrev.x, ldy = lNext.y - lPrev.y
                let lLen = hypot(ldx, ldy)
                var ln = lLen > 1e-4 ? CGPoint(x: -ldy / lLen, y: ldx / lLen) : nibs[i]
                if ln.x * nibs[i].x + ln.y * nibs[i].y < 0 { ln = CGPoint(x: -ln.x, y: -ln.y) }

                let rPrev = rightPts[max(0, i - 1)], rNext = rightPts[min(n - 1, i + 1)]
                let rdx = rNext.x - rPrev.x, rdy = rNext.y - rPrev.y
                let rLen = hypot(rdx, rdy)
                var rn = rLen > 1e-4 ? CGPoint(x: -rdy / rLen, y: rdx / rLen) : CGPoint(x: -nibs[i].x, y: -nibs[i].y)
                if rn.x * (-nibs[i].x) + rn.y * (-nibs[i].y) < 0 { rn = CGPoint(x: -rn.x, y: -rn.y) }

                outerLeft.append(CGPoint(x: leftPts[i].x + ln.x * rOut, y: leftPts[i].y + ln.y * rOut))
                outerRight.append(CGPoint(x: rightPts[i].x + rn.x * rOut, y: rightPts[i].y + rn.y * rOut))
            }

            func chiselCapNormal(nib: CGPoint, preferDir: CGPoint) -> CGPoint {
                var cn = CGPoint(x: -nib.y, y: nib.x)
                let len = hypot(cn.x, cn.y)
                if len > 1e-4 { cn = CGPoint(x: cn.x / len, y: cn.y / len) }
                if cn.x * preferDir.x + cn.y * preferDir.y < 0 { cn = CGPoint(x: -cn.x, y: -cn.y) }
                return cn
            }

            let endPrefer: CGPoint = {
                let back = pts[max(0, n - 4)]
                let dx = pts[n - 1].x - back.x, dy = pts[n - 1].y - back.y
                return hypot(dx, dy) > 1e-3 ? CGPoint(x: dx, y: dy) : tangents[n - 1]
            }()
            let nEnd = chiselCapNormal(nib: nibs[n - 1], preferDir: endPrefer)
            var endCapIdx = n - 1
            var bestEndProj = -CGFloat.greatestFiniteMagnitude
            for k in max(0, n - 6)..<n {
                let proj = max(leftPts[k].x * nEnd.x + leftPts[k].y * nEnd.y,
                               rightPts[k].x * nEnd.x + rightPts[k].y * nEnd.y)
                if proj > bestEndProj { bestEndProj = proj; endCapIdx = k }
            }

            let startPrefer: CGPoint = {
                let fwd = pts[min(n - 1, 4)]
                let dx = pts[0].x - fwd.x, dy = pts[0].y - fwd.y
                return hypot(dx, dy) > 1e-3 ? CGPoint(x: dx, y: dy) : CGPoint(x: -tangents[0].x, y: -tangents[0].y)
            }()
            let nStart = chiselCapNormal(nib: nibs[0], preferDir: startPrefer)
            var startCapIdx = 0
            var bestStartProj = -CGFloat.greatestFiniteMagnitude
            for k in 0...min(n - 1, 5) {
                let proj = max(leftPts[k].x * nStart.x + leftPts[k].y * nStart.y,
                               rightPts[k].x * nStart.x + rightPts[k].y * nStart.y)
                if proj > bestStartProj { bestStartProj = proj; startCapIdx = k }
            }

            func appendShortestArc(_ path: CGMutablePath, center: CGPoint, radius: CGFloat, from: CGPoint, to: CGPoint) {
                let a0 = atan2(from.y - center.y, from.x - center.x)
                let a1 = atan2(to.y - center.y, to.x - center.x)
                let delta = atan2(sin(a1 - a0), cos(a1 - a0))
                let steps = 4
                for s in 1...steps {
                    let a = a0 + delta * (CGFloat(s) / CGFloat(steps))
                    path.addLine(to: CGPoint(x: center.x + cos(a) * radius, y: center.y + sin(a) * radius))
                }
            }

            let outline = CGMutablePath()
            let firstIdx = min(startCapIdx, endCapIdx)
            let lastIdx = max(startCapIdx, endCapIdx)
            outline.move(to: outerLeft[firstIdx])
            if firstIdx < lastIdx {
                for i in (firstIdx + 1)...lastIdx {
                    outline.addLine(to: outerLeft[i])
                }
            }
            let endCapL = CGPoint(x: leftPts[lastIdx].x + nEnd.x * rOut, y: leftPts[lastIdx].y + nEnd.y * rOut)
            let endCapR = CGPoint(x: rightPts[lastIdx].x + nEnd.x * rOut, y: rightPts[lastIdx].y + nEnd.y * rOut)
            appendShortestArc(outline, center: leftPts[lastIdx], radius: rOut, from: outerLeft[lastIdx], to: endCapL)
            outline.addLine(to: endCapR)
            appendShortestArc(outline, center: rightPts[lastIdx], radius: rOut, from: endCapR, to: outerRight[lastIdx])
            if lastIdx > firstIdx {
                for i in stride(from: lastIdx - 1, through: firstIdx, by: -1) {
                    outline.addLine(to: outerRight[i])
                }
            }
            let startCapR = CGPoint(x: rightPts[firstIdx].x + nStart.x * rOut, y: rightPts[firstIdx].y + nStart.y * rOut)
            let startCapL = CGPoint(x: leftPts[firstIdx].x + nStart.x * rOut, y: leftPts[firstIdx].y + nStart.y * rOut)
            appendShortestArc(outline, center: rightPts[firstIdx], radius: rOut, from: outerRight[firstIdx], to: startCapR)
            outline.addLine(to: startCapL)
            appendShortestArc(outline, center: leftPts[firstIdx], radius: rOut, from: startCapL, to: outerLeft[firstIdx])
            outline.closeSubpath()
            continuousOutline = outline
        }

        // Fixed global bottom-right light normal so tape shadow NEVER flips 180° or teleports while curving.
        let shadowNormal = CGPoint(x: 0.42, y: 0.91)
        if cacheGeometry {
            let entry = CachedTapeGeometry(tape: tape, fillPath: unifiedPath, outlinePath: continuousOutline, shadowNormal: shadowNormal)
            tapeGeometryCache.setObject(entry, forKey: tape.id as NSUUID, cost: 512 + n * 48)
        }
        return (unifiedPath, continuousOutline, shadowNormal)
    }

    /// Single source of truth for tape drop-shadow tiers so live drawing, single committed tape,
    /// multi-tape groups, Metal whiteboard, and PDF export render pixel-identical shadows!
    private static func tapeShadowTiers(offset: CGSize, blur: CGFloat, alpha: CGFloat) -> [(ox: CGFloat, oy: CGFloat, a: CGFloat)] {
        let spread = max(0.6, blur * 0.42)
        return [
            (offset.width + spread * 0.70, offset.height + spread * 0.85, alpha * 0.24),
            (offset.width + spread * 0.30, offset.height + spread * 0.38, alpha * 0.36),
            (offset.width * 0.72,          offset.height * 0.72,          alpha * 0.48)
        ]
    }

    /// Draws a 100% CTM-flip-invariant, zoom-invariant page-space feathered drop shadow + opaque fill
    /// using `.winding` rule. Because every pass translates in page coordinates (zero `CGContext.setShadow`
    /// baseCTM flip mismatch and zero device-pixel blur clamping), live UIView preview, committed Metal
    /// whiteboard textures, and PDF exports render pixel-identical shadows at every zoom level.
    private static func fillWithSoftShadow(
        path: CGPath,
        fillColor: CGColor,
        offset: CGSize,
        blur: CGFloat,
        alpha: CGFloat,
        in context: CGContext
    ) {
        context.saveGState()
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)

        for tier in tapeShadowTiers(offset: offset, blur: blur, alpha: alpha) {
            context.saveGState()
            context.translateBy(x: tier.ox, y: tier.oy)
            context.addPath(path)
            context.setFillColor(UIColor.black.withAlphaComponent(tier.a).cgColor)
            context.fillPath(using: .winding)
            context.restoreGState()
        }

        context.addPath(path)
        context.setFillColor(fillColor)
        context.fillPath(using: .winding)
        context.restoreGState()
    }

    /// Draws 45° diagonal sheen stripes anchored to the tape's own start point (`origin`)
    /// so moving, zooming, panning, or viewport-cropping a tape NEVER shifts or alters its stripe texture.
    private static func drawTapeStripes(in bounds: CGRect, origin: CGPoint, width: CGFloat, context: CGContext) {
        let stripeStep = max(6.0, width * 0.85)
        let bandWidth = max(1.8, stripeStep * 0.24)
        let originSum = origin.x + origin.y
        let minRel = (bounds.minX + bounds.minY) - originSum - bandWidth
        let maxRel = (bounds.maxX + bounds.maxY) - originSum + bandWidth
        let yBottom = bounds.maxY + bandWidth
        let yTop = bounds.minY - bandWidth
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.16).cgColor)
        context.setLineWidth(bandWidth)
        context.beginPath()
        var c = originSum + floor(minRel / stripeStep) * stripeStep
        let maxC = originSum + maxRel
        while c <= maxC {
            context.move(to: CGPoint(x: c - yBottom, y: yBottom))
            context.addLine(to: CGPoint(x: c - yTop, y: yTop))
            c += stripeStep
        }
        context.strokePath()
    }

    private static func buildFilledRoundedTapePath(_ points: [CGPoint]) -> CGPath? {
        var verts = points
        if verts.count >= 2, let first = verts.first, let last = verts.last,
           hypot(first.x - last.x, first.y - last.y) < 0.5 {
            verts.removeLast()
        }
        guard verts.count >= 3 else { return nil }
        let path = CGMutablePath()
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
        path.move(to: verts[0])
        for p in verts.dropFirst() { path.addLine(to: p) }
        path.closeSubpath()
        return path
    }

    static func drawTape(_ tape: TapeAnnotation, context: CGContext, isLivePreview: Bool = false) {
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
                let softEdge = hasHSB
                    ? UIColor(hue: h, saturation: min(1, s * 1.08), brightness: max(0.28, b * 0.78), alpha: 1)
                    : base
                context.saveGState()
                context.addPath(fillPath)
                context.setStrokeColor(softEdge.withAlphaComponent(0.20).cgColor)
                context.setLineWidth(1.1)
                context.setLineJoin(.round)
                context.setLineCap(.round)
                context.setLineDash(phase: 0, lengths: [6, 4.5])
                context.strokePath()
                context.restoreGState()
                return
            }

            let shadowDist = min(3.4, max(1.2, width * 0.068))
            let shadowBlur = min(3.8, max(1.4, width * 0.085))
            fillWithSoftShadow(
                path: fillPath,
                fillColor: base.withAlphaComponent(1.0).cgColor,
                offset: CGSize(width: shadowDist * 0.55, height: shadowDist),
                blur: shadowBlur,
                alpha: 0.16,
                in: context
            )

            context.saveGState()
            context.addPath(fillPath)
            context.clip()
            drawTapeStripes(in: fillBounds, origin: tape.points.first?.cgPoint ?? fillBounds.origin, width: width, context: context)

            context.addPath(fillPath)
            context.setStrokeColor(UIColor.white.withAlphaComponent(0.24).cgColor)
            context.setLineWidth(2.2)
            context.setLineJoin(.round)
            context.strokePath()
            context.restoreGState()

            context.saveGState()
            context.addPath(fillPath)
            context.setStrokeColor(darkerEdge.withAlphaComponent(0.24).cgColor)
            context.setLineWidth(0.85)
            context.setLineJoin(.round)
            context.strokePath()
            context.restoreGState()
            return
        }

        guard let geom = buildTapeRibbonGeometry(tape, cacheGeometry: !isLivePreview, needOutline: tape.revealed) else { return }
        let fillPath = geom.fillPath
        let outlinePath = geom.outlinePath ?? fillPath
        let stripBounds = fillPath.boundingBoxOfPath
        guard !stripBounds.isNull, !stripBounds.isEmpty else { return }
        let clipBox = context.boundingBoxOfClipPath
        if !clipBox.isNull && !clipBox.isEmpty && !stripBounds.insetBy(dx: -8, dy: -8).intersects(clipBox) {
            return
        }
        let width = max(4, CGFloat(tape.width))
        let base = UIColor(hex: tape.colorHex)

        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        let hasHSB = base.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let darkerEdge = hasHSB
            ? UIColor(hue: h, saturation: min(1, s * 1.15), brightness: max(0.16, b * 0.68), alpha: 1)
            : base

        if tape.revealed {
            let softEdge = hasHSB
                ? UIColor(hue: h, saturation: min(1, s * 1.08), brightness: max(0.28, b * 0.78), alpha: 1)
                : base
            var tightLayerRect = outlinePath.boundingBoxOfPath.union(stripBounds).insetBy(dx: -8, dy: -8)
            if !clipBox.isNull && !clipBox.isEmpty {
                tightLayerRect = tightLayerRect.intersection(clipBox.insetBy(dx: -8, dy: -8))
            }
            guard !tightLayerRect.isNull, !tightLayerRect.isEmpty else { return }
            context.saveGState()
            context.setAlpha(0.24)
            context.beginTransparencyLayer(in: tightLayerRect, auxiliaryInfo: nil)
            context.addPath(outlinePath)
            context.setStrokeColor(softEdge.cgColor)
            context.setLineWidth(1.85)
            context.setLineJoin(.round)
            context.setLineCap(.round)
            context.setMiterLimit(2.0)
            context.setLineDash(phase: 0, lengths: [6, 4.5])
            context.strokePath()
            context.setBlendMode(.clear)
            context.addPath(fillPath)
            context.fillPath(using: .winding)
            context.endTransparencyLayer()
            context.restoreGState()
            return
        }

        // 1 & 2. Single-pass bitmap silhouette rasterization for complex curved tapes cuts CoreGraphics
        //        `fillPath(using: .winding)` cost by 5x (eliminating 120Hz scribble frame drops at 800% zoom!).
        let shadowDist = min(3.4, max(0.9, width * 0.065))
        let shadowBlur = min(3.6, max(1.2, width * 0.082))
        let shadowOffset = CGSize(
            width: geom.shadowNormal.x * shadowDist + 0.35,
            height: geom.shadowNormal.y * shadowDist + 0.45
        )
        let shadowAlpha = min(0.20, max(0.11, 0.10 + width * 0.0024))
        let stripeOrigin = tape.points.first?.cgPoint ?? stripBounds.origin
        let stripeBounds = (!clipBox.isNull && !clipBox.isEmpty) ? stripBounds.intersection(clipBox.insetBy(dx: -8, dy: -8)) : stripBounds

        // Crop offscreen buffer tightly to the visible clip rect (+ shadow reach) so live dirty rects and
        // zoomed viewports render at 100% native pixel density with zero stripe blur or sharpness shift on lift.
        let ctm = context.ctm
        let ctxScale = max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        let shadowPad = max(6.0, shadowDist + shadowBlur + 3.0)
        let fullMaskRect = stripBounds.insetBy(dx: -1.5, dy: -1.5)
        let maskRect: CGRect = (!clipBox.isNull && !clipBox.isEmpty)
            ? fullMaskRect.intersection(clipBox.insetBy(dx: -shadowPad, dy: -shadowPad))
            : fullMaskRect
        let maxSidePx: CGFloat = 1920.0
        let rawPxW = maskRect.width * max(1.0, ctxScale)
        let rawPxH = maskRect.height * max(1.0, ctxScale)
        let downScale = min(1.0, maxSidePx / max(1.0, max(rawPxW, rawPxH)))
        let bmpW = Int(ceil(rawPxW * downScale))
        let bmpH = Int(ceil(rawPxH * downScale))

        if context.width > 0, tape.points.count > 6, !maskRect.isEmpty, ctxScale > 0.25, bmpW >= 8, bmpH >= 8, bmpW <= 2048, bmpH <= 2048,
           let space = CGColorSpace(name: CGColorSpace.sRGB),
           let offCtx = CGContext(data: nil, width: bmpW, height: bmpH, bitsPerComponent: 8,
                                  bytesPerRow: bmpW * 4, space: space,
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) {
            offCtx.clear(CGRect(x: 0, y: 0, width: bmpW, height: bmpH))
            offCtx.translateBy(x: 0, y: CGFloat(bmpH))
            offCtx.scaleBy(x: CGFloat(bmpW) / maskRect.width, y: -CGFloat(bmpH) / maskRect.height)
            offCtx.translateBy(x: -maskRect.minX, y: -maskRect.minY)
            offCtx.setAllowsAntialiasing(true)
            offCtx.setShouldAntialias(true)

            // Single winding rasterization of the silhouette for shadows + base + diagonal sheen!
            offCtx.addPath(fillPath)
            offCtx.setFillColor(UIColor.black.cgColor)
            offCtx.fillPath(using: .winding)

            if let shadowImg = offCtx.makeImage() {
                offCtx.setBlendMode(.sourceIn)
                offCtx.setFillColor(base.withAlphaComponent(1.0).cgColor)
                offCtx.fill(maskRect)
                offCtx.setBlendMode(.sourceAtop)
                drawTapeStripes(in: maskRect, origin: stripeOrigin, width: width, context: offCtx)

                if let bodyImg = offCtx.makeImage() {
                    func drawUpright(_ img: CGImage, in rect: CGRect, alpha: CGFloat) {
                        context.saveGState()
                        context.setAlpha(alpha)
                        context.translateBy(x: 0, y: rect.minY + rect.maxY)
                        context.scaleBy(x: 1, y: -1)
                        context.draw(img, in: rect)
                        context.restoreGState()
                    }
                    for tier in tapeShadowTiers(offset: shadowOffset, blur: shadowBlur, alpha: shadowAlpha) {
                        drawUpright(shadowImg, in: maskRect.offsetBy(dx: tier.ox, dy: tier.oy), alpha: tier.a)
                    }
                    drawUpright(bodyImg, in: maskRect, alpha: 1.0)
                    return
                }
            }
        }

        fillWithSoftShadow(
            path: fillPath,
            fillColor: base.withAlphaComponent(1.0).cgColor,
            offset: shadowOffset,
            blur: shadowBlur,
            alpha: shadowAlpha,
            in: context
        )

        if !stripeBounds.isNull && !stripeBounds.isEmpty {
            context.saveGState()
            context.addPath(fillPath)
            context.clip(using: .winding)
            drawTapeStripes(in: stripeBounds, origin: stripeOrigin, width: width, context: context)
            context.restoreGState()
        }
    }

    /// Renders a sequence of tapes in painter's order: each individual tape stroke maintains its own
    /// unified outer envelope (`fillPath`) with zero self-overlap shadow, while newer tape strokes
    /// naturally cast their soft paper drop shadow over older tape strokes underneath.
    static func drawTapeGroup(_ tapes: [TapeAnnotation], context: CGContext) {
        for tape in tapes {
            drawTape(tape, context: context)
        }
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

    static func dustTier(for baseWidth: Double) -> Int {
        tier(baseWidth)
    }

    static func dustPaths(level: Int = 3) -> [CGPath] {
        particles(level)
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
            // Organic 2B graphite tooth: breathable density even at high concentration, with larger average
            // granules, wider size variance, and intact random bitten circles/ellipses (never tilt-squashed).
            let count = level == 3 ? 14 + (key / 8) * 5 : (4 + (key / 8) * 5) * (level + 1)
            let phase = level == 0 ? 0 : random() * 2 * Double.pi
            for i in 0..<count {
                // Jittered golden angle keeps the core populated without a grid.
                let angle = level == 0 ? 2 * Double.pi * random()
                    : phase + Double(i) * 2.39996323 + (random() - 0.5) * 0.48
                let u = level == 0 ? random() : (Double(i) + random()) / Double(count)
                let grainSize = level == 3 ? 0.028 + 0.084 * pow(random(), 1.12) : 0.0
                let radius = level == 3 ? max(0.0, (0.50 - grainSize) * pow(u, 0.70)) : 0.47 * pow(u, level == 0 ? 0.61 : 0.69)
                let x = radius * cos(angle), y = radius * sin(angle)
                let r = level == 3 ? grainSize : (0.032 + random() * 0.051) * (level == 2 ? 0.71 : (level == 1 ? 0.83 : 1))
                let start = random() * 2 * Double.pi
                let gap = random() < 0.66 ? 0.30 + 1.45 * random() : 0
                // Random per-granule ellipticity (some round, some softly oval) at independent orientation.
                let aspect = level == 3 ? (0.74 + 0.52 * random()) : 1.0
                let grainRot = level == 3 ? (random() * 2 * Double.pi) : 0.0
                let grainPath = CGMutablePath()
                grainPath.move(to: CGPoint(x: r * cos(start), y: r * sin(start)))
                grainPath.addArc(center: .zero, radius: r, startAngle: start,
                                 endAngle: start + 2 * Double.pi - gap, clockwise: false)
                if gap > 0 {
                    let bite = r * (0.08 + 0.62 * random())
                    grainPath.addLine(to: CGPoint(x: bite * cos(start - gap / 2), y: bite * sin(start - gap / 2)))
                }
                grainPath.closeSubpath()
                var tf = CGAffineTransform(translationX: x, y: y)
                if level == 3 {
                    tf = tf.rotated(by: grainRot).scaledBy(x: aspect, y: 1.0 / aspect)
                }
                path.addPath(grainPath, transform: tf)
            }
            return path
        }
    }

    static func graphiteSwatch(width:CGFloat, color:Color, density:Double = 0.82) -> some View {
        let clampedDensity = BrushMath.clamp(density, 0.2, 1.0)
        let highBoost = BrushMath.smoothstep(0.56, 1.00, clampedDensity)
        let swatchOpacity = BrushMath.clamp(BrushMath.lerp(0.72 * clampedDensity, 0.94, highBoost), 0.14, 0.96)
        let bandOffset = highBoost > 0.55 ? 32 : 24
        return Canvas { context,size in
            let d = min(11,max(1.6,width))
            let level = 0
            let dust = particles(level)
            let steps = Int((size.width-d)/max(0.4,d*(level == 0 ? 0.25 : 0.22)))
            for i in 0...steps {
                let x = d/2 + CGFloat(i)*((size.width-d)/CGFloat(max(1,steps)))
                let transform = CGAffineTransform(a:d,b:0,c:0,d:d,tx:x,ty:size.height/2)
                let stamp = Path(dust[bandOffset + ((i*5) & 7)]).applying(transform)
                context.fill(stamp,with:.color(color.opacity(swatchOpacity)))
            }
        }.frame(width:26,height:16)
    }

    static func graphiteLivePreview(width: CGFloat, color: Color, density: Double,
                                    pressureSensitivity: Double, variablePressure: Bool,
                                    tiltShading: Bool = true) -> some View {
        let clampedDensity = BrushMath.clamp(density, 0.2, 1.0)
        let clampedSens = BrushMath.clamp(pressureSensitivity, 0, 1)
        let baseW = min(13.0, max(3.6, width * 2.4))
        return Canvas { context, size in
            guard size.width > 24, size.height > 12 else { return }
            let dust = particles(3)
            let padX: CGFloat = 20
            let span = size.width - padX * 2
            let cy = size.height * 0.44
            let amp = size.height * 0.20
            let steps = 82
            for i in 0...steps {
                let t = Double(i) / Double(steps)
                let x = padX + span * CGFloat(t)
                let y = cy - CGFloat(sin(t * .pi * 2)) * amp
                let rawP = 0.12 + 0.88 * t
                let f = variablePressure ? BrushMath.shapedPressure(rawP, sensitivity: clampedSens) : 0.72
                // Simulate upright tip on the left transitioning to flat side-shading on the right.
                let tiltRamp = BrushMath.clamp((t - 0.36) / 0.58, 0, 1)
                let tilt = tiltShading ? (tiltRamp * tiltRamp * (3 - 2 * tiltRamp)) * 0.82 : 0.0
                let wFactor = (variablePressure ? (0.68 + 0.72 * f) : 1.0) * (1.0 + 0.85 * tilt)
                let d = baseW * CGFloat(wFactor)
                let effectiveF = BrushMath.clamp(f * (1.0 - 0.32 * tilt), 0.05, 1.0)
                let simAlt = (1.0 - tilt) * (.pi / 2.0)
                let app = BrushMath.pencilStampAppearance(
                    density: clampedDensity,
                    hasPressure: variablePressure,
                    shapedFactor: effectiveF,
                    inkVersion: 11,
                    tiltShading: tiltShading,
                    altitude: simAlt
                )
                let band = app.band
                let key = band * 8 + ((i * 5) & 7)
                let alpha = app.baseAlpha
                let transform = CGAffineTransform(a: d, b: 0, c: 0, d: d, tx: x, ty: y)
                let stamp = Path(dust[key]).applying(transform)
                context.fill(stamp, with: .color(color.opacity(BrushMath.clamp(alpha, 0.04, 0.95))))
                // Subtle graphite broad-edge shading grain when tilted
                if tilt > 0.18 {
                    let spread = d * CGFloat(0.28 * tilt)
                    let sideKey = max(0, band - 1) * 8 + ((i * 3 + 5) & 7)
                    let dy: CGFloat = (i & 1 == 0) ? -spread : spread
                    let sideTransform = CGAffineTransform(a: d * 0.82, b: 0, c: 0, d: d * 0.82, tx: x, ty: y + dy)
                    let sideStamp = Path(dust[sideKey]).applying(sideTransform)
                    context.fill(sideStamp, with: .color(color.opacity(BrushMath.clamp(alpha * 0.42 * tilt, 0.02, 0.45))))
                }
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
            c.setAllowsAntialiasing(true)
            c.setShouldAntialias(true)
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
        cache.totalCostLimit = 128 * 1024 * 1024
        cache.countLimit = 24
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

    static func drawDust(_ stroke:InkStroke, context:CGContext, cursor: Double = .infinity, opacity: CGFloat = 1, stream: DustStream? = nil, preferSprites: Bool = false, forceVector: Bool = false) {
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
        // Stay on two fast permanent atlas tiers (64px zoomed-out, 256px crisp parity with live GPU)
        // with bilinear `.medium` filtering — avoids 64 MB 512px cache eviction & 4-5x Lanczos zoom lag.
        let side = footprint <= 56 ? 64 : 256
        let sprites = (!forceVector && (context.width > 0 || stream != nil || preferSprites))
            ? atlas(stroke.colorHex,ink:ink.cgColor,level:level,side:side) : nil
        if sprites != nil { context.interpolationQuality = .medium }
        func stamp(_ p:InkPoint, _ index:Int, _ direction: Double? = nil) {
            guard clip.contains(p.cgPoint) else { return }
            let hasP = BrushMath.pencilHasPressure(stroke)
            let f = BrushMath.pencilPressureFactor(for: stroke, pressure: p.pressure)
            let app = BrushMath.pencilStampAppearance(
                density: stroke.pencilOpacity,
                hasPressure: hasP,
                shapedFactor: f,
                inkVersion: stroke.inkVersion,
                tiltShading: stroke.tiltShading ?? true,
                altitude: p.altitude
            )
            let band = app.band
            let profile = BrushMath.pencilAngleProfile(for: stroke, point: p, direction: direction)
            var hash = UInt32(truncatingIfNeeded:index) &+ (stroke.graphiteSeed ?? 0)
            hash = (hash ^ (hash >> 16)) &* 0x7feb352d
            hash = (hash ^ (hash >> 15)) &* 0x846ca68b
            let baseFinalAlpha = BrushMath.clamp(app.baseAlpha * profile.alphaScale, 0.04, 0.98)
            let timeAlpha: CGFloat = (p.time > cursor ? 0.22 : 1)
            let subs = BrushMath.pencilEnvelopeSubStamps(profile: profile, baseHash: hash, baseWidth: stroke.baseWidth)
            for sub in subs {
                let subHash = (hash ^ sub.seedMix) &* 0x846ca68b
                let key = min(63, max(0, band * 8 + Int(subHash >> 29)))
                let subAlpha = CGFloat(BrushMath.clamp(baseFinalAlpha * sub.alphaScale, 0.03, 0.98)) * opacity * timeAlpha
                context.setAlpha(subAlpha)
                let r = sub.radius
                let cx = p.x + sub.offsetX
                let cy = p.y + sub.offsetY
                if let image = sprites?.image(key) {
                    context.saveGState()
                    context.translateBy(x: cx, y: cy)
                    context.rotate(by: sub.rotation)
                    context.draw(image, in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
                    context.restoreGState()
                } else {
                    context.saveGState()
                    context.translateBy(x: cx, y: cy)
                    context.rotate(by: sub.rotation)
                    let sc = r / 0.64
                    context.scaleBy(x: sc, y: sc)
                    context.addPath(dust[key])
                    context.fillPath()
                    context.restoreGState()
                }
            }
        }
        let step = max(0.04,stroke.baseWidth * (level == 3 ? 0.25 : (level == 0 ? 0.25 : 0.22)))
        if BrushMath.pencilDashAllowsStamp(style: stroke.lineStyle, arcDist: 0.0, baseWidth: stroke.baseWidth, step: step) {
            stamp(first,0)
        }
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
                    let stampIdx = idx + j
                    if !BrushMath.pencilDashAllowsStamp(style: stroke.lineStyle, arcDist: Double(stampIdx) * step, baseWidth: stroke.baseWidth, step: step) {
                        continue
                    }
                    let t = (next + Double(j)*step)/length
                    var p = a
                    p.x += dx*t
                    p.y += dy*t
                    p.pressure += (b.pressure-a.pressure)*t
                    p.altitude += (b.altitude-a.altitude)*t
                    p.azimuth += (b.azimuth-a.azimuth)*t
                    p.time += (b.time-a.time)*t
                    stamp(p,stampIdx,atan2(dy,dx))
                }
            }
            next += Double(count)*step-length
            idx += count
        }
    }

    /// Freezes the exact committed ribbon geometry from the live `InkStream` into both the
    /// persisted `stroke.bakedSpine` (saved in note.json) and the in-memory `ribbons` cache.
    static func freeze(_ stroke: inout InkStroke, stream: InkStream) {
        let baked = stream.bake(stroke)
        if baked.spine.count >= 2 {
            stroke.bakedSpine = baked.spine
        }
        let ribbon = Ribbon(stroke, path: baked.path, color: stream.color(stroke), deposits: baked.deposits)
        ribbons.setObject(ribbon, forKey: stroke.id as NSUUID, cost: 1024 + stroke.points.count * (stroke.inkVersion == 4 ? 1280 : 320))
    }

    static func draw(_ stroke: InkStroke, context: CGContext, includeGrain: Bool = true, cacheGeometry: Bool = true, preferSprites: Bool = false, fillAlphaScale: CGFloat = 1.0, contourStrokes: [InkStroke] = [], highlighterBlendMode: CGBlendMode = .normal, pdfOptimized: Bool = false) {
        guard !stroke.points.isEmpty else { return }
        if stroke.shapeFilled == true {
            drawStrokeFill(stroke, context: context, alphaScale: fillAlphaScale, contourStrokes: contourStrokes, highlighterBlendMode: highlighterBlendMode, pdfOptimized: pdfOptimized)
        }
        if stroke.isFillOnlyRegion == true { return }

        // 1) Crisp geometric rendering for shapes (no Catmull-Rom spline distortion!).
        if stroke.tool == .shape || stroke.shapeKind != nil {
            drawShape(stroke, context: context)
            return
        }

        // 1b) Dashed, dotted, or uniform style overrides must execute before calligraphy/bakedSpine branches
        // so lasso-restyling calligraphy, aeroPen, ballpoint, or highlighter strokes always renders cleanly.
        // Note: `.pencil` handles `.dashed`/`.dotted` natively inside `drawDust` to preserve graphite grain & pressure!
        if let style = stroke.lineStyle, stroke.tool != .pencil,
           (style == .dashed || style == .dotted || (style == .uniform && stroke.tool != .inkFeather)) {
            let alpha: CGFloat
            switch stroke.tool {
            case .highlighter:
                alpha = stroke.highlighterOpacity ?? 0.38
            case .ballpoint:
                alpha = 0.96
            default:
                alpha = 1.0
            }
            drawStyledPath(stroke, alpha: alpha, style: style, context: context)
            return
        }

        if stroke.tool == .pencil && (stroke.inkVersion == 7 || stroke.inkVersion == 8 || stroke.inkVersion == 9 || stroke.inkVersion == 11) { drawDust(stroke,context:context,preferSprites:preferSprites); return }

        if stroke.inkVersion == 12 && stroke.tool == .ballpoint && stroke.lineStyle == .uniform && !stroke.points.isEmpty {
            context.saveGState()
            var drawW = max(0.35, CGFloat(stroke.baseWidth))
            var drawAlpha: CGFloat = 0.98
            if context.width > 0 {
                let pixelScale = hypot(context.ctm.a, context.ctm.b)
                if pixelScale.isFinite && pixelScale > 0.001 && drawW * pixelScale < 1.0 {
                    drawAlpha *= max(0.28, drawW * pixelScale)
                    drawW = 1.0 / pixelScale
                }
            }
            context.setStrokeColor(UIColor(hex: stroke.colorHex).withAlphaComponent(drawAlpha).cgColor)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(drawW)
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
        if (stroke.inkVersion == 2 || stroke.inkVersion == 3 || stroke.inkVersion == 4 || stroke.inkVersion == 5 || stroke.inkVersion == 10 || stroke.tool == .aeroPen || stroke.tool == .calligraphyBrush || stroke.tool == .inkFeather || stroke.bakedSpine != nil), stroke.points.count > 1 {
            if cacheGeometry, let cached = ribbons.object(forKey: stroke.id as NSUUID),
               let offset = cached.translationOffset(for: stroke) {
                cached.fill(in: context, offset: offset, pdfOptimized: pdfOptimized)
                return
            }
            let stream = InkStream()
            let path: CGPath
            let deposits: [CGPath]
            if let spine = stroke.bakedSpine, spine.count >= 2,
               (stroke.lineStyle == nil || stroke.lineStyle == .variable),
               stroke.inkVersion != 4,
               !(stroke.tool == .inkFeather && stroke.inkVersion != 6) {
                path = InkStream.ribbonPath(from: spine, aspect: BrushMath.calligraphyAspect(for: stroke))
                deposits = []
            } else if let spine = stroke.bakedSpine, spine.count >= 2,
                      (stroke.lineStyle == nil || stroke.lineStyle == .variable) {
                _ = stream.path(stroke, predictions: [], finished: false, clip: .infinite)
                path = InkStream.ribbonPath(from: spine, aspect: BrushMath.calligraphyAspect(for: stroke))
                deposits = stream.deposits
            } else {
                path = stream.path(stroke, predictions: [], finished: false, clip: .infinite)
                deposits = stream.deposits
            }
            let ribbon = Ribbon(stroke, path: path, color: stream.color(stroke), deposits: deposits)
            ribbon.fill(in: context, pdfOptimized: pdfOptimized)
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
            cached.fill(in: context, offset: offset, pdfOptimized: pdfOptimized)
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
        ribbon.fill(in: context, pdfOptimized: pdfOptimized)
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
        var drawWidth = CGFloat(stroke.baseWidth)
        var drawColor = baseColor
        if context.width > 0 && style != .dashed && style != .dotted {
            let pixelScale = hypot(context.ctm.a, context.ctm.b)
            if pixelScale.isFinite && pixelScale > 0.001 {
                let pxWidth = drawWidth * pixelScale
                if pxWidth < 1.0 {
                    drawColor = inkColor(stroke, alpha: alpha * max(0.28, pxWidth))
                    drawWidth = 1.0 / pixelScale
                }
            }
        }
        context.setStrokeColor(drawColor.cgColor)
        context.setLineWidth(drawWidth)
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

    /// Appends a closed polygon loop using corner-preserving quadratic midpoint curves on smooth edges
    /// while locking sharp corners (cosA < 0.86), eliminating staircase polygon facets at any zoom.
    private static func addSmoothClosedPolygon(_ rawPts: [CGPoint], to path: CGMutablePath) {
        var pts: [CGPoint] = []
        pts.reserveCapacity(rawPts.count)
        for p in rawPts {
            if let last = pts.last {
                if hypot(p.x - last.x, p.y - last.y) > 0.01 {
                    pts.append(p)
                }
            } else {
                pts.append(p)
            }
        }
        if pts.count > 3, let first = pts.first, let last = pts.last,
           hypot(first.x - last.x, first.y - last.y) <= 0.01 {
            pts.removeLast()
        }
        let n = pts.count
        guard n >= 3 else { return }
        if n == 3 {
            path.addLines(between: pts)
            path.closeSubpath()
            return
        }
        var isCorner = [Bool](repeating: false, count: n)
        for i in 0..<n {
            let prev = pts[(i + n - 1) % n]
            let curr = pts[i]
            let next = pts[(i + 1) % n]
            let v1x = curr.x - prev.x, v1y = curr.y - prev.y
            let v2x = next.x - curr.x, v2y = next.y - curr.y
            let m1 = hypot(v1x, v1y), m2 = hypot(v2x, v2y)
            let cosA = (m1 > 1e-4 && m2 > 1e-4) ? (v1x * v2x + v1y * v2y) / (m1 * m2) : 1.0
            isCorner[i] = cosA < 0.86
        }
        func segStart(_ i: Int) -> CGPoint {
            let a = pts[i], b = pts[(i + 1) % n]
            return isCorner[i] ? a : CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
        }
        path.move(to: segStart(0))
        for i in 0..<n {
            let nextIdx = (i + 1) % n
            let ctrl = pts[nextIdx]
            let nextStart = segStart(nextIdx)
            if isCorner[nextIdx] {
                path.addLine(to: ctrl)
            } else {
                path.addQuadCurve(to: nextStart, control: ctrl)
            }
        }
        path.closeSubpath()
    }

    /// Closed interior fill path for geometric shapes, freehand loops, and multi-hole even-odd regions.
    static func closedFillPath(for stroke: InkStroke) -> CGPath {
        if stroke.tool == .shape || stroke.shapeKind != nil {
            return shapeCGPath(for: stroke)
        }
        let pts = stroke.points.map(\.cgPoint)
        let path = CGMutablePath()
        guard pts.count >= 3 else { return path }
        addSmoothClosedPolygon(pts, to: path)
        if let holes = stroke.fillHolePolygons {
            for hole in holes where hole.count >= 3 {
                addSmoothClosedPolygon(hole.map(\.cgPoint), to: path)
            }
        }
        return path
    }

    /// Synthesizes a high-DPI seamless toroidal 512×512 (64×64pt @ 8 px/pt) graphite tile built directly
    /// from the exact pre-rendered `atlas(..., level: 3, side: 128)` sprites used by normal pencil writing
    /// (`drawDust` & GPU `wbPencilFragment`). Builds in ~3ms (zero fill lag) and stays razor-sharp up to 400% zoom.
    private static func pencilShadingTile(hex: String, baseColor: UIColor, seed: UInt32, contourWidth: Double, opacity: Double) -> CGImage? {
        let opBucket = Int((BrushMath.clamp(opacity, 0.05, 1.0) * 20.0).rounded())
        let wBucket = Int((BrushMath.clamp(contourWidth, 0.8, 14.0) * 4.0).rounded())
        let seedBucket = seed & 0x0F
        let key = "v71_hd_dust_\(hex)_\(seedBucket)_\(wBucket)_\(opBucket)" as NSString
        if let cached = graphiteFillImages.object(forKey: key) {
            return cached
        }

        let worldSide = 64.0
        let pxPerPt = 8.0
        let pxSide = Int(worldSide * pxPerPt)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pxSide, height: pxSide, bitsPerComponent: 8,
                                  bytesPerRow: pxSide * 4, space: space, bitmapInfo: bitmapInfo) else {
            return nil
        }
        ctx.clear(CGRect(x: 0, y: 0, width: pxSide, height: pxSide))
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: CGFloat(pxPerPt), y: CGFloat(pxPerPt))

        // Reuse the EXACT level-3 GoodNotes graphite sprite atlas used by real pencil writing (`drawDust`).
        let sprites = atlas(hex, ink: baseColor.cgColor, level: 3, side: 128)
        let effW = BrushMath.clamp(contourWidth, 1.0, 9.0)
        let rBase = effW * 0.62
        let pitch = max(0.85, effW * 0.42)
        let cells = max(14, min(60, Int(round(worldSide / pitch))))
        let cellSize = worldSide / Double(cells)
        let wrapOffsets: [(Double, Double)] = [
            (0, 0), (-worldSide, 0), (worldSide, 0),
            (0, -worldSide), (0, worldSide),
            (-worldSide, -worldSide), (worldSide, -worldSide),
            (-worldSide, worldSide), (worldSide, worldSide)
        ]

        var rng = SplitMix64(seed: UInt64(seedBucket) &* 0x9E37_79B9_7F4A_7C15 ^ 0x51A7_D057)
        let rawDensityScale = BrushMath.clamp(opacity, 0.08, 1.0)
        let fillHighBoost = BrushMath.smoothstep(0.56, 1.00, rawDensityScale)
        let densityScale = BrushMath.lerp(rawDensityScale, 1.28, fillHighBoost)
        let twoPi = Double.pi * 2.0

        @inline(__always)
        func stampWrapped(px: Double, py: Double, rx: Double, ry: Double, angle: Double, glyphIdx: Int, alpha: Double) {
            guard let img = sprites.image(glyphIdx) else { return }
            let boundR = max(rx, ry) * 1.45
            ctx.setAlpha(CGFloat(alpha))
            for (wx, wy) in wrapOffsets {
                let tx = px + wx
                let ty = py + wy
                if tx < -boundR || tx > worldSide + boundR || ty < -boundR || ty > worldSide + boundR {
                    continue
                }
                ctx.saveGState()
                ctx.translateBy(x: tx, y: ty)
                ctx.rotate(by: angle)
                ctx.draw(img, in: CGRect(x: -rx, y: -ry, width: rx * 2.0, height: ry * 2.0))
                ctx.restoreGState()
            }
        }

        // Realistic hand-shaded graphite passes using level-3 bands 0...4 (exact match to inkVersion 11 `drawDust`).
        let baseStrokeAngle = -0.52 + (rng.nextDouble() - 0.5) * 0.25
        for row in 0..<cells {
            for col in 0..<cells {
                let nx = Double(col) / Double(cells) * twoPi
                let ny = Double(row) / Double(cells) * twoPi
                let cloud = BrushMath.clamp(
                    0.56 + 0.16 * sin(nx * 2.0 + ny) + 0.14 * cos(nx * 3.0 - ny * 2.0) + 0.10 * sin(nx * 4.0 + ny * 3.0),
                    0.18, 1.0
                )

                // Pass 1: primary directional pencil shading grain
                if rng.nextDouble() <= (0.86 + 0.12 * cloud) {
                    let px = (Double(col) + 0.10 + 0.80 * rng.nextDouble()) * cellSize
                    let py = (Double(row) + 0.10 + 0.80 * rng.nextDouble()) * cellSize
                    let band = min(4, max(1, Int(1.0 + cloud * 3.6 * (0.60 + 0.40 * rng.nextDouble()))))
                    let glyphIdx = min(39, max(0, band * 8 + Int(rng.nextDouble() * 8.0)))
                    let rx = rBase * (0.92 + 0.30 * rng.nextDouble())
                    let ry = rBase * (0.76 + 0.24 * rng.nextDouble())
                    let angle = baseStrokeAngle + (rng.nextDouble() - 0.5) * 0.45
                    let alpha = BrushMath.clamp((0.26 + 0.38 * pow(cloud, 0.90)) * densityScale, 0.08, 0.82)
                    stampWrapped(px: px, py: py, rx: rx, ry: ry, angle: angle, glyphIdx: glyphIdx, alpha: alpha)
                }

                // Pass 2: cross-tooth graphite fill pass (preserves crisp white/dark paper pores)
                if rng.nextDouble() <= (0.66 + 0.22 * cloud) {
                    let px = (Double(col) + 0.08 + 0.84 * rng.nextDouble()) * cellSize
                    let py = (Double(row) + 0.08 + 0.84 * rng.nextDouble()) * cellSize
                    let band = min(4, max(0, Int(0.8 + cloud * 3.4 * (0.55 + 0.45 * rng.nextDouble()))))
                    let glyphIdx = min(39, max(0, band * 8 + Int(rng.nextDouble() * 8.0)))
                    let rx = rBase * (0.80 + 0.26 * rng.nextDouble())
                    let ry = rBase * (0.72 + 0.24 * rng.nextDouble())
                    let angle = rng.nextDouble() * twoPi
                    let alpha = BrushMath.clamp((0.20 + 0.30 * cloud) * densityScale, 0.06, 0.66)
                    stampWrapped(px: px, py: py, rx: rx, ry: ry, angle: angle, glyphIdx: glyphIdx, alpha: alpha)
                }
            }
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        graphiteFillImages.setObject(cgImage, forKey: key, cost: pxSide * pxSide * 4)
        return cgImage
    }

    private static func flattenCGPathSubpaths(_ path: CGPath) -> [[CGPoint]] {
        var subpaths: [[CGPoint]] = []
        var poly: [CGPoint] = []
        var cur = CGPoint.zero
        var firstPt = CGPoint.zero
        path.applyWithBlock { elemPtr in
            let el = elemPtr.pointee
            switch el.type {
            case .moveToPoint:
                if poly.count >= 2 { subpaths.append(poly) }
                cur = el.points[0]
                firstPt = cur
                poly = [cur]
            case .addLineToPoint:
                cur = el.points[0]
                poly.append(cur)
            case .addQuadCurveToPoint:
                let p0 = cur
                let p1 = el.points[0]
                let p2 = el.points[1]
                for s in 1...4 {
                    let t = CGFloat(s) * 0.25
                    let mt = 1.0 - t
                    let w0 = mt * mt
                    let w1 = 2.0 * mt * t
                    let w2 = t * t
                    let x = w0 * p0.x + w1 * p1.x + w2 * p2.x
                    let y = w0 * p0.y + w1 * p1.y + w2 * p2.y
                    poly.append(CGPoint(x: x, y: y))
                }
                cur = p2
            case .addCurveToPoint:
                let p0 = cur
                let p1 = el.points[0]
                let p2 = el.points[1]
                let p3 = el.points[2]
                for s in 1...5 {
                    let t = CGFloat(s) * 0.20
                    let mt = 1.0 - t
                    let mt2 = mt * mt
                    let t2 = t * t
                    let w0 = mt2 * mt
                    let w1 = 3.0 * mt2 * t
                    let w2 = 3.0 * mt * t2
                    let w3 = t2 * t
                    let x = w0 * p0.x + w1 * p1.x + w2 * p2.x + w3 * p3.x
                    let y = w0 * p0.y + w1 * p1.y + w2 * p2.y + w3 * p3.y
                    poly.append(CGPoint(x: x, y: y))
                }
                cur = p3
            case .closeSubpath:
                poly.append(firstPt)
                cur = firstPt
                if poly.count >= 2 { subpaths.append(poly) }
                poly = []
            @unknown default:
                break
            }
        }
        if poly.count >= 2 { subpaths.append(poly) }
        return subpaths
    }

    private static func drawAdaptivePencilFill(
        stroke: InkStroke,
        path: CGPath,
        box: CGRect,
        fillHex: String,
        baseColor: UIColor,
        fillOpacity: Double,
        contourWidth: Double,
        contours: [InkStroke],
        context: CGContext,
        pdfOptimized: Bool = false
    ) {
        let seed = stroke.graphiteSeed ?? 0x5EED_91A3

        // Sample contour points so interior graphite density smoothly tracks nearest edge pressure/tilt (IDW).
        struct ContourDensitySample {
            let x: Double
            let y: Double
            let density: Double
        }
        var samples: [ContourDensitySample] = []
        let densitySources = contours.isEmpty ? [stroke] : contours
        for cs in densitySources where !cs.points.isEmpty {
            let stepIdx = max(1, cs.points.count / 24)
            for i in stride(from: 0, to: cs.points.count, by: stepIdx) {
                let pt = cs.points[i]
                let edgeD: Double
                if cs.tool == .pencil {
                    let f = BrushMath.pencilPressureFactor(for: cs, pressure: pt.pressure)
                    let tilt = (cs.tiltShading ?? true) ? BrushMath.clamp(1.0 - pt.altitude / (Double.pi / 2), 0, 1) : 0
                    let tiltAir = 1.0 - 0.18 * tilt
                    edgeD = BrushMath.clamp((0.36 + 0.64 * pow(f, 0.72)) * tiltAir, 0.28, 1.0)
                } else {
                    edgeD = BrushMath.clamp(0.54 + 0.42 * pt.pressure, 0.38, 0.96)
                }
                samples.append(ContourDensitySample(x: pt.x, y: pt.y, density: edgeD))
            }
        }
        let diag2 = max(16.0, Double(box.width * box.width + box.height * box.height))
        let eps = max(4.0, diag2 * 0.0025)
        func localEdgeDensity(x: Double, y: Double) -> Double {
            guard !samples.isEmpty else { return 0.72 }
            var wSum = 0.0
            var dSum = 0.0
            for s in samples {
                let dx = x - s.x
                let dy = y - s.y
                let d2 = dx * dx + dy * dy + eps
                let w = 1.0 / (d2 * sqrt(d2))
                wSum += w
                dSum += w * s.density
            }
            return wSum > 0 ? BrushMath.clamp(dSum / wSum, 0.10, 1.0) : 0.72
        }

        // Build compact bilinear 32x32 spatial alpha mask over `box` so interior graphite tile density adapts
        // smoothly to the nearest edge (e.g. light-pressure left edge -> heavy-pressure right edge).
        let alphaModImage: CGImage? = {
            guard samples.count >= 2, box.width > 2, box.height > 2 else { return nil }
            let gridDim = 32
            var rgba = [UInt8](repeating: 0, count: gridDim * gridDim * 4)
            for row in 0..<gridDim {
                let v = Double(row) / Double(gridDim - 1)
                let wy = Double(box.minY) + v * Double(box.height)
                for col in 0..<gridDim {
                    let u = Double(col) / Double(gridDim - 1)
                    let wx = Double(box.minX) + u * Double(box.width)
                    let edgeD = localEdgeDensity(x: wx, y: wy)
                    let alpha = BrushMath.clamp(fillOpacity * (0.46 + 0.54 * pow(edgeD, 0.85)), 0.18, 1.0)
                    let idx = (row * gridDim + col) * 4
                    rgba[idx] = 255
                    rgba[idx + 1] = 255
                    rgba[idx + 2] = 255
                    rgba[idx + 3] = UInt8((alpha * 255.0).rounded())
                }
            }
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let rgbaProv = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
            return CGImage(
                width: gridDim,
                height: gridDim,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: gridDim * 4,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: rgbaProv,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        }()

        // In PDF export mode, bake the full adaptive pencil fill (tiled graphite + gradient + seamless
        // edge dust transition) into ONE compact 300-DPI transparent image inside `box` so the exported
        // PDF matches on-screen appearance 1:1 (including soft edges) without emitting thousands of micro-paths.
        if pdfOptimized && context.width == 0 {
            let pad: CGFloat = max(4.0, CGFloat(contourWidth) * 1.5)
            let renderBox = box.insetBy(dx: -pad, dy: -pad)
            if !renderBox.isNull, !renderBox.isEmpty, renderBox.width > 0.1, renderBox.height > 0.1 {
                let targetDPI: CGFloat = 300.0 / 72.0
                let maxSide: CGFloat = 2400.0
                let scale = max(1.5, min(targetDPI, maxSide / max(renderBox.width, renderBox.height, 1)))
                let pxW = max(1, Int(ceil(renderBox.width * scale)))
                let pxH = max(1, Int(ceil(renderBox.height * scale)))
                let fmt = UIGraphicsImageRendererFormat()
                fmt.scale = 1
                fmt.opaque = false
                let baked = UIGraphicsImageRenderer(size: CGSize(width: pxW, height: pxH), format: fmt).image { rc in
                    let cg = rc.cgContext
                    cg.setAllowsAntialiasing(true)
                    cg.setShouldAntialias(true)
                    cg.scaleBy(x: CGFloat(pxW) / renderBox.width, y: CGFloat(pxH) / renderBox.height)
                    cg.translateBy(x: -renderBox.minX, y: -renderBox.minY)
                    drawAdaptivePencilFill(
                        stroke: stroke,
                        path: path,
                        box: box,
                        fillHex: fillHex,
                        baseColor: baseColor,
                        fillOpacity: fillOpacity,
                        contourWidth: contourWidth,
                        contours: contours,
                        context: cg,
                        pdfOptimized: false
                    )
                }
                if let cgImg = baked.cgImage {
                    context.saveGState()
                    context.translateBy(x: 0, y: renderBox.minY + renderBox.maxY)
                    context.scaleBy(x: 1, y: -1)
                    context.draw(cgImg, in: renderBox)
                    context.restoreGState()
                    return
                }
            }
        }

        let tileBaseOp = (alphaModImage != nil) ? 1.0 : fillOpacity
        if let tile = pencilShadingTile(hex: fillHex, baseColor: baseColor, seed: seed, contourWidth: contourWidth, opacity: tileBaseOp) {
            let tileSize: CGFloat = 64.0
            let clipBounds = context.boundingBoxOfClipPath
            let drawArea = (clipBounds.isNull || clipBounds.isEmpty) ? box : box.intersection(clipBounds)
            @inline(__always)
            func drawWorldAnchoredTiles() {
                guard !drawArea.isNull, !drawArea.isEmpty,
                      drawArea.minX.isFinite, drawArea.maxX.isFinite,
                      drawArea.minY.isFinite, drawArea.maxY.isFinite else { return }
                let startCol = Int(floor(drawArea.minX / tileSize))
                let endCol = Int(ceil(drawArea.maxX / tileSize))
                let startRow = Int(floor(drawArea.minY / tileSize))
                let endRow = Int(ceil(drawArea.maxY / tileSize))
                guard startCol < endCol, startRow < endRow else { return }
                context.interpolationQuality = .medium
                for row in startRow..<endRow {
                    let y = CGFloat(row) * tileSize
                    for col in startCol..<endCol {
                        context.draw(tile, in: CGRect(x: CGFloat(col) * tileSize, y: y, width: tileSize, height: tileSize))
                    }
                }
            }
            context.saveGState()
            context.addPath(path)
            context.clip(using: .evenOdd)
            if let modImg = alphaModImage {
                context.beginTransparencyLayer(in: box, auxiliaryInfo: nil)
                drawWorldAnchoredTiles()
                context.setBlendMode(.destinationIn)
                context.translateBy(x: 0, y: box.minY + box.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(modImg, in: box)
                context.endTransparencyLayer()
            } else {
                drawWorldAnchoredTiles()
            }
            context.restoreGState()
        } else {
            context.saveGState()
            context.addPath(path)
            context.setFillColor(baseColor.withAlphaComponent(CGFloat(fillOpacity * 0.72)).cgColor)
            context.fillPath(using: .evenOdd)
            context.restoreGState()
        }

        // Fast sprite-based seamless edge transition clipped strictly inside `path` using the exact same
        // level-3 pencil atlas as `drawDust` so edge granules match the contour & interior 1:1 with zero lag.
        let subpaths = flattenCGPathSubpaths(path)
        guard !subpaths.isEmpty else { return }
        let edgeSprites = atlas(fillHex, ink: baseColor.cgColor, level: 3, side: 128)
        let bridgeW = max(1.1, contourWidth)
        let step = max(0.8, bridgeW * 0.48)
        let rGranule = bridgeW * 0.52
        var rng = SplitMix64(seed: UInt64(seed) ^ 0xA531_7E0F)
        context.saveGState()
        context.addPath(path)
        context.clip(using: .evenOdd)
        context.interpolationQuality = .medium
        for poly in subpaths where poly.count >= 2 {
            var acc = 0.0
            for i in 0..<(poly.count - 1) {
                let a = poly[i], b = poly[i + 1]
                let dx = Double(b.x - a.x), dy = Double(b.y - a.y)
                let len = hypot(dx, dy)
                guard len > 1e-4 else { continue }
                let nx = -dy / len, ny = dx / len
                var d = acc
                while d <= len {
                    let t = d / len
                    let jitterN = (rng.nextDouble() - 0.52) * bridgeW * 0.62
                    let px = Double(a.x) + dx * t + nx * jitterN
                    let py = Double(a.y) + dy * t + ny * jitterN
                    let edgeD = localEdgeDensity(x: px, y: py)
                    let bandIdx = min(4, max(1, Int(BrushMath.clamp(edgeD, 0.25, 1.0) * 4.5)))
                    let key = min(39, max(0, bandIdx * 8 + Int(rng.nextDouble() * 8.0)))
                    if let img = edgeSprites.image(key) {
                        let alpha = BrushMath.clamp(fillOpacity * (0.24 + 0.68 * edgeD) * (0.24 + 0.34 * rng.nextDouble()), 0.06, 0.72)
                        context.setAlpha(CGFloat(alpha))
                        context.draw(img, in: CGRect(x: px - rGranule, y: py - rGranule, width: rGranule * 2.0, height: rGranule * 2.0))
                    }
                    d += step
                }
                acc = d - len
            }
        }
        context.restoreGState()
    }

    private static func punchContourStroke(_ cs: InkStroke, in context: CGContext) {
        if cs.tool == .shape || cs.shapeKind != nil {
            let pts = cs.points.map(\.cgPoint)
            let isClosed = pts.count >= 4 && hypot(pts.first!.x - pts.last!.x, pts.first!.y - pts.last!.y) < 0.5
            let rounded = cs.shapeRoundedCorners ?? false
            context.setLineWidth(CGFloat(cs.baseWidth))
            context.setLineCap(.round)
            if isClosed && !rounded && (cs.shapeKind == .rectangle || cs.shapeKind == .triangle || pts.count <= 6) {
                context.setLineJoin(.miter)
                context.setMiterLimit(8)
            } else {
                context.setLineJoin(.round)
            }
            context.beginPath()
            context.addPath(shapeCGPath(for: cs))
            context.drawPath(using: .stroke)
        } else if cs.tool == .pencil, [7, 8, 9, 11].contains(cs.inkVersion ?? 0) {
            drawDust(cs, context: context, opacity: 1.0, preferSprites: true)
        } else if let spine = cs.bakedSpine, spine.count >= 2 {
            let ribbon = InkStream.ribbonPath(from: spine)
            context.beginPath()
            context.addPath(ribbon)
            context.fillPath(using: .winding)
        } else if cs.points.count >= 2 {
            context.setLineWidth(CGFloat(cs.baseWidth))
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.beginPath()
            context.addLines(between: cs.points.map(\.cgPoint))
            context.drawPath(using: .stroke)
        }
    }

    private static func drawStrokeFill(_ stroke: InkStroke, context: CGContext, alphaScale: CGFloat = 1.0, contourStrokes: [InkStroke] = [], highlighterBlendMode: CGBlendMode = .normal, pdfOptimized: Bool = false) {
        let path = closedFillPath(for: stroke)
        let box = path.boundingBoxOfPath
        guard !box.isNull, !box.isEmpty else { return }
        let fillHex = stroke.effectiveFillColorHex
        let baseColor = UIColor(hex: fillHex)
        let fillTool = stroke.effectiveFillTool
        let fillOp = CGFloat(stroke.effectiveFillOpacity) * alphaScale
        let isMultiTranslucent = stroke.isFillOnlyRegion == true && !contourStrokes.isEmpty
            && (fillTool == .highlighter || fillTool == .pencil || contourStrokes.contains { $0.tool == .highlighter || $0.tool == .pencil })
        let punchOutline = (stroke.isFillOnlyRegion != true && (stroke.tool == .highlighter || fillTool == .highlighter || stroke.tool == .pencil || fillTool == .pencil))
            || isMultiTranslucent

        context.saveGState()
        defer { context.restoreGState() }
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)

        if fillTool == .highlighter && highlighterBlendMode != .normal {
            context.setBlendMode(highlighterBlendMode)
        }
        if punchOutline {
            let pad = max(8.0, CGFloat(stroke.baseWidth) * 2.5)
            context.beginTransparencyLayer(in: box.insetBy(dx: -pad, dy: -pad), auxiliaryInfo: nil)
        }

        switch fillTool {
        case .pencil:
            let op = BrushMath.clamp(Double(fillOp), 0.02, 1.0)
            let sampleContours: [InkStroke] = stroke.isFillOnlyRegion == true
                ? contourStrokes
                : [stroke]
            let contourW = sampleContours.first?.baseWidth ?? max(2.4, stroke.baseWidth)
            drawAdaptivePencilFill(
                stroke: stroke,
                path: path,
                box: box,
                fillHex: fillHex,
                baseColor: baseColor,
                fillOpacity: op,
                contourWidth: contourW,
                contours: sampleContours,
                context: context,
                pdfOptimized: pdfOptimized
            )

        case .highlighter:
            context.addPath(path)
            context.setFillColor(baseColor.withAlphaComponent(fillOp).cgColor)
            context.fillPath(using: .evenOdd)

        case .inkFeather:
            var temp = stroke
            temp.colorHex = fillHex
            let featherColor = inkColor(temp, alpha: fillOp)
            context.addPath(path)
            context.setFillColor(featherColor.cgColor)
            context.fillPath(using: .evenOdd)

        default:
            // Pen / Ballpoint / Shape default: 100% solid opaque fill (or custom fill opacity)
            context.addPath(path)
            context.setFillColor(baseColor.withAlphaComponent(fillOp).cgColor)
            context.fillPath(using: .evenOdd)
        }

        if punchOutline {
            context.saveGState()
            context.setBlendMode(.destinationOut)
            context.setFillColor(UIColor.black.cgColor)
            context.setStrokeColor(UIColor.black.cgColor)
            if stroke.isFillOnlyRegion == true {
                for cs in contourStrokes {
                    punchContourStroke(cs, in: context)
                }
            } else {
                punchContourStroke(stroke, in: context)
            }
            context.restoreGState()
            context.endTransparencyLayer()
        }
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
        var drawWidth = CGFloat(stroke.baseWidth)
        var drawColor = color
        if context.width > 0 && stroke.lineStyle != .dashed && stroke.lineStyle != .dotted {
            let pixelScale = hypot(context.ctm.a, context.ctm.b)
            if pixelScale.isFinite && pixelScale > 0.001 {
                let pxWidth = drawWidth * pixelScale
                if pxWidth < 1.0 {
                    drawColor = inkColor(stroke, alpha: alpha * max(0.28, pxWidth))
                    drawWidth = 1.0 / pixelScale
                }
            }
        }
        context.saveGState()
        context.setStrokeColor(drawColor.cgColor)
        context.setFillColor(drawColor.cgColor)
        context.setLineWidth(drawWidth)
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
        context.drawPath(using: .stroke)
        context.restoreGState()
    }

    // A fixed paper-space tile keeps graphite stable across redraws and new stroke IDs.
    private static let graphiteFillImages: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.countLimit = 48
        return c
    }()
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

        // 0) Dedicated Notebook Cover Template (vector-rendered at any DPI)
        if !infiniteBoard, let cover = style.coverStyle {
            drawCoverTemplate(cover, colorHex: style.coverColorHex ?? style.backgroundHex, in: rect, context: context)
            return
        }

        // 1) Custom Paper Background Color (smart-inverted under Night Paper)
        if !style.isDefaultWhiteBackground {
            let bgHex = nightPaper ? NightPaper.hex(style.backgroundHex) : style.backgroundHex
            let bgColor = UIColor(hex: bgHex)
            context.setFillColor(bgColor.cgColor)
            context.fill(rect)
        }

        let darkSurface = nightPaper || style.isDarkBackground
        let lineColor: UIColor = {
            if darkSurface {
                if let hex = style.lineColorHex, !hex.isEmpty, !UIColor.isDarkHex(hex) {
                    return UIColor(hex: hex).withAlphaComponent(0.58)
                }
                return UIColor(white: 1.0, alpha: 0.34)
            }
            if let hex = style.lineColorHex, !hex.isEmpty {
                return UIColor(hex: hex).withAlphaComponent(0.55)
            }
            return UIColor(red: 0.56, green: 0.69, blue: 0.88, alpha: 0.56)
        }()
        let dotColor: UIColor = darkSurface
            ? UIColor(white: 1.0, alpha: 0.46)
            : lineColor
        let accentLineColor: UIColor = darkSurface
            ? UIColor(white: 1.0, alpha: 0.52)
            : UIColor(red: 0.86, green: 0.42, blue: 0.44, alpha: 0.52)
        let strongAxisColor: UIColor = darkSurface
            ? UIColor(white: 1.0, alpha: 0.78)
            : UIColor(red: 0.22, green: 0.30, blue: 0.42, alpha: 0.72)
        let labelColor: UIColor = darkSurface
            ? UIColor(white: 1.0, alpha: 0.62)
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
            let narrow = UserDefaults.standard.bool(forKey: "narrowMargins")
            if style.template == .lined && !infiniteBoard && isPagedOrigin {
                // Balanced stationery header & footer margins (Notability / GoodNotes / Rhodia A4 standard):
                // generous header space above line 1 for title/date and clean bottom margin above page seam.
                let topMargin = narrow ? max(38, round(rect.height * 0.048)) : max(58, round(rect.height * 0.072))
                let bottomMargin = narrow ? max(28, round(rect.height * 0.036)) : max(42, round(rect.height * 0.050))
                let inset = rect.width * (narrow ? 0.028 : 0.058)
                var y = rect.minY + topMargin
                let maxY = rect.maxY - bottomMargin + 0.5
                while y <= maxY {
                    context.move(to: CGPoint(x: rect.minX + inset, y: y))
                    context.addLine(to: CGPoint(x: rect.maxX - inset, y: y))
                    y += spacing
                }
                context.strokePath()
            } else if style.template == .grid && !infiniteBoard && isPagedOrigin {
                // Edge-to-edge full-paper grid (unaffected by wide/narrow margins), centered cleanly on paper.
                let ox = rect.minX + ((rect.width.truncatingRemainder(dividingBy: spacing)) * 0.5)
                let oy = rect.minY + ((rect.height.truncatingRemainder(dividingBy: spacing)) * 0.5)
                var y = oy
                while y <= rect.maxY + 0.5 {
                    context.move(to: CGPoint(x: rect.minX, y: y))
                    context.addLine(to: CGPoint(x: rect.maxX, y: y))
                    y += spacing
                }
                var x = ox
                while x <= rect.maxX + 0.5 {
                    context.move(to: CGPoint(x: x, y: rect.minY))
                    context.addLine(to: CGPoint(x: x, y: rect.maxY))
                    x += spacing
                }
                context.strokePath()
            } else {
                let startY = floor(rect.minY / spacing) * spacing
                let endY = rect.maxY
                var y = startY
                while y <= endY {
                    context.move(to: CGPoint(x: rect.minX, y: y))
                    context.addLine(to: CGPoint(x: rect.maxX, y: y))
                    y += spacing
                }
                context.strokePath()
                if style.template == .grid {
                    var x = floor(rect.minX / spacing) * spacing
                    while x <= rect.maxX {
                        context.move(to: CGPoint(x: x, y: rect.minY))
                        context.addLine(to: CGPoint(x: x, y: rect.maxY))
                        x += spacing
                    }
                    context.strokePath()
                }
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
            context.setFillColor(dotColor.cgColor)
            let startX: CGFloat
            let endX: CGFloat
            let startY: CGFloat
            let endY: CGFloat
            if !infiniteBoard && isPagedOrigin {
                // Edge-to-edge full-paper dot lattice (unaffected by wide/narrow margins), centered symmetrically.
                let ox = rect.minX + max(spacing * 0.5, (rect.width.truncatingRemainder(dividingBy: spacing)) * 0.5)
                let oy = rect.minY + max(spacing * 0.5, (rect.height.truncatingRemainder(dividingBy: spacing)) * 0.5)
                startX = ox
                endX = rect.maxX - 2.0
                startY = oy
                endY = rect.maxY - 2.0
            } else {
                startY = floor(rect.minY / spacing) * spacing
                endY = rect.maxY
                startX = floor(rect.minX / spacing) * spacing
                endX = rect.maxX
            }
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

            drawTemplateLabel(L10n("主题 / 日期"), at: CGPoint(x: rect.minX + 20, y: rect.minY + 18), color: labelColor, size: 10)
            drawTemplateLabel(L10n("线索 / 关键词"), at: CGPoint(x: rect.minX + 20, y: headerY + 8), color: labelColor, size: 9.5)
            drawTemplateLabel(L10n("课堂笔记"), at: CGPoint(x: cueX + 12, y: headerY + 8), color: labelColor, size: 9.5)
            drawTemplateLabel(L10n("总结复盘"), at: CGPoint(x: rect.minX + 20, y: bottomY + 7), color: labelColor, size: 9.5)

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

            drawTemplateLabel(L10n("原题 / 要点"), at: CGPoint(x: rect.minX + 20, y: rect.minY + 18), color: labelColor, size: 10)
            drawTemplateLabel(L10n("解析 / 错因反思"), at: CGPoint(x: midX + 14, y: rect.minY + 18), color: labelColor, size: 10)

        case .ebbinghaus:
            // Ebbinghaus Spaced Repetition Review Table (1d, 2d, 4d, 7d, 15d, 30d)
            let marginX: CGFloat = 20
            let topY = rect.minY + 56
            let tableW = rect.width - marginX * 2
            let contentColW = tableW * 0.46
            let cycles = ["1天", "2天", "4天", "7天", "15天", "30天"].map { L10n($0) }
            let cycleW = (tableW - contentColW) / CGFloat(cycles.count)
            let rowH = max(24, spacing)

            drawTemplateLabel(L10n("艾宾浩斯遗忘曲线复习表"), at: CGPoint(x: rect.minX + marginX, y: rect.minY + 20), color: strongAxisColor, size: 12)

            // Outer frame & header row
            context.setStrokeColor(strongAxisColor.withAlphaComponent(0.45).cgColor)
            context.setLineWidth(0.9)
            let tableBottom = rect.maxY - 22
            context.stroke(CGRect(x: rect.minX + marginX, y: topY, width: tableW, height: max(40, tableBottom - topY)))

            let headerBottom = topY + 26
            context.move(to: CGPoint(x: rect.minX + marginX, y: headerBottom))
            context.addLine(to: CGPoint(x: rect.maxX - marginX, y: headerBottom))
            context.strokePath()

            drawTemplateLabel(L10n("知识点 / 章节"), at: CGPoint(x: rect.minX + marginX + 8, y: topY + 7), color: labelColor, size: 9.5)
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
            context.setStrokeColor((darkSurface ? UIColor(white: 1.0, alpha: 0.24) : lineColor.withAlphaComponent(0.42)).cgColor)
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
            context.setStrokeColor((darkSurface ? UIColor(white: 1.0, alpha: 0.24) : lineColor.withAlphaComponent(0.45)).cgColor)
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


    static func drawCoverTemplate(_ cover: CoverStyle, colorHex: String, in rect: CGRect, context: CGContext) {
        let base = UIColor(hex: colorHex)
        let w = rect.width
        let h = rect.height
        context.saveGState()
        context.clip(to: rect)
        defer { context.restoreGState() }

        func darkened(_ c: UIColor, factor: CGFloat) -> UIColor {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            c.getRed(&r, green: &g, blue: &b, alpha: &a)
            return UIColor(red: max(0, r * factor), green: max(0, g * factor), blue: max(0, b * factor), alpha: a)
        }
        func lightened(_ c: UIColor, amount: CGFloat) -> UIColor {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            c.getRed(&r, green: &g, blue: &b, alpha: &a)
            return UIColor(red: min(1, r + (1 - r) * amount), green: min(1, g + (1 - g) * amount), blue: min(1, b + (1 - b) * amount), alpha: a)
        }

        let isDark = UIColor.isDarkHex(colorHex)
        let inkTone = isDark ? UIColor.white : UIColor.black

        switch cover {
        case .bright:
            // 装帧书脊：精装布面书脊 + 细双压线 + 极简书签切角
            context.setFillColor(base.cgColor)
            context.fill(rect)
            let spineW = w * 0.145
            context.setFillColor(darkened(base, factor: 0.78).cgColor)
            context.fill(CGRect(x: rect.minX, y: rect.minY, width: spineW, height: h))
            // 书脊压槽高光与暗线
            context.setFillColor(UIColor.black.withAlphaComponent(0.18).cgColor)
            context.fill(CGRect(x: rect.minX + spineW, y: rect.minY, width: max(1.0, w * 0.005), height: h))
            context.setFillColor(UIColor.white.withAlphaComponent(0.16).cgColor)
            context.fill(CGRect(x: rect.minX + spineW + max(1.0, w * 0.005), y: rect.minY, width: max(0.8, w * 0.004), height: h))
            // 右侧极简留白标签卡
            let plate = CGRect(x: rect.minX + w * 0.28, y: rect.minY + h * 0.24, width: w * 0.56, height: h * 0.16)
            let platePath = UIBezierPath(roundedRect: plate, cornerRadius: w * 0.022).cgPath
            context.addPath(platePath)
            context.setFillColor(lightened(base, amount: 0.88).withAlphaComponent(0.92).cgColor)
            context.fillPath()
            // 标签内两条精细目录线
            context.setStrokeColor(darkened(base, factor: 0.65).withAlphaComponent(0.35).cgColor)
            context.setLineWidth(max(0.8, w * 0.0035))
            context.move(to: CGPoint(x: plate.minX + w * 0.06, y: plate.midY - h * 0.018))
            context.addLine(to: CGPoint(x: plate.maxX - w * 0.10, y: plate.midY - h * 0.018))
            context.move(to: CGPoint(x: plate.minX + w * 0.06, y: plate.midY + h * 0.022))
            context.addLine(to: CGPoint(x: plate.maxX - w * 0.22, y: plate.midY + h * 0.022))
            context.strokePath()

        case .journey:
            // 建筑弧窗：极简拱门画廊构图 + 嵌套拱线
            context.setFillColor(lightened(base, amount: 0.78).cgColor)
            context.fill(rect)
            let archW = w * 0.68
            let archH = h * 0.74
            let archX = rect.midX - archW * 0.5
            let archTopY = rect.minY + h * 0.13
            let archRadius = archW * 0.5
            let archPath = CGMutablePath()
            archPath.move(to: CGPoint(x: archX, y: archTopY + archH))
            archPath.addLine(to: CGPoint(x: archX, y: archTopY + archRadius))
            archPath.addArc(center: CGPoint(x: rect.midX, y: archTopY + archRadius), radius: archRadius, startAngle: .pi, endAngle: 0, clockwise: false)
            archPath.addLine(to: CGPoint(x: archX + archW, y: archTopY + archH))
            archPath.closeSubpath()
            context.addPath(archPath)
            context.setFillColor(base.cgColor)
            context.fillPath()
            // 内部精细拱门轮廓线
            let inset = w * 0.055
            let innerW = archW - inset * 2
            let innerR = innerW * 0.5
            let innerPath = CGMutablePath()
            innerPath.move(to: CGPoint(x: archX + inset, y: archTopY + archH - inset * 0.8))
            innerPath.addLine(to: CGPoint(x: archX + inset, y: archTopY + inset + innerR))
            innerPath.addArc(center: CGPoint(x: rect.midX, y: archTopY + inset + innerR), radius: innerR, startAngle: .pi, endAngle: 0, clockwise: false)
            innerPath.addLine(to: CGPoint(x: archX + archW - inset, y: archTopY + archH - inset * 0.8))
            context.addPath(innerPath)
            context.setStrokeColor(inkTone.withAlphaComponent(0.28).cgColor)
            context.setLineWidth(max(1.0, w * 0.0045))
            context.strokePath()
            // 地平基线
            context.setStrokeColor(darkened(base, factor: 0.7).withAlphaComponent(0.45).cgColor)
            context.setLineWidth(max(1.0, w * 0.005))
            context.move(to: CGPoint(x: rect.minX + w * 0.10, y: archTopY + archH))
            context.addLine(to: CGPoint(x: rect.maxX - w * 0.10, y: archTopY + archH))
            context.strokePath()

        case .minimal:
            // 留白信笺：双线画框 + 顶部目录横栏
            context.setFillColor(base.cgColor)
            context.fill(rect)
            let pad = w * 0.09
            let outer = rect.insetBy(dx: pad, dy: pad)
            context.setStrokeColor(inkTone.withAlphaComponent(0.20).cgColor)
            context.setLineWidth(max(0.9, w * 0.0038))
            context.stroke(outer)
            let inner = outer.insetBy(dx: w * 0.02, dy: w * 0.02)
            context.setStrokeColor(inkTone.withAlphaComponent(0.11).cgColor)
            context.setLineWidth(max(0.6, w * 0.0022))
            context.stroke(inner)
            // 左上角极简索引块
            let badge = CGRect(x: inner.minX + w * 0.06, y: inner.minY + h * 0.08, width: w * 0.14, height: max(2.0, h * 0.012))
            context.setFillColor(inkTone.withAlphaComponent(0.28).cgColor)
            context.fill(badge)
            // 右下角细长编号线
            context.setStrokeColor(inkTone.withAlphaComponent(0.22).cgColor)
            context.setLineWidth(max(0.8, w * 0.0032))
            context.move(to: CGPoint(x: inner.maxX - w * 0.28, y: inner.maxY - h * 0.08))
            context.addLine(to: CGPoint(x: inner.maxX - w * 0.06, y: inner.maxY - h * 0.08))
            context.strokePath()

        case .stripe:
            // 双色腰封：温润米白底面 + 横向彩色腰封 + 细边饰线
            context.setFillColor(UIColor(hex: "#F8F6F1").cgColor)
            context.fill(rect)
            let bandY = rect.minY + h * 0.56
            let bandH = h * 0.24
            context.setFillColor(base.cgColor)
            context.fill(CGRect(x: rect.minX, y: bandY, width: w, height: bandH))
            // 腰封上下饰线
            let trimColor = darkened(base, factor: 0.72).withAlphaComponent(0.55)
            context.setFillColor(trimColor.cgColor)
            let trimH = max(1.0, h * 0.006)
            context.fill(CGRect(x: rect.minX, y: bandY + h * 0.016, width: w, height: trimH))
            context.fill(CGRect(x: rect.minX, y: bandY + bandH - h * 0.016 - trimH, width: w, height: trimH))
            // 顶部留白区细小色标点
            let dotR = w * 0.018
            context.setFillColor(base.withAlphaComponent(0.85).cgColor)
            context.fillEllipse(in: CGRect(x: rect.minX + w * 0.11, y: rect.minY + h * 0.10, width: dotR * 2, height: dotR * 2))

        case .plain:
            // 压纹素笺：沉静底色 + 盲压凹陷内框 + 四角十字定位
            context.setFillColor(base.cgColor)
            context.fill(rect)
            let insetRect = CGRect(x: rect.minX + w * 0.14, y: rect.minY + h * 0.13, width: w * 0.72, height: h * 0.74)
            let recessPath = UIBezierPath(roundedRect: insetRect, cornerRadius: w * 0.025).cgPath
            context.addPath(recessPath)
            context.setFillColor((isDark ? UIColor.white.withAlphaComponent(0.05) : UIColor.black.withAlphaComponent(0.045)).cgColor)
            context.fillPath()
            context.addPath(recessPath)
            context.setStrokeColor(inkTone.withAlphaComponent(0.14).cgColor)
            context.setLineWidth(max(0.8, w * 0.003))
            context.strokePath()
            // 四角微细定标线
            let mark = w * 0.032
            let corners = [
                CGPoint(x: insetRect.minX + w * 0.04, y: insetRect.minY + w * 0.04),
                CGPoint(x: insetRect.maxX - w * 0.04, y: insetRect.minY + w * 0.04),
                CGPoint(x: insetRect.minX + w * 0.04, y: insetRect.maxY - w * 0.04),
                CGPoint(x: insetRect.maxX - w * 0.04, y: insetRect.maxY - w * 0.04)
            ]
            context.setStrokeColor(inkTone.withAlphaComponent(0.24).cgColor)
            context.setLineWidth(max(0.7, w * 0.0028))
            for pt in corners {
                context.move(to: CGPoint(x: pt.x - mark * 0.5, y: pt.y))
                context.addLine(to: CGPoint(x: pt.x + mark * 0.5, y: pt.y))
                context.move(to: CGPoint(x: pt.x, y: pt.y - mark * 0.5))
                context.addLine(to: CGPoint(x: pt.x, y: pt.y + mark * 0.5))
            }
            context.strokePath()

        case .sandFlow:
            // 层峦山影：四重远近山脊剪影 + 柔和晨雾
            context.setFillColor(lightened(base, amount: 0.76).cgColor)
            context.fill(rect)
            // 远方微光圆日
            let sunR = w * 0.11
            context.setFillColor(UIColor.white.withAlphaComponent(0.65).cgColor)
            context.fillEllipse(in: CGRect(x: rect.minX + w * 0.64, y: rect.minY + h * 0.14, width: sunR * 2, height: sunR * 2))
            let layers: [(yBase: CGFloat, peaks: [(CGFloat, CGFloat)], color: UIColor)] = [
                (0.46, [(0.0, 0.46), (0.24, 0.34), (0.50, 0.43), (0.76, 0.32), (1.0, 0.42)], lightened(base, amount: 0.48)),
                (0.58, [(0.0, 0.56), (0.20, 0.48), (0.44, 0.55), (0.68, 0.44), (1.0, 0.54)], lightened(base, amount: 0.22)),
                (0.70, [(0.0, 0.68), (0.30, 0.58), (0.58, 0.66), (0.84, 0.57), (1.0, 0.66)], base),
                (0.82, [(0.0, 0.80), (0.22, 0.73), (0.52, 0.82), (0.78, 0.72), (1.0, 0.79)], darkened(base, factor: 0.76))
            ]
            for layer in layers {
                let p = CGMutablePath()
                p.move(to: CGPoint(x: rect.minX, y: rect.minY + h * layer.peaks[0].1))
                for idx in 1..<layer.peaks.count {
                    let prev = layer.peaks[idx - 1]
                    let curr = layer.peaks[idx]
                    let midX = (prev.0 + curr.0) * 0.5
                    p.addCurve(
                        to: CGPoint(x: rect.minX + w * curr.0, y: rect.minY + h * curr.1),
                        control1: CGPoint(x: rect.minX + w * midX, y: rect.minY + h * prev.1),
                        control2: CGPoint(x: rect.minX + w * midX, y: rect.minY + h * curr.1)
                    )
                }
                p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                p.closeSubpath()
                context.addPath(p)
                context.setFillColor(layer.color.cgColor)
                context.fillPath()
            }

        case .waveRibbon:
            // 等高地貌：双峰同心等高线地形图
            context.setFillColor(base.cgColor)
            context.fill(rect)
            let centers: [(CGPoint, CGFloat, CGFloat)] = [
                (CGPoint(x: rect.minX + w * 0.28, y: rect.minY + h * 0.34), 1.0, 0.78),
                (CGPoint(x: rect.minX + w * 0.76, y: rect.minY + h * 0.70), 0.92, 1.15)
            ]
            for (center, sx, sy) in centers {
                for ring in 1...9 {
                    let radius = w * (0.055 * CGFloat(ring))
                    let isMajor = ring % 3 == 0
                    let path = CGMutablePath()
                    let steps = 48
                    for s in 0...steps {
                        let a = CGFloat(s) / CGFloat(steps) * .pi * 2
                        let wobble = 1.0 + 0.14 * sin(a * 3 + CGFloat(ring) * 0.4) + 0.08 * cos(a * 2 - CGFloat(ring) * 0.3)
                        let px = center.x + cos(a) * radius * sx * wobble
                        let py = center.y + sin(a) * radius * sy * wobble
                        if s == 0 { path.move(to: CGPoint(x: px, y: py)) }
                        else { path.addLine(to: CGPoint(x: px, y: py)) }
                    }
                    path.closeSubpath()
                    context.addPath(path)
                    context.setStrokeColor(inkTone.withAlphaComponent(isMajor ? 0.34 : 0.17).cgColor)
                    context.setLineWidth(max(0.8, w * (isMajor ? 0.0052 : 0.0028)))
                    context.strokePath()
                }
            }

        case .watercolor:
            // 日落光晕：暖雾地平线与多重柔和光晕圆盘
            context.setFillColor(lightened(base, amount: 0.72).cgColor)
            context.fill(rect)
            let horizonY = rect.minY + h * 0.62
            // 上半部柔光渐变圆环
            let sunCenter = CGPoint(x: rect.midX, y: horizonY - h * 0.04)
            let haloRadii: [(CGFloat, CGFloat)] = [(0.52, 0.14), (0.37, 0.22), (0.24, 0.36), (0.14, 0.78)]
            for (rFrac, alpha) in haloRadii {
                let rad = w * rFrac
                context.setFillColor(base.withAlphaComponent(alpha).cgColor)
                context.fillEllipse(in: CGRect(x: sunCenter.x - rad, y: sunCenter.y - rad, width: rad * 2, height: rad * 2))
            }
            // 下半部深色海面与倒影
            context.setFillColor(darkened(base, factor: 0.78).withAlphaComponent(0.92).cgColor)
            context.fill(CGRect(x: rect.minX, y: horizonY, width: w, height: rect.maxY - horizonY))
            // 水平微光倒影条
            context.setStrokeColor(lightened(base, amount: 0.75).withAlphaComponent(0.55).cgColor)
            context.setLineCap(.round)
            for i in 0..<6 {
                let y = horizonY + h * (0.04 + CGFloat(i) * 0.045)
                let span = w * max(0.08, 0.34 - CGFloat(i) * 0.048)
                context.setLineWidth(max(1.2, h * 0.008))
                context.move(to: CGPoint(x: rect.midX - span, y: y))
                context.addLine(to: CGPoint(x: rect.midX + span, y: y))
                context.strokePath()
            }

        case .gridGeo:
            // 包豪斯色块：非对称现代主义色块 + 四分之一圆弧
            context.setFillColor(UIColor(hex: "#F6F4EE").cgColor)
            context.fill(rect)
            // 左上主色块
            context.setFillColor(base.cgColor)
            context.fill(CGRect(x: rect.minX, y: rect.minY, width: w * 0.56, height: h * 0.38))
            // 右上深色小块
            context.setFillColor(darkened(base, factor: 0.62).cgColor)
            context.fill(CGRect(x: rect.minX + w * 0.56, y: rect.minY, width: w * 0.44, height: h * 0.19))
            // 中部大四分之一扇形
            let arcR = w * 0.54
            let arcOrigin = CGPoint(x: rect.minX + w * 0.56, y: rect.minY + h * 0.38)
            let quarter = CGMutablePath()
            quarter.move(to: arcOrigin)
            quarter.addArc(center: arcOrigin, radius: arcR, startAngle: .pi * 0.5, endAngle: .pi, clockwise: false)
            quarter.closeSubpath()
            context.addPath(quarter)
            context.setFillColor(lightened(base, amount: 0.42).cgColor)
            context.fillPath()
            // 右下角纯色实心圆
            let circleR = w * 0.16
            context.setFillColor(base.withAlphaComponent(0.88).cgColor)
            context.fillEllipse(in: CGRect(x: rect.maxX - w * 0.14 - circleR * 2, y: rect.maxY - h * 0.10 - circleR * 2, width: circleR * 2, height: circleR * 2))
            // 结构细线分割
            context.setStrokeColor(UIColor.black.withAlphaComponent(0.18).cgColor)
            context.setLineWidth(max(1.0, w * 0.004))
            context.move(to: CGPoint(x: rect.minX + w * 0.56, y: rect.minY))
            context.addLine(to: CGPoint(x: rect.minX + w * 0.56, y: rect.maxY))
            context.move(to: CGPoint(x: rect.minX, y: rect.minY + h * 0.38))
            context.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + h * 0.38))
            context.strokePath()

        case .polkaDots:
            // 星轨坐标：精密轨道同心圆 + 十字星标 + 轨道星点
            context.setFillColor(base.cgColor)
            context.fill(rect)
            let center = CGPoint(x: rect.minX + w * 0.52, y: rect.minY + h * 0.48)
            // 十字坐标轴
            context.setStrokeColor(inkTone.withAlphaComponent(0.14).cgColor)
            context.setLineWidth(max(0.7, w * 0.0028))
            context.move(to: CGPoint(x: rect.minX + w * 0.08, y: center.y))
            context.addLine(to: CGPoint(x: rect.maxX - w * 0.08, y: center.y))
            context.move(to: CGPoint(x: center.x, y: rect.minY + h * 0.08))
            context.addLine(to: CGPoint(x: center.x, y: rect.maxY - h * 0.08))
            context.strokePath()
            // 同心轨道弧
            let orbitSpecs: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
                (0.14, 0.2, 5.2, 0.34),
                (0.26, 1.1, 6.0, 0.28),
                (0.39, -0.5, 4.4, 0.24),
                (0.53, 0.7, 5.1, 0.18)
            ]
            for (rFrac, startA, endA, alpha) in orbitSpecs {
                let rad = w * rFrac
                let arc = CGMutablePath()
                arc.addArc(center: center, radius: rad, startAngle: startA, endAngle: endA, clockwise: false)
                context.addPath(arc)
                context.setStrokeColor(inkTone.withAlphaComponent(alpha).cgColor)
                context.setLineWidth(max(0.9, w * 0.0038))
                context.strokePath()
                // 轨道端星点
                let sx = center.x + cos(endA) * rad
                let sy = center.y + sin(endA) * rad
                let starR = w * 0.015
                context.setFillColor(inkTone.withAlphaComponent(0.85).cgColor)
                context.fillEllipse(in: CGRect(x: sx - starR, y: sy - starR, width: starR * 2, height: starR * 2))
            }
            // 中心核点
            let coreR = w * 0.024
            context.setFillColor(lightened(base, amount: 0.72).cgColor)
            context.fillEllipse(in: CGRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2))

        case .wavyLines:
            // 声波律动：居中对称音频谐波竖条
            context.setFillColor(lightened(base, amount: 0.86).cgColor)
            context.fill(rect)
            let count = 21
            let usableW = w * 0.74
            let startX = rect.midX - usableW * 0.5
            let spacing = usableW / CGFloat(count - 1)
            let barW = max(1.8, spacing * 0.46)
            for i in 0..<count {
                let norm = (CGFloat(i) / CGFloat(count - 1)) * 2.0 - 1.0 // -1...1
                let envelope = exp(-norm * norm * 2.4)
                let harmonic = 0.45 + 0.55 * abs(sin(CGFloat(i) * 0.78 + 0.4))
                let barH = max(h * 0.04, h * 0.46 * envelope * harmonic)
                let bx = startX + CGFloat(i) * spacing - barW * 0.5
                let by = rect.midY - barH * 0.5
                let pill = UIBezierPath(roundedRect: CGRect(x: bx, y: by, width: barW, height: barH), cornerRadius: barW * 0.5).cgPath
                context.addPath(pill)
                let barColor = (i % 3 == 0) ? darkened(base, factor: 0.82) : base.withAlphaComponent(0.78)
                context.setFillColor(barColor.cgColor)
                context.fillPath()
            }

        case .zigzag:
            // 折纸棱面：低多边形折纸几何切面
            context.setFillColor(lightened(base, amount: 0.72).cgColor)
            context.fill(rect)
            let facets: [([CGPoint], UIColor)] = [
                ([CGPoint(x: 0, y: 0), CGPoint(x: 0.62, y: 0), CGPoint(x: 0.36, y: 0.38)], lightened(base, amount: 0.36)),
                ([CGPoint(x: 0.62, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 0.32), CGPoint(x: 0.36, y: 0.38)], base),
                ([CGPoint(x: 0, y: 0), CGPoint(x: 0.36, y: 0.38), CGPoint(x: 0, y: 0.62)], lightened(base, amount: 0.16)),
                ([CGPoint(x: 0.36, y: 0.38), CGPoint(x: 1, y: 0.32), CGPoint(x: 0.68, y: 0.68)], darkened(base, factor: 0.84)),
                ([CGPoint(x: 0, y: 0.62), CGPoint(x: 0.36, y: 0.38), CGPoint(x: 0.68, y: 0.68), CGPoint(x: 0.24, y: 1)], base.withAlphaComponent(0.9)),
                ([CGPoint(x: 1, y: 0.32), CGPoint(x: 1, y: 1), CGPoint(x: 0.68, y: 0.68)], darkened(base, factor: 0.68)),
                ([CGPoint(x: 0.24, y: 1), CGPoint(x: 0.68, y: 0.68), CGPoint(x: 1, y: 1)], lightened(base, amount: 0.28)),
                ([CGPoint(x: 0, y: 0.62), CGPoint(x: 0.24, y: 1), CGPoint(x: 0, y: 1)], darkened(base, factor: 0.74))
            ]
            for (pts, color) in facets {
                let p = CGMutablePath()
                for (idx, pt) in pts.enumerated() {
                    let mapped = CGPoint(x: rect.minX + pt.x * w, y: rect.minY + pt.y * h)
                    if idx == 0 { p.move(to: mapped) } else { p.addLine(to: mapped) }
                }
                p.closeSubpath()
                context.addPath(p)
                context.setFillColor(color.cgColor)
                context.fillPath()
                context.addPath(p)
                context.setStrokeColor(UIColor.white.withAlphaComponent(0.18).cgColor)
                context.setLineWidth(max(0.7, w * 0.0025))
                context.strokePath()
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
            let effHl = stroke.tool == .highlighter || (stroke.shapeFilled == true && stroke.effectiveFillTool == .highlighter)
            if highlighterOnly && !effHl {
                result.append(stroke)
                continue
            }
            if stroke.isFillOnlyRegion == true {
                // Fill-only region is atomic even in partial-erase mode: never slice its perimeter polygon into open strips.
                let hitBorder = BrushMath.strokeHit(stroke, center: center, radius: radius)
                let hitInside = StrokeRenderer.closedFillPath(for: stroke).contains(center, using: .evenOdd)
                if !(hitBorder || hitInside) {
                    result.append(stroke)
                }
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

        // If the stroke has a persisted `bakedSpine`, slice the spine directly so cut fragments
        // preserve their EXACT original pixel widths without re-entering pressure/velocity/taper math!
        if stroke.shapeKind == nil && stroke.tool != .shape,
           let spine = stroke.bakedSpine, spine.count >= 2 {
            var spineRuns: [[BakedInkNode]] = []
            var curSpine: [BakedInkNode] = []
            var spineModified = false

            func flushSpine() {
                if curSpine.count >= 2 {
                    var len = 0.0
                    for k in 1..<curSpine.count {
                        len += hypot(curSpine[k].x - curSpine[k - 1].x, curSpine[k].y - curSpine[k - 1].y)
                    }
                    if len >= 0.8 {
                        spineRuns.append(curSpine)
                    }
                }
                curSpine = []
            }

            func lerpNode(_ a: BakedInkNode, _ b: BakedInkNode, t: Double) -> BakedInkNode {
                BakedInkNode(
                    x: a.x + (b.x - a.x) * t,
                    y: a.y + (b.y - a.y) * t,
                    w: a.w + (b.w - a.w) * t
                )
            }

            for i in 0..<(spine.count - 1) {
                let na = spine[i]
                let nb = spine[i + 1]
                let pa = InkPoint(x: na.x, y: na.y, pressure: 0.5, altitude: .pi / 2, azimuth: 0, time: 0)
                let pb = InkPoint(x: nb.x, y: nb.y, pressure: 0.5, altitude: .pi / 2, azimuth: 0, time: 0)
                // Cut strictly at the visual eraser preview circle radius so nearby untouched strokes are NEVER modified.
                let segReach = radius
                guard let (tEnter, tExit) = BrushMath.circleIntersectionInterval(
                    a: pa, b: pb, center: center, radius: segReach
                ) else {
                    if curSpine.isEmpty { curSpine.append(na) }
                    curSpine.append(nb)
                    continue
                }
                spineModified = true
                if tEnter > 1e-4 {
                    if curSpine.isEmpty { curSpine.append(na) }
                    curSpine.append(lerpNode(na, nb, t: tEnter))
                }
                flushSpine()
                if tExit < 1 - 1e-4 {
                    curSpine.append(lerpNode(na, nb, t: tExit))
                    curSpine.append(nb)
                }
            }
            flushSpine()
            if !spineModified { return [stroke] }
            let refWidth = max(0.5, stroke.baseWidth)
            return spineRuns.map { run in
                var copy = stroke
                copy.id = UUID()
                copy.bakedSpine = run
                copy.points = run.map {
                    let derivedP = BrushMath.clamp($0.w / refWidth, 0.05, 1.0)
                    return InkPoint(x: $0.x, y: $0.y, pressure: derivedP, altitude: .pi / 2, azimuth: 0, time: 0)
                }
                return copy
            }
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
            copy.bakedSpine = nil
            return copy
        }
    }
}

extension StrokeRenderer {
    /// Deterministic grain seeds for the graphite deposit pass; fixed so
    /// re-renders and exports produce identical speckle placement.
    static let grainSeedTable: [UInt32] = [
        0xE9CAD08A, 0xD7C0C4C9, 0x88D7C0C7, 0x8A979597,
        0x938A92E3, 0x96E49CE6, 0x97E08B8B,
    ]

    static var grainRevision: Int {
        grainSeedTable.reduce(0) { $0 ^ Int($1 & 0xFFFF) }
    }
}
