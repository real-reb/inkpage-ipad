import UIKit

/// What a lasso drag captured on one page / whiteboard.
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

/// Per-page or infinite-whiteboard handwriting canvas.
/// - Pencil draws (finger pans/zooms unless finger drawing is enabled).
/// - Synchronous local commit eliminates post-stroke flicker.
/// - Locked per-touch tool keeps squeeze-to-eraser active until Pencil lifts.
/// - Dynamic backing scale keeps zoomed-in strokes razor sharp.
final class InkCanvasView: UIView {
    /// Global Apple Pencil activity tracker used by palm rejection across scroll/zoom gestures.
    static var activePencilTouches: Int = 0
    static var lastPencilActivityUptime: TimeInterval = 0

    static var isPencilRecentlyActive: Bool {
        if activePencilTouches > 0 { return true }
        return (ProcessInfo.processInfo.systemUptime - lastPencilActivityUptime) < 0.52
    }

    var pageIndex: Int = 0
    var pageSize: CGSize = CGSize(width: 595, height: 842)

    // Infinite whiteboard camera parameters (viewPoint = worldPoint * whiteboardZoom + cameraOffset).
    var isInfiniteWhiteboard: Bool = false {
        didSet { if isInfiniteWhiteboard != oldValue { invalidateCache() } }
    }
    var cameraOffset: CGPoint = .zero {
        didSet { if cameraOffset != oldValue { invalidateCache() } }
    }
    var whiteboardZoom: CGFloat = 1.0 {
        didSet { if abs(whiteboardZoom - oldValue) > 0.0001 { invalidateCache() } }
    }
    /// While actively panning/pinching an infinite whiteboard, draw vectors live without re-allocating cache every frame.
    var isNavigatingWhiteboard: Bool = false {
        didSet {
            if !isNavigatingWhiteboard && oldValue {
                invalidateCache()
            } else {
                setNeedsDisplay()
            }
        }
    }

    /// Current PDF zoom factor applied to visible pages so strokes re-rasterize at crisp Retina DPI.
    private(set) var zoomRenderScale: CGFloat = 1.0

    var template: PageTemplate = .none {
        didSet { if template != oldValue { invalidateCache() } }
    }
    var searchHighlightRects: [CGRect] = [] {
        didSet { if searchHighlightRects != oldValue { setNeedsDisplay() } }
    }
    var layers: [InkLayer] = [] {
        didSet { if layers != oldValue { invalidateCache() } }
    }
    var activeLayerID: UUID?
    var content: PageContent = PageContent() {
        didSet { if content != oldValue { invalidateCache() } }
    }
    var strokes: [InkStroke] {
        get { content.strokes }
        set { content.strokes = newValue }
    }
    var settingsProvider: () -> ToolSettings = { ToolSettings() }
    var highlightUntil: Date? {
        didSet { if highlightUntil != oldValue { setNeedsDisplay() } }
    }

    var onPaneActivated: (() -> Void)?
    var onTouchActiveChanged: ((Bool) -> Void)?
    var onPencilActivity: (() -> Void)?
    var onStrokeFinished: ((Int, InkStroke) -> Void)?
    var onEraseBegan: ((Int) -> Void)?
    var onEraseEnded: ((Int, PageContent) -> Void)?
    var onSelectionChanged: ((LassoSelection?) -> Void)?
    var onSelectionTappedInside: (() -> Void)?
    var onSelectionDragActiveChanged: ((Bool) -> Void)?
    var onSelectionMoved: ((Int, LassoSelection, Double, Double) -> Void)?
    var onTextTap: ((Int, CGPoint) -> Void)?
    var onTapeFinished: ((Int, TapeAnnotation) -> Void)?
    var onTapeToggle: ((Int, UUID) -> Void)?

    private var cachedImage: UIImage?
    private var cachedBoundsSize: CGSize = .zero
    private var cachedScale: CGFloat = 0
    private var cacheExcludingSelection = false

