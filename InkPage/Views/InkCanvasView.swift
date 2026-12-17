import UIKit

/// What a lasso drag captured on one page.
struct LassoSelection: Equatable {
    var pageIndex: Int
    var strokeIDs: Set<UUID> = []
    var textIDs: Set<UUID> = []
    var imageIDs: Set<UUID> = []
    var tapeIDs: Set<UUID> = []
    var bounds: CGRect = .zero
    var count: Int { strokeIDs.count + textIDs.count + imageIDs.count + tapeIDs.count }
    var isEmpty: Bool { count == 0 }
}

/// Per-page handwriting overlay. Pencil draws (finger scrolls unless finger
/// drawing is enabled), coalesced touches give full-rate samples and
/// predicted touches mask latency in the live preview only.
/// Also hosts lasso selection, shape dragging, tape and text taps.
final class InkCanvasView: UIView {
    var pageIndex: Int = 0
    var pageSize: CGSize = CGSize(width: 595, height: 842)
    var template: PageTemplate = .none {
        didSet { if template != oldValue { invalidateCache() } }
    }
    var searchHighlightRects: [CGRect] = [] {
        didSet { setNeedsDisplay() }
    }
    var layers: [InkLayer] = [] {
        didSet { cachedImage = nil; setNeedsDisplay() }
    }
    var content: PageContent = PageContent() {
        didSet { invalidateCache() }
    }
    /// Back-compat convenience used by the eraser flow.
    var strokes: [InkStroke] {
        get { content.strokes }
        set { content.strokes = newValue }
    }
    var settingsProvider: () -> ToolSettings = { ToolSettings() }
    /// Audio-sync playback: strokes created at/before this date glow.
    var highlightUntil: Date? {
        didSet { if highlightUntil != oldValue { setNeedsDisplay() } }
    }

    var onStrokeFinished: ((Int, InkStroke) -> Void)?
    var onEraseBegan: ((Int) -> Void)?
    var onEraseEnded: ((Int, [InkStroke]) -> Void)?
    var onSelectionChanged: ((LassoSelection?) -> Void)?
    /// Lasso move committed: page, selection, dx, dy in PDF points.
    var onSelectionMoved: ((Int, LassoSelection, Double, Double) -> Void)?
    var onTextTap: ((Int, CGPoint) -> Void)?
    var onTapeFinished: ((Int, TapeAnnotation) -> Void)?
    var onTapeToggle: ((Int, UUID) -> Void)?

    private var cachedImage: UIImage?
    private var cachedBoundsSize: CGSize = .zero
    /// While moving a selection the cache is rendered without it.
    private var cacheExcludingSelection = false

    private var activeTouch: UITouch?
    private var livePoints: [InkPoint] = []
    private var previewPoints: [InkPoint] = []
    private var strokeStartTime: TimeInterval = 0
    private var lastMoveTime: TimeInterval = 0
    private var filterX = OneEuroFilter()
    private var filterY = OneEuroFilter()
    private var filterPressure = OneEuroFilter()
    private var eraserCenter: CGPoint?
    private var isErasing = false

