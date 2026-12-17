import UIKit

/// Per-page handwriting overlay. Pencil draws (finger scrolls unless finger
/// drawing is enabled), coalesced touches give full-rate samples and
/// predicted touches mask latency in the live preview only.
final class InkCanvasView: UIView {
    var pageIndex: Int = 0
    var pageSize: CGSize = CGSize(width: 595, height: 842)
    var template: PageTemplate = .none {
        didSet { if template != oldValue { invalidateCache() } }
    }
    var strokes: [InkStroke] = [] {
        didSet { invalidateCache() }
    }
    var settingsProvider: () -> ToolSettings = { ToolSettings() }

    var onStrokeFinished: ((Int, InkStroke) -> Void)?
    var onEraseBegan: ((Int) -> Void)?
    var onEraseEnded: ((Int, [InkStroke]) -> Void)?

    private var cachedImage: UIImage?
    private var cachedBoundsSize: CGSize = .zero

    private var activeTouch: UITouch?
    private var livePoints: [InkPoint] = []
    private var previewPoints: [InkPoint] = []
    private var strokeStartTime: TimeInterval = 0
    private var filterX = OneEuroFilter()
    private var filterY = OneEuroFilter()
    private var filterPressure = OneEuroFilter()
    private var eraserCenter: CGPoint?
    private var isErasing = false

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

    // MARK: Drawing

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }
        if cachedImage == nil {
            cachedImage = renderCache()
            cachedBoundsSize = bounds.size
        }
        cachedImage?.draw(in: bounds)

        let settings = settingsProvider()
        if !livePoints.isEmpty, settings.selectedTool.isDrawingTool {
            context.saveGState()
            context.scaleBy(x: scaleX, y: scaleY)
            let stroke = makeStroke(points: livePoints + previewPoints, settings: settings)
            StrokeRenderer.draw(stroke, context: context, includeGrain: false)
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

    private func renderCache() -> UIImage? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(UIScreen.main.scale, 2)
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)
        return renderer.image { rendererContext in
            let context = rendererContext.cgContext
            context.scaleBy(x: scaleX, y: scaleY)
            StrokeRenderer.drawPage(
                template: template,
                strokes: strokes,
                in: CGRect(origin: .zero, size: pageSize),
                context: context
            )
        }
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
        guard settings.selectedTool != .hand, activeTouch == nil,
              let touch = touches.first(where: { accepts($0, settings: settings) }) else { return }
        activeTouch = touch
        strokeStartTime = touch.timestamp
        filterX.reset(); filterY.reset(); filterPressure.reset()
        livePoints = []
        previewPoints = []

        if settings.selectedTool == .eraser {
            isErasing = true
            onEraseBegan?(pageIndex)
            applyEraser(at: pagePoint(from: touch.location(in: self)), settings: settings)
        } else {
            append(touch: touch, event: event, settings: settings)
        }
        setNeedsDisplay()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let active = activeTouch, touches.contains(active) else { return }
        let settings = settingsProvider()
        if isErasing {
            let coalesced = event?.coalescedTouches(for: active) ?? [active]
            for touch in coalesced {
                applyEraser(at: pagePoint(from: touch.location(in: self)), settings: settings)
            }
        } else {
            append(touch: active, event: event, settings: settings)
        }
        setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let active = activeTouch, touches.contains(active) else { return }
        let settings = settingsProvider()
        if isErasing {
            onEraseEnded?(pageIndex, strokes)
        } else {
            append(touch: active, event: event, settings: settings, includePredicted: false)
            if !livePoints.isEmpty {
                onStrokeFinished?(pageIndex, makeStroke(points: livePoints, settings: settings))
            }
        }
        resetTouchState()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if isErasing {
            onEraseEnded?(pageIndex, strokes)
        }
        resetTouchState()
    }

    private func resetTouchState() {
        activeTouch = nil
        livePoints = []
        previewPoints = []
        eraserCenter = nil
        isErasing = false
        setNeedsDisplay()
    }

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

    private func applyEraser(at center: CGPoint, settings: ToolSettings) {
        eraserCenter = center
        let radius = settings.width(for: .eraser) / 2
        strokes = EraserEngine.erase(
            strokes: strokes,
            center: center,
            radius: radius,
            mode: settings.eraserMode,
            highlighterOnly: settings.eraserHighlighterOnly
        )
        setNeedsDisplay()
    }
}