    private var activeTouch: UITouch?
    private var activeTouchIsPencil = false
    /// Tool locked for the entire duration of `activeTouch` so releasing Pencil Pro squeeze mid-erase never aborts erasing.
    private var lockedTool: ToolKind?
    private var livePoints: [InkPoint] = []
    private var strokeStartTime: TimeInterval = 0
    private var lastMoveTime: TimeInterval = 0
    private var filterX = OneEuroFilter()
    private var filterY = OneEuroFilter()
    private var filterPressure = OneEuroFilter()
    private var eraserCenter: CGPoint?
    private var previousEraserPoint: CGPoint?
    private var isErasing = false

    // Lasso / shape / tape state
    private(set) var selection: LassoSelection?
    private var lassoPolygon: [CGPoint] = []
    private var isDrawingLasso = false
    private var isPendingOutsideLasso = false
    private var isMovingSelection = false
    private var lassoTouchStartView: CGPoint = .zero
    private var lassoMaxViewTravel: CGFloat = 0
    private var moveStart: CGPoint = .zero
    private var moveOffset: CGPoint = .zero
    private var shapeStart: CGPoint?
    private var shapeCurrent: CGPoint?
    private var tapePoints: [CGPoint] = []

    var hasActiveTouch: Bool { activeTouch != nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        isMultipleTouchEnabled = true
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(trackHover(_:)))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        addGestureRecognizer(hover)
        cursor.fillColor = UIColor.systemTeal.withAlphaComponent(0.2).cgColor
        cursor.strokeColor = UIColor.systemTeal.cgColor
        layer.addSublayer(cursor)
    }

    private let cursor = CAShapeLayer()
    var textPreview: CGRect? { didSet { if oldValue != textPreview { setNeedsDisplay() } } }

    @objc private func trackHover(_ gesture: UIHoverGestureRecognizer) {
        let settings = settingsProvider()
        let tool = settings.selectedTool
        guard activeTouch == nil, gesture.state == .began || gesture.state == .changed,
              tool.isDrawingTool || tool == .eraser || tool == .tape else {
            cursor.path = nil
            return
        }
        let p = gesture.location(in: self)
        let r = max(2, CGFloat(settings.width(for: tool)) * scaleX / 2)
        cursor.path = UIBezierPath(ovalIn: CGRect(x: p.x-r, y: p.y-r, width: 2*r, height: 2*r)).cgPath
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateBackingScaleIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateBackingScaleIfNeeded()
        if bounds.size != cachedBoundsSize {
            invalidateCache()
        }
    }

    func setZoomRenderScale(_ scale: CGFloat) {
        let clamped = max(1.0, min(scale, 6.0))
        guard abs(clamped - zoomRenderScale) > 0.08 else { return }
        zoomRenderScale = clamped
        updateBackingScaleIfNeeded()
        invalidateCache()
    }

    private func computeTargetBackingScale() -> CGFloat {
        let screenScale = window?.screen.scale ?? UIScreen.main.scale
        if isInfiniteWhiteboard {
            return screenScale
        }
        let maxSide = max(bounds.width, bounds.height, 1)
        let maxSafeScale = max(screenScale, floor((4608.0 / maxSide) * 10) / 10)
        return min(screenScale * max(1.0, zoomRenderScale), maxSafeScale)
    }

    private func updateBackingScaleIfNeeded() {
        let target = computeTargetBackingScale()
        if abs(contentScaleFactor - target) > 0.05 {
            contentScaleFactor = target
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

    /// True if `pagePt` lies inside the active lasso loop or its padded selection bounds.
    func hitTestsActiveSelection(_ pagePt: CGPoint) -> Bool {
        guard let sel = selection, !sel.isEmpty else { return false }
        return sel.bounds.insetBy(dx: -14, dy: -14).contains(pagePt)
            || InkGeometry.pointInPolygon(pagePt, polygon: lassoPolygon)
    }

    func applyScaleToLasso(factor: Double, center: CGPoint) {
        guard factor > 0, !lassoPolygon.isEmpty else { return }
        lassoPolygon = lassoPolygon.map { pt in
            CGPoint(x: center.x + (pt.x - center.x) * factor,
                    y: center.y + (pt.y - center.y) * factor)
        }
        if var sel = selection {
            let newW = sel.bounds.width * factor
            let newH = sel.bounds.height * factor
            sel.bounds = CGRect(x: center.x - newW / 2,
                                y: center.y - newH / 2,
                                width: newW, height: newH)
            selection = sel
        }
        invalidateCache()
    }

    private func invalidateCache() {
        cachedImage = nil
        setNeedsDisplay()
    }

    // MARK: Coordinate conversion (view points <-> PDF/world points)

    private var scaleX: CGFloat {
        if isInfiniteWhiteboard { return max(whiteboardZoom, 0.05) }
        return pageSize.width > 0 ? bounds.width / pageSize.width : 1
    }
    private var scaleY: CGFloat {
        if isInfiniteWhiteboard { return max(whiteboardZoom, 0.05) }
        return pageSize.height > 0 ? bounds.height / pageSize.height : 1
    }
    private var offsetX: CGFloat { isInfiniteWhiteboard ? cameraOffset.x : 0 }
    private var offsetY: CGFloat { isInfiniteWhiteboard ? cameraOffset.y : 0 }

    func pagePoint(from viewPoint: CGPoint) -> CGPoint {
        CGPoint(x: (viewPoint.x - offsetX) / max(scaleX, 0.0001),
                y: (viewPoint.y - offsetY) / max(scaleY, 0.0001))
    }

    func viewPoint(fromPage point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scaleX + offsetX,
                y: point.y * scaleY + offsetY)
    }

    private func viewRect(fromPage rect: CGRect) -> CGRect {
        CGRect(x: rect.minX * scaleX + offsetX,
               y: rect.minY * scaleY + offsetY,
               width: rect.width * scaleX,
               height: rect.height * scaleY)
    }

    var visibleWorldRect: CGRect {
        if isInfiniteWhiteboard {
            let tl = pagePoint(from: .zero)
            let br = pagePoint(from: CGPoint(x: bounds.width, y: bounds.height))
            return CGRect(x: min(tl.x, br.x), y: min(tl.y, br.y),
                          width: abs(br.x - tl.x), height: abs(br.y - tl.y))
        }
        return CGRect(origin: .zero, size: pageSize)
    }

    // MARK: Drawing

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }

        if isInfiniteWhiteboard {
            UIColor.white.setFill()
            context.fill(bounds)
        }

        let targetScale = computeTargetBackingScale()
        if isInfiniteWhiteboard && isNavigatingWhiteboard {
            // Fast direct vector draw while actively panning/zooming infinite whiteboard.
            var visible = content
            if cacheExcludingSelection, let selection {
                visible.strokes.removeAll { selection.strokeIDs.contains($0.id) }
                visible.texts.removeAll { selection.textIDs.contains($0.id) }
                visible.images.removeAll { selection.imageIDs.contains($0.id) }
                visible.tapes.removeAll { selection.tapeIDs.contains($0.id) }
            }
            let worldRect = visibleWorldRect
            context.saveGState()
            context.translateBy(x: offsetX, y: offsetY)
            context.scaleBy(x: scaleX, y: scaleY)
            StrokeRenderer.drawPage(
                template: template,
                content: visible,
                layers: layers,
                in: worldRect,
                cullRect: worldRect,
                context: context,
                includeGrain: false
            )
            context.restoreGState()
        } else {
            if cachedImage == nil || cachedBoundsSize != bounds.size || abs(cachedScale - targetScale) > 0.08 {
                cachedImage = renderCache(scale: targetScale)
                cachedBoundsSize = bounds.size
                cachedScale = targetScale
            }
            cachedImage?.draw(in: bounds)
        }

        let settings = settingsProvider()
        let currentTool = lockedTool ?? settings.selectedTool

        context.saveGState()
        context.translateBy(x: offsetX, y: offsetY)
        context.scaleBy(x: scaleX, y: scaleY)

        if let box = textPreview {
            context.saveGState()
            context.setStrokeColor(UIColor.systemTeal.cgColor)
            context.setLineDash(phase: 0, lengths: [5, 3])
            context.stroke(box, width: 1.5 / scaleX)
            context.restoreGState()
        }
        if let highlightUntil {
            drawAudioHighlight(until: highlightUntil, context: context)
        }

        for highlightRect in searchHighlightRects {
            let path = UIBezierPath(
                roundedRect: highlightRect.insetBy(dx: -4, dy: -3), cornerRadius: 5)
            UIColor.systemYellow.withAlphaComponent(0.42).setFill()
            path.fill()
            UIColor.systemOrange.withAlphaComponent(0.85).setStroke()
            path.lineWidth = 1.6 / max(scaleX, 0.25)
            path.stroke()
        }

        if !livePoints.isEmpty, currentTool.isDrawingTool {
            let stroke = makeStroke(points: livePoints,
                                    tool: currentTool, settings: settings)
            StrokeRenderer.draw(stroke, context: context, includeGrain: false, cacheGeometry: false)
        }

        if let start = shapeStart, let current = shapeCurrent {
            let points = InkGeometry.shapePoints(
                kind: settings.shapeKind,
                from: start, to: current,
                roundedCorners: settings.shapeRoundedCorners
            )
            let stroke = makeShapeStroke(points: points,
                                         kind: settings.shapeKind,
                                         rounded: settings.shapeRoundedCorners,
                                         settings: settings)
            StrokeRenderer.draw(stroke, context: context, includeGrain: false, cacheGeometry: false)
        }

        if tapePoints.count > 1 {
            let tape = TapeAnnotation(
                points: tapePoints.map {
                    InkPoint(x: $0.x, y: $0.y, pressure: 0.5,
                             altitude: 1, azimuth: 0, time: 0)
                },
                width: settings.width(for: .tape),
                colorHex: settings.colorHex(for: .tape),
                layerID: activeLayerID)
            StrokeRenderer.drawTape(tape, context: context)
        }

        if isMovingSelection, let selection {
            context.saveGState()
            context.translateBy(x: moveOffset.x, y: moveOffset.y)
            drawSelectionContent(selection, context: context)
            context.restoreGState()
        }

        context.restoreGState()

        // Single-layer user freehand lasso outline (automatically closed when finished;
        // outer system bounding box is kept internal only and NOT drawn!).
        if lassoPolygon.count > 1 {
            let shiftX = isMovingSelection ? moveOffset.x : 0
            let shiftY = isMovingSelection ? moveOffset.y : 0
            context.saveGState()
            let path = CGMutablePath()
            let first = viewPoint(fromPage: CGPoint(x: lassoPolygon[0].x + shiftX,
                                                    y: lassoPolygon[0].y + shiftY))
            path.move(to: first)
            for point in lassoPolygon.dropFirst() {
                path.addLine(to: viewPoint(fromPage: CGPoint(x: point.x + shiftX,
                                                             y: point.y + shiftY)))
            }
            if !isDrawingLasso {
                path.closeSubpath()
                if let selection, !selection.isEmpty {
                    context.addPath(path)
                    context.setFillColor(UIColor.systemBlue.withAlphaComponent(0.05).cgColor)
                    context.fillPath()
                }
            }
            context.addPath(path)
            context.setStrokeColor(UIColor.systemBlue.cgColor)
            context.setLineWidth(1.6)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineDash(phase: 0, lengths: [6, 4])
            context.strokePath()
            context.restoreGState()
        }

        if let center = eraserCenter, currentTool == .eraser {
            let radius = CGFloat(settings.width(for: .eraser) / 2) * scaleX
            let viewCenter = viewPoint(fromPage: center)
            context.saveGState()
            context.setStrokeColor(UIColor.systemGray.cgColor)
            context.setFillColor(UIColor.systemGray.withAlphaComponent(0.10).cgColor)
            context.setLineWidth(1.2)
            let rect = CGRect(x: viewCenter.x - radius, y: viewCenter.y - radius,
                              width: radius * 2, height: radius * 2)
            context.fillEllipse(in: rect)
            context.strokeEllipse(in: rect)
            context.restoreGState()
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
                                in: visibleWorldRect,
                                context: context, includeGrain: false)
    }

    private func renderCache(scale: CGFloat) -> UIImage? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = isInfiniteWhiteboard
        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)
        var visible = content
        if cacheExcludingSelection, let selection {
            visible.strokes.removeAll { selection.strokeIDs.contains($0.id) }
            visible.texts.removeAll { selection.textIDs.contains($0.id) }
            visible.images.removeAll { selection.imageIDs.contains($0.id) }
            visible.tapes.removeAll { selection.tapeIDs.contains($0.id) }
        }
        let worldRect = visibleWorldRect
        return renderer.image { rendererContext in
            let context = rendererContext.cgContext
            if isInfiniteWhiteboard {
                UIColor.white.setFill()
                context.fill(bounds)
            }
            context.translateBy(x: offsetX, y: offsetY)
            context.scaleBy(x: scaleX, y: scaleY)
            StrokeRenderer.drawPage(
                template: template,
                content: visible,
                layers: layers,
                in: worldRect,
                cullRect: isInfiniteWhiteboard ? worldRect : nil,
                context: context
            )
        }
    }

    /// Incrementally draws a newly finished top-layer stroke onto `cachedImage` when possible
    /// so lifting the Pencil commits in < 0.5 ms with zero full-page re-rasterization or flicker.
    private func commitStrokeLocally(_ stroke: InkStroke) {
        let topLayer = layers.last(where: { $0.visible }) ?? layers.first
        let canIncrementalComposite = cachedImage != nil
            && cachedBoundsSize == bounds.size
            && stroke.tool != .highlighter
            && content.texts.isEmpty
            && content.tapes.isEmpty
            && (topLayer == nil || (topLayer!.id == (stroke.layerID ?? layers.first?.id) && abs(topLayer!.opacity - 1.0) < 0.001))

        if canIncrementalComposite, let existing = cachedImage {
            let targetScale = cachedScale > 0 ? cachedScale : computeTargetBackingScale()
            let format = UIGraphicsImageRendererFormat()
            format.scale = targetScale
            format.opaque = isInfiniteWhiteboard
            let updated = UIGraphicsImageRenderer(size: bounds.size, format: format).image { ctx in
                existing.draw(in: bounds)
                let cg = ctx.cgContext
                cg.translateBy(x: offsetX, y: offsetY)
                cg.scaleBy(x: scaleX, y: scaleY)
                StrokeRenderer.draw(stroke, context: cg, includeGrain: true)
            }
            content.strokes.append(stroke)
            cachedImage = updated
            setNeedsDisplay()
        } else {
            content.strokes.append(stroke)
            // content.didSet already invalidated cachedImage synchronously before livePoints clears!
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
            if settings.fingerDrawing { return true }
            // Allow finger tap/drag inside an active lasso selection to evoke toolbar or move elements!
            if settings.selectedTool == .lasso, selection != nil {
                let pt = pagePoint(from: touch.location(in: self))
                if hitTestsActiveSelection(pt) { return true }
            }
            return false
        default:
            return false
        }
    }

    private func recordPencilStartIfNeeded(_ touch: UITouch) {
        if touch.type == .pencil {
            activeTouchIsPencil = true
            Self.activePencilTouches += 1
            Self.lastPencilActivityUptime = ProcessInfo.processInfo.systemUptime
            onPencilActivity?()
        } else {
            activeTouchIsPencil = false
        }
    }

    private func recordPencilEndIfNeeded() {
        if activeTouchIsPencil {
            activeTouchIsPencil = false
            Self.activePencilTouches = max(0, Self.activePencilTouches - 1)
            Self.lastPencilActivityUptime = ProcessInfo.processInfo.systemUptime
            onPencilActivity?()
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        onPaneActivated?()
        if touches.contains(where: { $0.type == .pencil }) {
            Self.lastPencilActivityUptime = ProcessInfo.processInfo.systemUptime
            onPencilActivity?()
        }

        let settings = settingsProvider()
        guard activeTouch == nil else { return }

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
        cursor.path = nil
        activeTouch = touch
        let currentTool = settings.selectedTool
        lockedTool = currentTool
        recordPencilStartIfNeeded(touch)
        onTouchActiveChanged?(true)

        strokeStartTime = touch.timestamp
        lastMoveTime = touch.timestamp
        filterX.reset(); filterY.reset(); filterPressure.reset()
        livePoints = []
        previousEraserPoint = nil
        let point = pagePoint(from: touch.location(in: self))

        switch currentTool {
        case .eraser:
            isErasing = true
            onEraseBegan?(pageIndex)
            applyEraser(at: point, settings: settings)
        case .lasso:
            let viewLoc = touch.location(in: self)
            lassoTouchStartView = viewLoc
            lassoMaxViewTravel = 0
            if hitTestsActiveSelection(point) {
                isMovingSelection = true
                isPendingOutsideLasso = false
                isDrawingLasso = false
                moveStart = point
                moveOffset = .zero
                cacheExcludingSelection = true
                onSelectionDragActiveChanged?(true)
                invalidateCache()
            } else if selection != nil {
                // Defer clearing until we know whether this outside touch is a tap-to-cancel or a new lasso drag.
                isPendingOutsideLasso = true
                isDrawingLasso = false
                isMovingSelection = false
            } else {
                isPendingOutsideLasso = false
                isDrawingLasso = true
                lassoPolygon = [point]
            }
        case .text:
            break
        case .shape:
            shapeStart = point
            shapeCurrent = point
        case .tape:
            if let tape = tape(at: point), tapePoints.isEmpty {
                onTapeToggle?(pageIndex, tape.id)
                recordPencilEndIfNeeded()
                activeTouch = nil
                lockedTool = nil
                onTouchActiveChanged?(false)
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
        if active.type == .pencil {
            Self.lastPencilActivityUptime = ProcessInfo.processInfo.systemUptime
        }
        let settings = settingsProvider()
        let currentTool = lockedTool ?? settings.selectedTool
        lastMoveTime = active.timestamp
        let point = pagePoint(from: active.location(in: self))

        switch currentTool {
        case .eraser:
            let coalesced = event?.coalescedTouches(for: active) ?? [active]
            for touch in coalesced {
                applyEraser(at: pagePoint(from: touch.location(in: self)), settings: settings)
            }
        case .lasso:
            let viewLoc = active.location(in: self)
            let viewDist = hypot(viewLoc.x - lassoTouchStartView.x,
                                 viewLoc.y - lassoTouchStartView.y)
            lassoMaxViewTravel = max(lassoMaxViewTravel, viewDist)

            if isMovingSelection {
                moveOffset = CGPoint(x: point.x - moveStart.x, y: point.y - moveStart.y)
            } else if isPendingOutsideLasso {
                if lassoMaxViewTravel >= 8 {
                    // User dragged outside: replace old selection with a new lasso stroke.
                    isPendingOutsideLasso = false
                    selection = nil
                    onSelectionChanged?(nil)
                    isDrawingLasso = true
                    lassoPolygon = [pagePoint(from: lassoTouchStartView), point]
                }
            } else if isDrawingLasso {
                if settings.rectangularLasso {
                    updateRectangle(to: point)
                } else if let last = lassoPolygon.last,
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
        let currentTool = lockedTool ?? settings.selectedTool
        let point = pagePoint(from: active.location(in: self))

        switch currentTool {
        case .eraser:
            let coalesced = event?.coalescedTouches(for: active) ?? [active]
            for touch in coalesced {
                applyEraser(at: pagePoint(from: touch.location(in: self)), settings: settings)
            }
            onEraseEnded?(pageIndex, content)
        case .lasso:
            let viewLoc = active.location(in: self)
            lassoMaxViewTravel = max(
                lassoMaxViewTravel,
                hypot(viewLoc.x - lassoTouchStartView.x, viewLoc.y - lassoTouchStartView.y)
            )
            if isMovingSelection, var currentSelection = selection {
                onSelectionDragActiveChanged?(false)
                cacheExcludingSelection = false
                if lassoMaxViewTravel < 7 {
                    // Single tap INSIDE selection -> evoke the modification toolbar!
                    moveOffset = .zero
                    invalidateCache()
                    onSelectionTappedInside?()
                } else {
                    let dx = Double(moveOffset.x)
                    let dy = Double(moveOffset.y)
                    if abs(dx) > 0.5 || abs(dy) > 0.5 {
                        lassoPolygon = lassoPolygon.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                        currentSelection.bounds = currentSelection.bounds.offsetBy(dx: dx, dy: dy)
                        selection = currentSelection
                        onSelectionMoved?(pageIndex, currentSelection, dx, dy)
                    } else {
                        invalidateCache()
                    }
                }
            } else if isPendingOutsideLasso {
                // Single tap OUTSIDE selection -> cancel lasso selection!
                clearSelection()
            } else if isDrawingLasso {
                if settings.rectangularLasso { updateRectangle(to: point) }
                finishLasso()
            }
        case .text:
            onTextTap?(pageIndex, point)
        case .shape:
            if let start = shapeStart {
                let points = InkGeometry.shapePoints(
                    kind: settings.shapeKind,
                    from: start, to: point,
                    roundedCorners: settings.shapeRoundedCorners
                )
                if hypot(point.x - start.x, point.y - start.y) > 6 {
                    let stroke = makeShapeStroke(
                        points: points,
                        kind: settings.shapeKind,
                        rounded: settings.shapeRoundedCorners,
                        settings: settings
                    )
                    commitStrokeLocally(stroke)
                    onStrokeFinished?(pageIndex, stroke)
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
                    colorHex: settings.colorHex(for: .tape),
                    layerID: activeLayerID)
                content.tapes.append(tape)
                onTapeFinished?(pageIndex, tape)
            }
        case .hand:
            break
        default:
            append(touch: active, event: event, settings: settings)
            if !livePoints.isEmpty {
                var stroke = makeStroke(points: livePoints, tool: currentTool, settings: settings)
                let heldFor = active.timestamp - lastMoveTime
                if settings.shapeSnapEnabled, heldFor > 0.42,
                   currentTool != .highlighter,
                   let (recognizedKind, snapped) = InkGeometry.recognizedShape(
                       from: livePoints.map(\.cgPoint),
                       roundedCorners: settings.shapeRoundedCorners) {
                    stroke.tool = .shape
                    stroke.shapeKind = recognizedKind
                    stroke.shapeRoundedCorners = settings.shapeRoundedCorners
                    stroke.tipSharpness = 0
                    stroke.velocityThinning = false
                    stroke.points = snapped.map {
                        InkPoint(x: $0.x, y: $0.y, pressure: 0.6,
                                 altitude: 1, azimuth: 0, time: 0)
                    }
                }
                commitStrokeLocally(stroke)
                onStrokeFinished?(pageIndex, stroke)
            }
        }
        finishTouchSession()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let active = activeTouch, touches.contains(active) else { return }
        if isErasing {
            onEraseEnded?(pageIndex, content)
        }
        if isMovingSelection {
            onSelectionDragActiveChanged?(false)
        }
        cacheExcludingSelection = false
        invalidateCache()
        finishTouchSession()
    }

    private func finishTouchSession() {
        recordPencilEndIfNeeded()
        resetTouchState()
        onTouchActiveChanged?(false)
    }

    private func resetTouchState() {
        activeTouch = nil
        lockedTool = nil
        livePoints = []
        eraserCenter = nil
        previousEraserPoint = nil
        isErasing = false
        isDrawingLasso = false
        isPendingOutsideLasso = false
        isMovingSelection = false
        lassoMaxViewTravel = 0
        moveOffset = .zero
        shapeStart = nil
        shapeCurrent = nil
        tapePoints = []
        setNeedsDisplay()
    }

    private func updateRectangle(to p: CGPoint) {
        guard let a = lassoPolygon.first else { return }
        lassoPolygon = [a, CGPoint(x: p.x, y: a.y), p, CGPoint(x: a.x, y: p.y), a]
    }
    // MARK: Lasso (auto-closing start & end, accurate text/stroke/shape hit-testing)

    private func finishLasso() {
        guard lassoPolygon.count > 2 else {
            lassoPolygon = []
            return
        }
        // Automatically connect end point back to start point.
        lassoPolygon = InkGeometry.closedPolygon(lassoPolygon)

        var result = LassoSelection(pageIndex: pageIndex)
        var boxes: [CGRect] = []
        for stroke in content.strokes where isEditable(stroke.layerID) {
            if InkGeometry.polygonSelectsPolyline(lassoPolygon, points: stroke.points.map(\.cgPoint)) {
                result.strokeIDs.insert(stroke.id)
                boxes.append(InkGeometry.strokeBounds(stroke))
            }
        }
        for text in content.texts where isEditable(text.layerID) {
            let rect = StrokeRenderer.actualTextRect(text)
            if InkGeometry.polygonSelectsRect(lassoPolygon, rect: rect) {
                result.textIDs.insert(text.id)
                boxes.append(rect)
            }
        }
        for image in content.images where isEditable(image.layerID) {
            let rect = CGRect(x: image.x, y: image.y, width: image.width, height: image.height)
            if InkGeometry.polygonSelectsRect(lassoPolygon, rect: rect) {
                result.imageIDs.insert(image.id)
                boxes.append(rect)
            }
        }
        for tape in content.tapes where isEditable(tape.layerID) {
            if InkGeometry.polygonSelectsPolyline(lassoPolygon, points: tape.points.map(\.cgPoint)) {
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

    private func append(touch: UITouch, event: UIEvent?, settings: ToolSettings) {
        let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
        for sample in coalesced {
            if let last = livePoints.last, sample.timestamp - strokeStartTime <= last.time { continue }
            if let point = inkPoint(from: sample, settings: settings, filtered: true) {
                if let last = livePoints.last,
                   hypot(point.x - last.x, point.y - last.y) < 0.15 {
                    continue
                }
                livePoints.append(point)
            }
        }
    }

    private func inkPoint(from touch: UITouch, settings: ToolSettings, filtered: Bool) -> InkPoint? {
        let location = pagePoint(from: touch.preciseLocation(in: self))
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

    private func makeStroke(points: [InkPoint], tool: ToolKind, settings: ToolSettings) -> InkStroke {
        InkStroke(
            tool: tool,
            colorHex: settings.colorHex(for: tool),
            baseWidth: settings.width(for: tool),
            pressureSensitivity: settings.pressureSensitivity,
            nibAngleDegrees: nil, followsPencil: settings.followsPencil,
            tipSharpness: settings.tipSharpness,
            velocityThinning: settings.velocityThinning,
            points: points,
            layerID: activeLayerID,
            tiltShading: settings.tiltShading,
            minWidthFactor: settings.minWidthFactor,
            lineStyle: settings.lineStyle(for: tool)
        )
    }

    private func makeShapeStroke(points: [CGPoint], kind: ShapeKind, rounded: Bool,
                                 settings: ToolSettings) -> InkStroke {
        InkStroke(
            tool: .shape,
            colorHex: settings.colorHex(for: .shape),
            baseWidth: settings.width(for: .shape),
            pressureSensitivity: settings.pressureSensitivity,
            nibAngleDegrees: nil, followsPencil: settings.followsPencil,
            tipSharpness: 0,
            velocityThinning: false,
            points: points.map {
                InkPoint(x: $0.x, y: $0.y, pressure: 0.6,
                         altitude: 1, azimuth: 0, time: 0)
            },
            layerID: activeLayerID,
            tiltShading: settings.tiltShading,
            minWidthFactor: settings.minWidthFactor,
            shapeKind: kind,
            shapeRoundedCorners: rounded,
            lineStyle: settings.lineStyle(for: .shape)
        )
    }

    private func applyEraser(at center: CGPoint, settings: ToolSettings) {
        let prev = previousEraserPoint
        previousEraserPoint = center
        eraserCenter = center
        let radius = settings.width(for: .eraser) / 2

        // Erase per editable stroke in place so relative z-order with locked layers is preserved.
        var updated: [InkStroke] = []
        updated.reserveCapacity(strokes.count)
        for stroke in strokes {
            guard isEditable(stroke.layerID) else {
                updated.append(stroke)
                continue
            }
            let erased = EraserEngine.erasePath(
                strokes: [stroke],
                from: prev,
                to: center,
                radius: radius,
                mode: settings.eraserMode,
                highlighterOnly: settings.eraserHighlighterOnly
            )
            updated.append(contentsOf: erased)
        }
        var next = content
        next.strokes = updated
        if !settings.eraserHighlighterOnly {
            let start = prev ?? center
            next.tapes.removeAll { tape in
                guard isEditable(tape.layerID) else { return false }
                let reach = radius + tape.width / 2
                let pts = tape.points.map(\.cgPoint)
                if pts.contains(where: { BrushMath.distance(from: $0, toSegment: start, center) <= reach }) { return true }
                return zip(pts, pts.dropFirst()).contains { a, b in
                    InkGeometry.segmentsIntersect(start, center, a, b)
                    || BrushMath.distance(from: center, toSegment: a, b) <= reach
                    || BrushMath.distance(from: start, toSegment: a, b) <= reach
                }
            }
        }
        content = next
        setNeedsDisplay()
    }
}