    // Lasso / shape / tape state
    private(set) var selection: LassoSelection?
    private var lassoPolygon: [CGPoint] = []
    private var isDrawingLasso = false
    private var isMovingSelection = false
    private var moveStart: CGPoint = .zero
    private var moveOffset: CGPoint = .zero
    private var shapeStart: CGPoint?
    private var shapeCurrent: CGPoint?
    private var tapePoints: [CGPoint] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        isMultipleTouchEnabled = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != cachedBoundsSize {
            invalidateCache()
        }
    }

    func refresh() {
        invalidateCache()
        setNeedsDisplay()
    }

    func clearSelection() {
        guard selection != nil || !lassoPolygon.isEmpty else { return }
        selection = nil
        lassoPolygon = []
        cacheExcludingSelection = false
        invalidateCache()
        onSelectionChanged?(nil)
    }

    private func invalidateCache() {
        cachedImage = nil
        setNeedsDisplay()
    }

    // MARK: Coordinate conversion (view points <-> PDF points)

    private var scaleX: CGFloat { pageSize.width > 0 ? bounds.width / pageSize.width : 1 }
    private var scaleY: CGFloat { pageSize.height > 0 ? bounds.height / pageSize.height : 1 }

    private func pagePoint(from viewPoint: CGPoint) -> CGPoint {
        CGPoint(x: viewPoint.x / max(scaleX, 0.0001),
                y: viewPoint.y / max(scaleY, 0.0001))
    }

    private func viewRect(fromPage rect: CGRect) -> CGRect {
        CGRect(x: rect.minX * scaleX, y: rect.minY * scaleY,
               width: rect.width * scaleX, height: rect.height * scaleY)
    }

    // MARK: Drawing

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }
        if cachedImage == nil {
            cachedImage = renderCache()
            cachedBoundsSize = bounds.size
        }
        cachedImage?.draw(in: bounds)

        let settings = settingsProvider()
        context.saveGState()
        context.scaleBy(x: scaleX, y: scaleY)

        if let highlightUntil {
            drawAudioHighlight(until: highlightUntil, context: context)
        }

        for rect in searchHighlightRects {
            let path = UIBezierPath(
                roundedRect: rect.insetBy(dx: -3, dy: -2), cornerRadius: 4)
            UIColor.systemYellow.withAlphaComponent(0.45).setFill()
            path.fill()
            UIColor.systemOrange.withAlphaComponent(0.8).setStroke()
            path.lineWidth = 1.2
            path.stroke()
        }

        if !livePoints.isEmpty, settings.selectedTool.isDrawingTool {
            let stroke = makeStroke(points: livePoints + previewPoints, settings: settings)
            StrokeRenderer.draw(stroke, context: context, includeGrain: false)
        }

        if let start = shapeStart, let current = shapeCurrent {
            let points = InkGeometry.shapePoints(kind: settings.shapeKind,
                                                 from: start, to: current)
            let stroke = makeShapeStroke(points: points, settings: settings)
            StrokeRenderer.draw(stroke, context: context, includeGrain: false)
        }

        if tapePoints.count > 1 {
            let tape = TapeAnnotation(
                points: tapePoints.map {
                    InkPoint(x: $0.x, y: $0.y, pressure: 0.5,
                             altitude: 1, azimuth: 0, time: 0)
                },
                width: settings.width(for: .tape),
                colorHex: settings.colorHex(for: .tape))
            StrokeRenderer.drawTape(tape, context: context)
        }

        if isMovingSelection, let selection {
            context.saveGState()
            context.translateBy(x: moveOffset.x, y: moveOffset.y)
            drawSelectionContent(selection, context: context)
            context.restoreGState()
        }

        context.restoreGState()

        // Lasso outline + selection box in view coordinates.
        if lassoPolygon.count > 1 {
            context.saveGState()
            context.setStrokeColor(UIColor.systemBlue.cgColor)
            context.setLineWidth(1.5)
            context.setLineDash(phase: 0, lengths: [6, 4])
            context.beginPath()
            let first = CGPoint(x: lassoPolygon[0].x * scaleX,
                                y: lassoPolygon[0].y * scaleY)
            context.move(to: first)
            for point in lassoPolygon.dropFirst() {
                context.addLine(to: CGPoint(x: point.x * scaleX, y: point.y * scaleY))
            }
            if !isDrawingLasso { context.closePath() }
            context.strokePath()
            context.restoreGState()
        }
        if let selection, !selection.isEmpty {
            var box = selection.bounds
            if isMovingSelection {
                box = box.offsetBy(dx: moveOffset.x, dy: moveOffset.y)
            }
            let viewBox = viewRect(fromPage: box).insetBy(dx: -6, dy: -6)
            context.saveGState()
            context.setStrokeColor(UIColor.systemBlue.cgColor)
            context.setFillColor(UIColor.systemBlue.withAlphaComponent(0.06).cgColor)
            context.setLineWidth(1.5)
            context.setLineDash(phase: 0, lengths: [7, 5])
            let path = UIBezierPath(roundedRect: viewBox, cornerRadius: 8)
            context.addPath(path.cgPath)
            context.fillPath()
            context.addPath(path.cgPath)
            context.strokePath()
            context.restoreGState()
        }

        if let center = eraserCenter, settings.selectedTool == .eraser {
            let radius = CGFloat(settings.width(for: .eraser) / 2) * scaleX
            let viewCenter = CGPoint(x: center.x * scaleX, y: center.y * scaleY)
            context.setStrokeColor(UIColor.systemGray.cgColor)
            context.setLineWidth(1)
            context.strokeEllipse(in: CGRect(x: viewCenter.x - radius,
                                              y: viewCenter.y - radius,
                                              width: radius * 2, height: radius * 2))
        }
    }

    private func drawAudioHighlight(until date: Date, context: CGContext) {
        context.saveGState()
        context.setStrokeColor(UIColor.systemYellow.withAlphaComponent(0.35).cgColor)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in content.strokes where stroke.createdAt <= date {
            guard stroke.points.count > 1 else { continue }
            context.setLineWidth(stroke.baseWidth + 7)
            context.beginPath()
            context.move(to: stroke.points[0].cgPoint)
            for point in stroke.points.dropFirst() { context.addLine(to: point.cgPoint) }
            context.strokePath()
        }
        context.restoreGState()
    }

    private func drawSelectionContent(_ selection: LassoSelection, context: CGContext) {
        let selected = PageContent(
            strokes: content.strokes.filter { selection.strokeIDs.contains($0.id) },
            texts: content.texts.filter { selection.textIDs.contains($0.id) },
            images: content.images.filter { selection.imageIDs.contains($0.id) },
            tapes: content.tapes.filter { selection.tapeIDs.contains($0.id) })
        StrokeRenderer.drawPage(template: .none, content: selected,
                                in: CGRect(origin: .zero, size: pageSize),
                                context: context, includeGrain: false)
    }

    private func renderCache() -> UIImage? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(UIScreen.main.scale, 2)
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)
        var visible = content
        if cacheExcludingSelection, let selection {
            visible.strokes.removeAll { selection.strokeIDs.contains($0.id) }
            visible.texts.removeAll { selection.textIDs.contains($0.id) }
            visible.images.removeAll { selection.imageIDs.contains($0.id) }
            visible.tapes.removeAll { selection.tapeIDs.contains($0.id) }
        }
        return renderer.image { rendererContext in
            let context = rendererContext.cgContext
            context.scaleBy(x: scaleX, y: scaleY)
            StrokeRenderer.drawPage(
                template: template,
                content: visible,
                layers: layers,
                in: CGRect(origin: .zero, size: pageSize),
                context: context
            )
        }
    }

    func isEditable(_ layerID: UUID?) -> Bool {
        let layer = layers.first { $0.id == layerID } ?? layers.first
        guard let layer else { return true }
        return layer.visible && !layer.locked
    }

    // MARK: Touch handling

    private func accepts(_ touch: UITouch, settings: ToolSettings) -> Bool {
        switch touch.type {
        case .pencil:
            return true
        case .direct:
            return settings.fingerDrawing
        default:
            return false
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let settings = settingsProvider()
        guard activeTouch == nil else { return }

        // Hand tool: pencil tap on tape reveals / hides it.
        if settings.selectedTool == .hand {
            if let touch = touches.first(where: { $0.type == .pencil }) {
                let point = pagePoint(from: touch.location(in: self))
                if let tape = tape(at: point) {
                    onTapeToggle?(pageIndex, tape.id)
                }
            }
            return
        }

        guard let touch = touches.first(where: { accepts($0, settings: settings) }) else { return }
        activeTouch = touch
        strokeStartTime = touch.timestamp
        lastMoveTime = touch.timestamp
        filterX.reset(); filterY.reset(); filterPressure.reset()
        livePoints = []
        previewPoints = []
        let point = pagePoint(from: touch.location(in: self))

        switch settings.selectedTool {
        case .eraser:
            isErasing = true
            onEraseBegan?(pageIndex)
            applyEraser(at: point, settings: settings)
        case .lasso:
            if let selection, !selection.isEmpty,
               selection.bounds.insetBy(dx: -14, dy: -14).contains(point) {
                isMovingSelection = true
                moveStart = point
                moveOffset = .zero
                cacheExcludingSelection = true
                invalidateCache()
            } else {
                selection = nil
                onSelectionChanged?(nil)
                isDrawingLasso = true
                lassoPolygon = [point]
            }
        case .text:
            // Handled on touch end as a tap.
            break
        case .shape:
            shapeStart = point
            shapeCurrent = point
        case .tape:
            if let tape = tape(at: point), tapePoints.isEmpty {
                // Tap on existing tape toggles it instead of drawing.
                onTapeToggle?(pageIndex, tape.id)
                activeTouch = nil
                return
            }
            tapePoints = [point]
        default:
            append(touch: touch, event: event, settings: settings)
        }
        setNeedsDisplay()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let active = activeTouch, touches.contains(active) else { return }
        let settings = settingsProvider()
        lastMoveTime = active.timestamp
        let point = pagePoint(from: active.location(in: self))

        switch settings.selectedTool {
        case .eraser:
            let coalesced = event?.coalescedTouches(for: active) ?? [active]
            for touch in coalesced {
                applyEraser(at: pagePoint(from: touch.location(in: self)), settings: settings)
            }
        case .lasso:
            if isMovingSelection {
                moveOffset = CGPoint(x: point.x - moveStart.x, y: point.y - moveStart.y)
            } else if isDrawingLasso {
                if let last = lassoPolygon.last,
                   hypot(point.x - last.x, point.y - last.y) > 2 {
                    lassoPolygon.append(point)
                }
            }
        case .shape:
            shapeCurrent = point
        case .tape:
            if let last = tapePoints.last,
               hypot(point.x - last.x, point.y - last.y) > 3 {
                tapePoints.append(point)
            }
        case .text, .hand:
            break
        default:
            append(touch: active, event: event, settings: settings)
        }
        setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let active = activeTouch, touches.contains(active) else { return }
        let settings = settingsProvider()
        let point = pagePoint(from: active.location(in: self))

        switch settings.selectedTool {
        case .eraser:
            onEraseEnded?(pageIndex, strokes)
        case .lasso:
            if isMovingSelection, let selection {
                if abs(moveOffset.x) > 0.5 || abs(moveOffset.y) > 0.5 {
                    onSelectionMoved?(pageIndex, selection,
                                      Double(moveOffset.x), Double(moveOffset.y))
                }
                cacheExcludingSelection = false
                invalidateCache()
            } else if isDrawingLasso {
                finishLasso()
            }
        case .text:
            onTextTap?(pageIndex, point)
        case .shape:
            if let start = shapeStart {
                let points = InkGeometry.shapePoints(kind: settings.shapeKind,
                                                     from: start, to: point)
                if hypot(point.x - start.x, point.y - start.y) > 6 {
                    onStrokeFinished?(pageIndex, makeShapeStroke(points: points,
                                                                 settings: settings))
                }
            }
        case .tape:
            if tapePoints.count > 1 {
                let tape = TapeAnnotation(
                    points: tapePoints.map {
                        InkPoint(x: $0.x, y: $0.y, pressure: 0.5,
                                 altitude: 1, azimuth: 0, time: 0)
                    },
                    width: settings.width(for: .tape),
                    colorHex: settings.colorHex(for: .tape))
                onTapeFinished?(pageIndex, tape)
            }
        case .hand:
            break
        default:
            append(touch: active, event: event, settings: settings, includePredicted: false)
            if !livePoints.isEmpty {
                var stroke = makeStroke(points: livePoints, settings: settings)
                // Draw-and-hold: pause at the end snaps to a clean shape.
                let heldFor = active.timestamp - lastMoveTime
                if settings.shapeSnapEnabled, heldFor > 0.45,
                   settings.selectedTool != .highlighter,
                   let snapped = InkGeometry.recognizedShapePoints(
                       from: livePoints.map(\.cgPoint)) {
                    stroke.tool = .shape
                    stroke.points = snapped.map {
                        InkPoint(x: $0.x, y: $0.y, pressure: 0.6,
                                 altitude: 1, azimuth: 0, time: 0)
                    }
                }
                onStrokeFinished?(pageIndex, stroke)
            }
        }
        resetTouchState()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if isErasing {
            onEraseEnded?(pageIndex, strokes)
        }
        cacheExcludingSelection = false
        invalidateCache()
        resetTouchState()
    }

    private func resetTouchState() {
        activeTouch = nil
        livePoints = []
        previewPoints = []
        eraserCenter = nil
        isErasing = false
        isDrawingLasso = false
        isMovingSelection = false
        moveOffset = .zero
        shapeStart = nil
        shapeCurrent = nil
        tapePoints = []
        setNeedsDisplay()
    }

    // MARK: Lasso

    private func finishLasso() {
        guard lassoPolygon.count > 2 else {
            lassoPolygon = []
            return
        }
        var result = LassoSelection(pageIndex: pageIndex)
        var boxes: [CGRect] = []
        for stroke in content.strokes where isEditable(stroke.layerID) {
            let hit = stroke.points.contains {
                InkGeometry.pointInPolygon($0.cgPoint, polygon: lassoPolygon)
            }
            if hit {
                result.strokeIDs.insert(stroke.id)
                boxes.append(InkGeometry.strokeBounds(stroke))
            }
        }
        for text in content.texts where isEditable(text.layerID) {
            let rect = CGRect(x: text.x, y: text.y, width: text.width,
                              height: StrokeRenderer.textHeight(text))
            if InkGeometry.pointInPolygon(CGPoint(x: rect.midX, y: rect.midY),
                                          polygon: lassoPolygon) {
                result.textIDs.insert(text.id)
                boxes.append(rect)
            }
        }
        for image in content.images where isEditable(image.layerID) {
            let rect = CGRect(x: image.x, y: image.y,
                              width: image.width, height: image.height)
            if InkGeometry.pointInPolygon(CGPoint(x: rect.midX, y: rect.midY),
                                          polygon: lassoPolygon) {
                result.imageIDs.insert(image.id)
                boxes.append(rect)
            }
        }
        for tape in content.tapes where isEditable(tape.layerID) {
            let hit = tape.points.contains {
                InkGeometry.pointInPolygon($0.cgPoint, polygon: lassoPolygon)
            }
            if hit {
                result.tapeIDs.insert(tape.id)
                boxes.append(InkGeometry.bounds(of: tape.points.map(\.cgPoint)))
            }
        }
        if result.isEmpty {
            selection = nil
            lassoPolygon = []
            onSelectionChanged?(nil)
        } else {
            result.bounds = boxes.reduce(CGRect.null) { $0.union($1) }
            selection = result
            onSelectionChanged?(result)
        }
        setNeedsDisplay()
    }

    private func tape(at point: CGPoint) -> TapeAnnotation? {
        content.tapes.last { tape in
            guard tape.points.count > 1 else { return false }
            for index in 0..<(tape.points.count - 1) {
                let distance = BrushMath.distance(
                    from: point,
                    toSegment: tape.points[index].cgPoint,
                    tape.points[index + 1].cgPoint)
                if distance <= tape.width / 2 { return true }
            }
            return false
        }
    }

    // MARK: Stroke sampling

    private func append(touch: UITouch, event: UIEvent?, settings: ToolSettings,
                        includePredicted: Bool = true) {
        let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
        for sample in coalesced {
            if let point = inkPoint(from: sample, settings: settings, filtered: true) {
                if let last = livePoints.last,
                   hypot(point.x - last.x, point.y - last.y) < 0.35,
                   abs(point.pressure - last.pressure) < 0.02 {
                    continue
                }
                livePoints.append(point)
            }
        }
        previewPoints = []
        if includePredicted, let predicted = event?.predictedTouches(for: touch) {
            // Predicted points only extend the live preview; never committed.
            previewPoints = predicted.compactMap {
                inkPoint(from: $0, settings: settings, filtered: false)
            }
        }
    }

    private func inkPoint(from touch: UITouch, settings: ToolSettings, filtered: Bool) -> InkPoint? {
        let location = pagePoint(from: touch.location(in: self))
        var pressure: Double
        if touch.type == .pencil, touch.maximumPossibleForce > 0 {
            pressure = BrushMath.clamp(Double(touch.force / touch.maximumPossibleForce), 0.03, 1)
        } else {
            pressure = 0.5
        }
        var x = Double(location.x)
        var y = Double(location.y)
        if filtered {
            let params = OneEuroFilter.parameters(stabilization: settings.stabilization)
            x = filterX.filter(x, timestamp: touch.timestamp,
                               minCutoff: params.minCutoff, beta: params.beta)
            y = filterY.filter(y, timestamp: touch.timestamp,
                               minCutoff: params.minCutoff, beta: params.beta)
            pressure = filterPressure.filter(pressure, timestamp: touch.timestamp,
                                             minCutoff: 4, beta: 0.01)
        }
        return InkPoint(
            x: x, y: y,
            pressure: BrushMath.clamp(pressure, 0, 1),
            altitude: Double(touch.altitudeAngle),
            azimuth: Double(touch.azimuthAngle(in: self)),
            time: touch.timestamp - strokeStartTime
        )
    }

    private func makeStroke(points: [InkPoint], settings: ToolSettings) -> InkStroke {
        let tool = settings.selectedTool
        return InkStroke(
            tool: tool,
            colorHex: settings.colorHex(for: tool),
            baseWidth: settings.width(for: tool),
            pressureSensitivity: settings.pressureSensitivity,
            nibAngleDegrees: settings.nibAngleDegrees,
            tipSharpness: settings.tipSharpness,
            velocityThinning: settings.velocityThinning,
            points: points
        )
    }

    private func makeShapeStroke(points: [CGPoint], settings: ToolSettings) -> InkStroke {
        InkStroke(
            tool: .shape,
            colorHex: settings.colorHex(for: .shape),
            baseWidth: settings.width(for: .shape),
            pressureSensitivity: settings.pressureSensitivity,
            nibAngleDegrees: settings.nibAngleDegrees,
            tipSharpness: 0,
            velocityThinning: false,
            points: points.map {
                InkPoint(x: $0.x, y: $0.y, pressure: 0.6,
                         altitude: 1, azimuth: 0, time: 0)
            }
        )
    }

    private func applyEraser(at center: CGPoint, settings: ToolSettings) {
        eraserCenter = center
        let radius = settings.width(for: .eraser) / 2
        let protected = strokes.filter { !isEditable($0.layerID) }
        strokes = EraserEngine.erase(
            strokes: strokes.filter { isEditable($0.layerID) },
            center: center,
            radius: radius,
            mode: settings.eraserMode,
            highlighterOnly: settings.eraserHighlighterOnly
        ) + protected
        setNeedsDisplay()
    }
}
