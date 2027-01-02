import PDFKit
import Combine
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
#if targetEnvironment(simulator)
import PDFKit
#endif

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
    enum RegionAction: String, CaseIterable { case copy = "拷贝", paste = "粘贴", screenshot = "截图" }
    var regionActions: [RegionAction]? { isEmpty ? RegionAction.allCases : nil }
}

/// Per-page or infinite-whiteboard handwriting canvas.
/// - Pencil draws (finger pans/zooms unless finger drawing is enabled).
/// - Synchronous local commit eliminates post-stroke flicker.
/// - Locked per-touch tool keeps squeeze-to-eraser active until Pencil lifts.
/// - Dynamic backing scale keeps zoomed-in strokes razor sharp.
final class InkCanvasView: UIView, UITextViewDelegate {
    private var night = false
    private var appliedNightGray: Int = -1
    private var paperView: NightPDF?
    func applyPaper(_ enabled: Bool, page: PDFPage? = nil) {
        let grayByte = NightPaper.floorByte
        guard night != enabled || (enabled && appliedNightGray != grayByte) || (enabled && paperView == nil && page?.pageRef != nil) else { return }
        let onlyGrayChanged = (night == enabled && enabled && paperView != nil)
        night = enabled
        appliedNightGray = grayByte
        backgroundColor = enabled ? NightPaper.backgroundUIColor : .clear
        if onlyGrayChanged {
            paperView?.refreshGray()
        } else {
            paperView?.removeFromSuperview()
            paperView = nil
            if enabled, let ref = page?.pageRef {
                let view = NightPDF(ref,frame:bounds.isEmpty ? CGRect(origin:.zero,size:pageSize) : bounds)
                view.layer.zPosition = -20
                insertSubview(view,at:0)
                paperView = view
            }
        }
        updateSeamHairlineLayer()
        invalidateSelectionDragCaches()
        clearNavigationLayer()
        invalidateCache()
    }

    /// Global Apple Pencil activity tracker used by palm rejection across scroll/zoom gestures.
    private static let activePencils = NSHashTable<UITouch>.weakObjects()
    static var lastPencilActivityUptime: TimeInterval = 0

    static var isPencilRecentlyActive: Bool {
        activePencils.allObjects.contains { $0.phase != .ended && $0.phase != .cancelled }
    }

    var pageIndex: Int = 0
    /// Monotonic revision synced from `EditorViewModel.pageRevision(for:)` for O(1) SwiftUI diffing.
    var appliedContentRevision: UInt64 = .max
    weak var pdfPage: PDFPage? {
        didSet {
            if pdfPage !== oldValue {
                smartHighlightAnchorTokenRange = nil
                lastSmartHighlightRange = nil
            }
        }
    }
    var canCachePage: Bool { selection == nil && inlineText == nil && pdfSelectedLineRects.isEmpty }
    var pageSize: CGSize = CGSize(width: 595, height: 842)

    // Infinite whiteboard camera parameters (viewPoint = worldPoint * whiteboardZoom + cameraOffset).
    var isInfiniteWhiteboard: Bool = false {
        didSet { if isInfiniteWhiteboard != oldValue { invalidateCache() } }
    }
    var cameraOffset: CGPoint = .zero {
        didSet { if !changingCamera && cameraOffset != oldValue { cameraChanged() } }
    }
    var whiteboardZoom: CGFloat = 1.0 {
        didSet { if !changingCamera && whiteboardZoom != oldValue { cameraChanged() } }
    }
    private var changingCamera = false
    var isBoardPinching = false
    weak var centerButton:UIButton?
    private func updateCenterButton() {
        guard let button = centerButton, !bounds.isEmpty else { return }
        let threshold = min(bounds.width,bounds.height) * 0.28
        let hidden = hypot(cameraOffset.x-bounds.midX,cameraOffset.y-bounds.midY) < threshold
        if hidden != button.isHidden { button.isHidden = hidden }
    }
    func setCamera(zoom: CGFloat, offset: CGPoint) {
        guard zoom != whiteboardZoom || offset != cameraOffset else { return }
        changingCamera = true
        whiteboardZoom = zoom
        cameraOffset = offset
        changingCamera = false
        cameraChanged()
    }
    /// Advances whiteboard inertial glide inside the caller's CADisplayLink tick,
    /// rendering immediately on the current VSync without bouncing through a second CADisplayLink.
    func stepWhiteboardGlide(to offset: CGPoint) {
        guard offset != cameraOffset else { return }
        changingCamera = true
        cameraOffset = offset
        changingCamera = false
        cameraChanged(fromDisplayLink: true)
    }
    // Only pan an image at its original pixel density and world scale.
    private var lastBoardPreview: (UIImage,CGRect,CGFloat)?
    private var navigationImage: UIImage?
    private var navigationWorld = CGRect.null
    private var navigationZoom: CGFloat = 1
    private let navigationLayer = CALayer()

    // Move or GPU-scale the cached bitmap in Core Animation during BOTH pan and pinch (< 0.15ms/frame).
    // Only re-enter CPU draw(_:) when pan leaves the buffered world region.
    private func positionNavigationLayer() -> Bool {
        guard isNavigatingWhiteboard, !hasActiveTouch, searchHighlightRects.isEmpty,
              let image = navigationImage?.cgImage else { return false }
        let density = surface.contentScaleFactor
        if !isBoardPinching {
            guard navigationWorld.contains(visibleWorldRect),
                  abs(scaleX - navigationZoom) < 0.0001,
                  navigationImage?.scale == density else { return false }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            navigationLayer.contents = image
            var frame = viewRect(fromPage: navigationWorld)
            frame.origin.x = (frame.origin.x * density).rounded() / density
            frame.origin.y = (frame.origin.y * density).rounded() / density
            frame.size = CGSize(width: CGFloat(image.width) / density, height: CGFloat(image.height) / density)
            navigationLayer.contentsScale = density
            navigationLayer.frame = frame
            CATransaction.commit()
            return true
        }
        // Active pinch: pure GPU transform on existing Retina snapshot — zero main-thread stroke redraw!
        let frame = viewRect(fromPage: navigationWorld)
        guard frame.width.isFinite, frame.height.isFinite, frame.width > 1, frame.height > 1 else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        navigationLayer.contents = image
        navigationLayer.contentsScale = navigationImage?.scale ?? density
        navigationLayer.frame = frame
        CATransaction.commit()
        return true
    }

    private func cameraChanged(fromDisplayLink: Bool = false) {
        syncTrails()
        updateCenterButton()
        dismissPaste()
        if usesMetalWhiteboard {
            if isNavigatingWhiteboard, let screen = window?.screen {
                InkDiagnostics.shared.viewportChanged(screen: screen, board: true, zoom: scaleX)
            }
            if let gpu = gpuInk, gpu.hasQueuedOrActiveStrokes {
                let density = window?.screen.scale ?? UIScreen.main.scale
                gpu.updateViewport(area: bounds, density: density, origin: CGPoint(x: offsetX, y: offsetY), sx: scaleX, sy: scaleY)
            }
            renderMetalWhiteboard(fromDisplayLink: fromDisplayLink)
            if isNavigatingWhiteboard {
                if let editor = inlineText {
                    repositionTextChromeDuringNavigation(editor)
                }
                return
            }
            if selection != nil { updateOutline() }
            if isMovingSelection && handle == nil && dragLayer.contents != nil && !dragLayerBasePageArea.isNull {
                translateDrag(moveOffset)
            }
            if let editor = inlineText { positionText(editor) }
            return
        }
        if isNavigatingWhiteboard {
            if let screen = window?.screen {
                InkDiagnostics.shared.viewportChanged(screen: screen, board: true, zoom: scaleX)
            }
            if !positionNavigationLayer() { requestInkDisplay() }
        } else { invalidateCache() }
        if isNavigatingWhiteboard {
            if let editor = inlineText {
                repositionTextChromeDuringNavigation(editor)
            }
            return
        }
        if selection != nil { updateOutline() }
        if isMovingSelection && handle == nil && dragLayer.contents != nil && !dragLayerBasePageArea.isNull {
            translateDrag(moveOffset)
        }
        if let editor = inlineText { positionText(editor) }
    }

    var isNavigatingWhiteboard: Bool = false {
        didSet {
            guard oldValue != isNavigatingWhiteboard else { return }
            if isNavigatingWhiteboard { stopPencilUpdates(); textModel?.isSelectionToolbarVisible = false }
            // Keep text box floating bar visible during pan & zoom; only hide resize handles when locked.
            if isNavigatingWhiteboard {
                if let touch = activeTouch, touch.type == .direct, lockedTool == .lasso {
                    let wasShapeEdit = isShapeVertexEditMode
                    touchesCancelled([touch], with: nil)
                    if let selection { adoptSelection(selection, enterShapeVertexEdit: wasShapeEdit) }
                }
                for part in [outline, selectionFrame, knobs, rotationIcon] as [CALayer] { part.isHidden = true }
            }
            if usesMetalWhiteboard {
                if !isNavigatingWhiteboard && oldValue {
                    outline.isHidden = false
                    updateOutline()
                    if let editor = inlineText { positionText(editor) }
                }
                renderMetalWhiteboard()
                return
            }
            if !isNavigatingWhiteboard && oldValue {
                outline.isHidden = false
                updateOutline()
                if let editor = inlineText { positionText(editor) }
                let preview = navigationImage.map { ($0, navigationWorld, navigationZoom) }
                let viewport = visibleWorldRect
                let zoomMatched = preview.map { abs($0.2 - scaleX) < 0.0001 } ?? false
                invalidateCache(keepCells: true)
                lastBoardPreview = preview
                // Hand off the exact native-density pan buffer without a second synchronous vector pass.
                if let (image, world, zoom) = preview, zoomMatched, world.contains(viewport),
                   image.scale == surface.contentScaleFactor, let source = image.cgImage {
                    let pixels = zoom * image.scale
                    let crop = CGRect(x: ((viewport.minX - world.minX) * pixels).rounded(),
                                      y: ((viewport.minY - world.minY) * pixels).rounded(),
                                      width: (surface.bounds.width * image.scale).rounded(),
                                      height: (surface.bounds.height * image.scale).rounded())
                    if let part = source.cropping(to: crop), CGFloat(part.width) == crop.width,
                       CGFloat(part.height) == crop.height {
                        cachedImage = UIImage(cgImage: part, scale: image.scale, orientation: .up)
                        cachedScale = image.scale
                        cachedBoundsSize = bounds.size
                        clearNavigationLayer()
                    }
                } else if !zoomMatched && preview != nil {
                    // Pinch ended at a new zoom: keep GPU snapshot visible for 1 frame while crisp tiles rasterize off-main!
                    scheduleAsyncBoardRefresh()
                }
            } else {
                if let (image, world, zoom) = lastBoardPreview, world.contains(visibleWorldRect),
                   abs(scaleX - zoom) < 0.0001, image.scale == surface.contentScaleFactor {
                    navigationImage = image
                    navigationWorld = world
                    navigationZoom = zoom
                } else if let current = cachedImage, cachedBoundsSize == bounds.size, bounds.width > 1, bounds.height > 1 {
                    // Instantly promote the already-rendered viewport bitmap onto GPU navigationLayer (0.05ms, zero redraw!).
                    navigationImage = current
                    navigationWorld = visibleWorldRect
                    navigationZoom = scaleX
                }
                lastBoardPreview = nil
                if !positionNavigationLayer() {
                    requestInkDisplay()
                }
                if !isBoardPinching {
                    prepareBoardPreview()
                }
            }
        }
    }

    /// Current PDF zoom factor applied to visible pages so strokes re-rasterize at crisp Retina DPI.
    private(set) var zoomRenderScale: CGFloat = 1.0

    var template: PageTemplate = .none {
        didSet {
            if template != oldValue {
                if paperStyle.template != template { paperStyle.template = template }
                invalidateCache()
            }
        }
    }
    var paperStyle: PaperStyle = PaperStyle() {
        didSet {
            if paperStyle != oldValue {
                invalidateSelectionDragCaches()
                if template != paperStyle.template { template = paperStyle.template }
                invalidateCache()
            }
        }
    }
    var searchHighlightRects: [CGRect] = [] {
        didSet {
            if searchHighlightRects != oldValue {
                if usesMetalWhiteboard { renderMetalWhiteboard() } else { requestInkDisplay() }
            }
        }
    }
    var layers: [InkLayer] = [] {
        didSet {
            if layers != oldValue {
                invalidateSelectionDragCaches()
                invalidateCache()
            }
        }
    }
    var activeLayerID: UUID?
    private var contentRevision: UInt64 = 0
    private var lastAppendedRevision: UInt64 = 0
    private var lastAppendedStrokeID: UUID?
    var content: PageContent = PageContent() {
        didSet {
            replayIntervals = nil
            if !appendingInk { viewportIndex = nil }
            if appendingInk || content != oldValue {
                contentRevision &+= 1
                if appendingInk,
                   content.strokes.count == oldValue.strokes.count + 1,
                   content.images.count == oldValue.images.count,
                   content.texts.count == oldValue.texts.count,
                   content.tapes.count == oldValue.tapes.count {
                    lastAppendedRevision = contentRevision
                    lastAppendedStrokeID = content.strokes.last?.id
                } else {
                    lastAppendedStrokeID = nil
                }
                if !appendingInk, let gpu = gpuInk, !gpu.queuedStrokeIDs.isEmpty {
                    let valid = Set(content.strokes.map(\.id)).union(crossPageOverflow.flatMap { $0.strokes.map(\.id) })
                    gpu.pruneQueuedStrokes(keeping: valid)
                }
                if !applyingLocalSelectionTranslation {
                    invalidateSelectionDragCaches(keepExcludedBackdrop: keepExcludedBackdropOnNextContentSet)
                }
                keepExcludedBackdropOnNextContentSet = false
                if !isErasing && !appendingInk { invalidateCache() }
            } else if !isErasing && !appendingInk {
                switch selectionCommitState {
                case .awaitingContentChange, .awaitingCurrentRender:
                    selectionCommitState = .awaitingCurrentRender
                    invalidateCache()
                default:
                    break
                }
            }
        }
    }
    var strokes: [InkStroke] {
        get { content.strokes }
        set { content.strokes = newValue }
    }
    var settingsProvider: () -> ToolSettings = { ToolSettings() }
    private var replaySubscription: AnyCancellable?
    weak var replayAudio: AudioService? {
        didSet {
            guard oldValue !== replayAudio else { return }
            replayIntervals = nil
            replaySubscription = replayAudio?.replay.sink { [weak self] frame in
                guard let self else { return }
                if self.replayFrame?.start != frame?.start && self.intervalStart != frame?.start {
                    self.intervalStart = frame?.start
                    self.replayIntervals = nil
                }
                // Pages without synchronized handwriting keep their normal backing.
                if let frame, !self.intervals(for: frame).isEmpty {
                    self.replayFrame = frame
                } else if self.replayFrame != nil { self.replayFrame = nil }
            }
            if replayAudio == nil { replayFrame = nil }
        }
    }

    private struct ReplayInterval {
        let start, end, latestEnd: Double
        let strokeIndex: Int
    }
    private var replayIntervals: [ReplayInterval]?

    private func intervals(for frame: InkReplay) -> [ReplayInterval] {
        if let replayIntervals { return replayIntervals }
        var times: [(start: Double, index: Int)] = []
        for (index, stroke) in content.strokes.enumerated() {
            if let t = frame.offset(stroke) { times.append((t,index)) }
        }
        times.sort { $0.start < $1.start }
        var latest = 0.0
        var result = [ReplayInterval]()
        for item in times {
            let end = item.start + (content.strokes[item.index].points.last?.time ?? 0)
            latest = max(latest, end)
            result.append(ReplayInterval(start:item.start, end:end, latestEnd:latest, strokeIndex:item.index))
        }
        replayIntervals = result
        return result
    }

    private var intervalStart: Date?

    private var replayFrame: InkReplay? {
        didSet {
            guard let old = oldValue, let frame = replayFrame, old.start == frame.start else {
                replayIntervals = nil
                invalidateCache()
                return
            }
            guard window != nil else { return }
            let low = min(old.elapsed, frame.elapsed), high = max(old.elapsed, frame.elapsed)
            var dirty = CGRect.null
            let entries = intervals(for: frame)
            var left = 0, right = entries.count
            while left < right {
                let mid = (left + right) / 2
                if entries[mid].latestEnd < low { left = mid + 1 } else { right = mid }
            }
            for entry in entries[left...] {
                if entry.start > high { break }
                if entry.end < low { continue }
                let stroke = content.strokes[entry.strokeIndex]
                dirty = dirty.union(viewRect(fromPage: InkGeometry.strokeBounds(stroke)))
            }
            if !dirty.isNull {
                if usesMetalWhiteboard { renderMetalWhiteboard() }
                else { requestInkDisplay(dirty.insetBy(dx: -6, dy: -6)) }
            }
        }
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
    var onCrossPageSelectionMoved: ((Int, Int, LassoSelection, Double, Double, [CGPoint], Bool, Any?, CGRect?) -> Void)?
    var onTextEditingStateChanged: (() -> Void)?
    var onCrossPageTextTap: ((Int, CGPoint, UUID) -> Void)?

    var onTapeFinished: ((Int, TapeAnnotation) -> Void)?
    var onCrossPageTapesFinished: (([(Int, TapeAnnotation)]) -> Void)?
    var onTapeToggle: ((Int, UUID) -> Void)?
    private var lastTapeToggleAt: CFTimeInterval = 0
    private func toggleTapeDebounced(_ tapeID: UUID, onPage targetPage: Int? = nil) {
        let now = CACurrentMediaTime()
        guard now - lastTapeToggleAt > 0.16 else { return }
        lastTapeToggleAt = now
        onTapeToggle?(targetPage ?? pageIndex, tapeID)
    }
    /// Subtle under-ink page divider shown at y=0 in seamless vertical PDF mode (always underneath ink).
    var showTopSeamHairline: Bool = false {
        didSet {
            guard showTopSeamHairline != oldValue else { return }
            updateSeamHairlineLayer()
        }
    }
    private let seamHairlineLayer = CALayer()
    private func updateSeamHairlineLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let visible = showTopSeamHairline && !isInfiniteWhiteboard && bounds.width > 0
        seamHairlineLayer.isHidden = !visible
        if visible {
            // 1.0pt page-space hairline anchored strictly inside `y >= 0` of this page (zPosition = -1,
            // strictly above NightPDF paperView at -20 and strictly beneath staticInkLayer/ink at >= 0),
            // so elevating either page during cross-page lasso/drag NEVER covers half the line or alters gap width!
            let lineH = max(1.0 / max(zoomRenderScale, 1.0), 1.0 * max(scaleY, 0.5))
            seamHairlineLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: lineH)
            let darkSurface = night || paperStyle.isDarkBackground
            seamHairlineLayer.backgroundColor = (darkSurface
                ? UIColor.white.withAlphaComponent(0.28)
                : UIColor.black.withAlphaComponent(0.145)).cgColor
        }
        CATransaction.commit()
    }
    /// Cross-page writing, tape, laser & erasing hooks wired by PDFCanvasView.Coordinator.
    var onCrossPageLookup: ((CGPoint, InkCanvasView) -> (pageIndex: Int, pagePoint: CGPoint, canvas: InkCanvasView)?)?
    var onCrossPageNeighbors: ((InkCanvasView) -> [InkCanvasView])?
    var onConsolidateCrossPageLasso: ((Int, LassoSelection, [(sourcePage: Int, selection: LassoSelection, dx: Double, dy: Double)]) -> LassoSelection)?
    var onHoverErasePreviewChanged: ((Set<UUID>, Set<UUID>, Set<UUID>) -> Void)?
    var onCrossPageStrokesFinished: (([(Int, InkStroke)]) -> Void)?
    var onCrossPageErasePoint: ((Int, CGPoint?, CGPoint, ToolSettings, Bool) -> Void)?
    var onLocalEraseModified: ((Int) -> Void)?
    var onCrossPageEraseEnded: (() -> Void)?
    var onCrossPageSmartHighlightChanged: ((Int, CGPoint, CGPoint, InkCanvasView) -> Void)?
    var onCrossPageSmartHighlightEnded: ((Int, CGPoint, CGPoint, InkCanvasView) -> Void)?
    var onCrossPageSmartHighlightCancelled: (() -> Void)?
    private var crossPageSegments: [Int: [[InkPoint]]] = [:]
    private var activeCrossPage: Int?
    private var crossPageCanvases: [Int: InkCanvasView] = [:]
    private var spilloverStrokes: [InkStroke] = []
    private var spilloverUsesGPU = false
    private var spilloverActiveFirstPoint: CGPoint?
    private var spilloverActiveStroke: InkStroke?
    private var spilloverCompletedCount = 0
    private var sealedSpilloverStrokeIDs = Set<UUID>()
    func setSpilloverPreview(active: InkStroke?, completed: [InkStroke]) {
        let hadCPU = !spilloverStrokes.isEmpty
        var cpuList = completed
        var renderedActiveOnGPU = false
        let activeFirst = active?.points.first?.cgPoint
        // Reset MetalLiveInkView whenever a brand-new spillover segment begins (e.g. re-entry across page seam)
        // so committed GPU vertices from an earlier segment NEVER connect to the new segment!
        let segmentSwitched: Bool = {
            if completed.count != spilloverCompletedCount { return true }
            switch (activeFirst, spilloverActiveFirstPoint) {
            case (.some(let a), .some(let b)):
                return hypot(a.x - b.x, a.y - b.y) > 0.5
            case (.none, .none):
                return false
            default:
                return true
            }
        }()
        if segmentSwitched && spilloverUsesGPU {
            gpuInk?.cancelActiveStroke()
            spilloverUsesGPU = false
        }
        spilloverActiveFirstPoint = activeFirst
        spilloverActiveStroke = active
        spilloverCompletedCount = completed.count
        if let active, !active.points.isEmpty,
           !cpuOnly, window != nil,
           [.aeroPen, .calligraphyBrush, .fountainPen, .ballpoint, .highlighter, .inkFeather].contains(active.tool),
           (active.lineStyle == nil || active.lineStyle == .uniform || active.lineStyle == .variable) {
            if gpuInk == nil {
                let view = MetalLiveInkView()
                view.isHidden = true
                view.isOpaque = false
                view.isUserInteractionEnabled = false
                insertSubview(view, aboveSubview: surface)
                view.fallback = { [weak self] in self?.useSoftwareInk() }
                gpuInk = view
            }
            let area = usesMetalWhiteboard ? bounds : (surface.bounds.isEmpty ? bounds : surface.bounds)
            let density = usesMetalWhiteboard ? (window?.screen.scale ?? UIScreen.main.scale) : surface.contentScaleFactor
            let activeOpacity = CGFloat(layers.first(where: { $0.id == active.layerID })?.opacity ?? 1.0)
            renderedActiveOnGPU = gpuInk?.update(
                NightPaper.stroke(active, night),
                predictions: [],
                area: area,
                density: density,
                origin: CGPoint(x: offsetX, y: offsetY),
                sx: scaleX,
                sy: scaleY,
                layerOpacity: activeOpacity
            ) == true
        }
        if !renderedActiveOnGPU {
            if spilloverUsesGPU {
                gpuInk?.cancelActiveStroke()
                spilloverUsesGPU = false
            }
            if let active, !active.points.isEmpty {
                cpuList.append(active)
            }
        } else {
            spilloverUsesGPU = true
        }
        let cpuChanged = (cpuList.count != spilloverStrokes.count) ||
            (cpuList.last?.points.count != spilloverStrokes.last?.points.count)
        spilloverStrokes = cpuList
        if cpuChanged || (hadCPU && cpuList.isEmpty) {
            requestInkDisplay()
        }
    }
    func clearSpilloverPreview() {
        spilloverActiveFirstPoint = nil
        spilloverActiveStroke = nil
        spilloverCompletedCount = 0
        if !sealedSpilloverStrokeIDs.isEmpty {
            gpuInk?.retireStrokes(sealedSpilloverStrokeIDs)
            sealedSpilloverStrokeIDs.removeAll()
        }
        if spilloverUsesGPU {
            gpuInk?.cancelActiveStroke()
            spilloverUsesGPU = false
        }
        if !spilloverStrokes.isEmpty {
            spilloverStrokes.removeAll()
            requestInkDisplay()
        }
    }

    /// Clips a continuous filtered `InkPoint` polyline strictly into contiguous in-bounds runs `minY <= y <= maxY`,
    /// interpolating exact crossing points at `minY` and `maxY` so re-entries never connect across a page gap.
    private static func clipPointsToYRange(_ pts: [InkPoint], minY: Double, maxY: Double) -> [[InkPoint]] {
        guard !pts.isEmpty, maxY > minY else { return [] }
        @inline(__always)
        func inside(_ p: InkPoint) -> Bool { p.y >= minY && p.y <= maxY }
        @inline(__always)
        func interp(_ a: InkPoint, _ b: InkPoint, targetY: Double) -> InkPoint {
            let denom = b.y - a.y
            let t = abs(denom) > 1e-6 ? BrushMath.clamp((targetY - a.y) / denom, 0, 1) : 0.5
            return InkPoint(
                x: a.x + (b.x - a.x) * t,
                y: targetY,
                pressure: a.pressure + (b.pressure - a.pressure) * t,
                altitude: a.altitude + (b.altitude - a.altitude) * t,
                azimuth: a.azimuth + (b.azimuth - a.azimuth) * t,
                time: a.time + (b.time - a.time) * t
            )
        }
        var result: [[InkPoint]] = []
        var current: [InkPoint] = []
        for i in 0..<pts.count {
            let p = pts[i]
            let pIn = inside(p)
            if i > 0 {
                let prev = pts[i - 1]
                let prevIn = inside(prev)
                if prevIn && !pIn {
                    let edgeY = p.y < minY ? minY : maxY
                    current.append(interp(prev, p, targetY: edgeY))
                    if !current.isEmpty { result.append(current); current = [] }
                    continue
                } else if !prevIn && pIn {
                    let edgeY = prev.y < minY ? minY : maxY
                    current = [interp(prev, p, targetY: edgeY), p]
                    continue
                } else if !prevIn && !pIn {
                    // Single fast segment crossing completely through [minY, maxY]
                    if prev.y < minY && p.y > maxY {
                        result.append([interp(prev, p, targetY: minY), interp(prev, p, targetY: maxY)])
                    } else if prev.y > maxY && p.y < minY {
                        result.append([interp(prev, p, targetY: maxY), interp(prev, p, targetY: minY)])
                    }
                    continue
                }
            }
            if pIn {
                current.append(p)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// Projects `self`'s continuous points directly into `target`'s exact page coordinates via a single
    /// affine mapping without chopping at page bounds (zero offset, zero severed strokes, zero seam hooks).
    private func projectedPoints(from points: [InkPoint], into target: InkCanvasView) -> [InkPoint] {
        guard !points.isEmpty else { return [] }
        let p0 = target.pagePoint(from: convert(viewPoint(fromPage: .zero), to: target))
        let px = target.pagePoint(from: convert(viewPoint(fromPage: CGPoint(x: 100, y: 0)), to: target))
        let py = target.pagePoint(from: convert(viewPoint(fromPage: CGPoint(x: 0, y: 100)), to: target))
        let ox = Double(p0.x), oy = Double(p0.y)
        let sx = Double(px.x - p0.x) / 100.0
        let sy = Double(py.y - p0.y) / 100.0
        var projected: [InkPoint] = []
        projected.reserveCapacity(points.count)
        for pt in points {
            projected.append(InkPoint(
                x: ox + pt.x * sx,
                y: oy + pt.y * sy,
                pressure: pt.pressure,
                altitude: pt.altitude,
                azimuth: pt.azimuth,
                time: pt.time
            ))
        }
        return projected
    }

    private func projectedInBoundsRuns(from points: [InkPoint], into target: InkCanvasView) -> [[InkPoint]] {
        let projected = projectedPoints(from: points, into: target)
        return Self.clipPointsToYRange(projected, minY: 0, maxY: Double(target.pageSize.height))
    }
    func setSpilloverStroke(_ stroke: InkStroke?) {
        if let stroke {
            setSpilloverPreview(active: stroke, completed: [])
        } else {
            clearSpilloverPreview()
        }
    }
    private var crossPageTapeSamples: [Int: [InkPoint]] = [:]
    private var crossPageTapeCanvases: [Int: InkCanvasView] = [:]
    private var spilloverTape: TapeAnnotation?
    private var clearSpilloverOnNextStaticRender = false
    func setSpilloverTape(_ tape: TapeAnnotation?) {
        if tape != nil { clearSpilloverOnNextStaticRender = false }
        spilloverTape = tape
        requestInkDisplay()
    }
    func deferSpilloverClearUntilStaticRender() {
        if spilloverUsesGPU, let active = spilloverActiveStroke, let gpu = gpuInk {
            let area = usesMetalWhiteboard ? bounds : (surface.bounds.isEmpty ? bounds : surface.bounds)
            let density = usesMetalWhiteboard ? (window?.screen.scale ?? UIScreen.main.scale) : surface.contentScaleFactor
            let activeOpacity = CGFloat(layers.first(where: { $0.id == active.layerID })?.opacity ?? 1.0)
            if gpu.sealActiveStroke(
                id: active.id,
                finalStroke: NightPaper.stroke(active, night),
                area: area,
                density: density,
                origin: CGPoint(x: offsetX, y: offsetY),
                sx: scaleX,
                sy: scaleY,
                layerOpacity: activeOpacity
            ) {
                sealedSpilloverStrokeIDs.insert(active.id)
            }
            spilloverUsesGPU = false
            spilloverActiveStroke = nil
        }
        clearSpilloverOnNextStaticRender = true
    }
    private var crossPageLaserCanvases: [Int: InkCanvasView] = [:]
    private var fadingCrossPageLaserCanvases: [Int: InkCanvasView] = [:]

    /// All content (strokes, tapes, images, shapes & text boxes) owned by an adjacent PDF page
    /// that crosses the seamless page boundary onto this page.
    struct CrossPageOverflowSlice: Equatable {
        let sourcePage: Int
        let offset: CGPoint
        let images: [ImageAnnotation]
        let strokes: [InkStroke]
        let texts: [TextAnnotation]
        let tapes: [TapeAnnotation]
    }
    /// Height (in page points) of the bottom seamless page gap bridged by seam-crossing objects/ink.
    /// Keeps the seam strictly on the bottom layer so images, shapes, text boxes & strokes are never cut by the seam.
    var bottomSeamBridgeHeight: CGFloat = 0 {
        didSet {
            if abs(bottomSeamBridgeHeight - oldValue) > 0.05 {
                invalidateCache()
            }
        }
    }
    /// True while this canvas is actively painting a live drag layer or editing a shape vertex (used to hide neighbor overflow).
    var isActivelyDraggingSelection: Bool {
        cacheExcludingSelection && (!dragLayer.isHidden || pendingDragReveal || activeShapeVertexIndex != nil)
    }
    private(set) var crossPageOverflow: [CrossPageOverflowSlice] = []
    func setCrossPageOverflow(_ slices: [CrossPageOverflowSlice], immediateEraseRefresh: Bool = false) {
        guard crossPageOverflow != slices else { return }
        crossPageOverflow = slices
        if immediateEraseRefresh && !isInfiniteWhiteboard && window != nil {
            let worldRect = CGRect(origin: .zero, size: pageSize)
            let wasErasing = isErasing
            let patched = patchPDFEraseBitmap(damagePageRect: worldRect, fullRedraw: true)
            if !wasErasing {
                eraseBitmapContext = nil
            }
            if patched { return }
        }
        invalidateCache()
    }
    func liveErasedContentSnapshot() -> PageContent {
        guard isErasing, let eraseGrid, eraseGrid.changed else { return content }
        var snapshot = content
        snapshot.strokes = eraseGrid.finalStrokes()
        return snapshot
    }
    func refreshEraseOverflowImmediate() {
        guard !isInfiniteWhiteboard, window != nil, !bounds.isEmpty else { return }
        if isErasing {
            let worldRect = CGRect(origin: .zero, size: pageSize)
            _ = patchPDFEraseBitmap(damagePageRect: worldRect, fullRedraw: true)
        } else {
            invalidateCache()
        }
    }
    private func drawCrossPageOverflow(
        _ slices: [CrossPageOverflowSlice],
        layers: [InkLayer],
        night: Bool,
        dimmedStrokeIDs: Set<UUID> = [],
        dimmedFillStrokeIDs: Set<UUID> = [],
        dimmedTapeIDs: Set<UUID> = [],
        highlighterStacking: Bool = true,
        highlighterBlendMode: HighlighterBlendMode = .auto,
        context: CGContext
    ) {
        guard !slices.isEmpty else { return }
        let hlBlend = highlighterBlendMode.cgBlendMode(darkSurface: night)
        let dimStrokes = dimmedStrokeIDs
        let dimFills = dimmedFillStrokeIDs
        let dimTapes = dimmedTapeIDs
        let effectiveLayers = layers.isEmpty ? [InkLayer(name: "图层 1")] : layers
        let layerMap = Dictionary(uniqueKeysWithValues: effectiveLayers.map { ($0.id, $0) })
        let fallbackLayer = effectiveLayers[0]
        func layerFor(_ id: UUID?) -> InkLayer {
            if let id, let found = layerMap[id] { return found }
            return fallbackLayer
        }
        for slice in slices {
            let nightSlice = NightPaper.page(
                PageContent(strokes: slice.strokes, texts: slice.texts, images: slice.images, tapes: slice.tapes),
                night
            )
            context.saveGState()
            context.translateBy(x: slice.offset.x, y: slice.offset.y)
            for img in nightSlice.images where img.aboveContent != true {
                let lyr = layerFor(img.layerID)
                guard lyr.visible else { continue }
                context.saveGState()
                context.setAlpha(CGFloat(lyr.opacity))
                StrokeRenderer.drawImage(img, context: context)
                context.restoreGState()
            }
            if !highlighterStacking {
                var hlRun: [(InkStroke, CGFloat)] = []
                var hlHex = ""
                var hlOp = 0.0
                func flushOverflowHL() {
                    guard !hlRun.isEmpty else { return }
                    let lyrOp = hlRun[0].1
                    context.saveGState()
                    context.setBlendMode(hlBlend)
                    context.setAlpha(lyrOp * CGFloat(hlOp))
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                    for (raw, _) in hlRun {
                        var opaque = raw
                        opaque.highlighterOpacity = 1.0
                        StrokeRenderer.draw(opaque, context: context, includeGrain: false, cacheGeometry: false, preferSprites: true)
                    }
                    context.endTransparencyLayer()
                    context.restoreGState()
                    hlRun.removeAll(keepingCapacity: true)
                }
                for s in nightSlice.strokes where s.tool == .highlighter {
                    let lyr = layerFor(s.layerID)
                    guard lyr.visible else { continue }
                    let dimmed = dimStrokes.contains(s.id)
                    let op = BrushMath.clamp(s.highlighterOpacity ?? 0.38, 0.05, 1.0)
                    if !dimmed && s.shapeFilled != true {
                        let keyHex = s.colorHex.uppercased()
                        if !hlRun.isEmpty && (keyHex != hlHex || abs(op - hlOp) > 0.005 || abs(CGFloat(lyr.opacity) - hlRun[0].1) > 0.005) {
                            flushOverflowHL()
                        }
                        if hlRun.isEmpty { hlHex = keyHex; hlOp = op }
                        hlRun.append((s, CGFloat(lyr.opacity)))
                    } else {
                        flushOverflowHL()
                        let needsLayer = dimmed && s.shapeFilled == true
                        context.saveGState()
                        context.setBlendMode(hlBlend)
                        context.setAlpha(CGFloat(lyr.opacity) * (dimmed ? 0.20 : 1.0))
                        if needsLayer {
                            let pad: CGFloat = max(12.0, s.baseWidth * 2.0)
                            context.beginTransparencyLayer(in: InkGeometry.strokeBounds(s).insetBy(dx: -pad, dy: -pad), auxiliaryInfo: nil)
                        }
                        let dimmedFill = !dimmed && s.shapeFilled == true && dimFills.contains(s.id)
                        StrokeRenderer.draw(s, context: context, includeGrain: false, preferSprites: true, fillAlphaScale: dimmedFill ? 0.20 : 1.0, highlighterBlendMode: hlBlend)
                        if needsLayer { context.endTransparencyLayer() }
                        context.restoreGState()
                    }
                }
                flushOverflowHL()
            } else {
                for s in nightSlice.strokes where s.tool == .highlighter {
                    let lyr = layerFor(s.layerID)
                    guard lyr.visible else { continue }
                    let dimmed = dimStrokes.contains(s.id)
                    let needsLayer = dimmed && s.shapeFilled == true
                    context.saveGState()
                    context.setBlendMode(hlBlend)
                    context.setAlpha(CGFloat(lyr.opacity) * (dimmed ? 0.20 : 1.0))
                    if needsLayer {
                        let pad: CGFloat = max(12.0, s.baseWidth * 2.0)
                        context.beginTransparencyLayer(in: InkGeometry.strokeBounds(s).insetBy(dx: -pad, dy: -pad), auxiliaryInfo: nil)
                    }
                    let dimmedFill = !dimmed && s.shapeFilled == true && dimFills.contains(s.id)
                    StrokeRenderer.draw(s, context: context, includeGrain: false, preferSprites: true, fillAlphaScale: dimmedFill ? 0.20 : 1.0, highlighterBlendMode: hlBlend)
                    if needsLayer { context.endTransparencyLayer() }
                    context.restoreGState()
                }
            }
            for s in nightSlice.strokes where s.tool != .highlighter {
                let lyr = layerFor(s.layerID)
                guard lyr.visible else { continue }
                let dimmed = dimStrokes.contains(s.id)
                let needsLayer = dimmed && (s.tool == .pencil || s.shapeFilled == true)
                context.saveGState()
                if dimmed {
                    context.setAlpha(CGFloat(lyr.opacity) * 0.20)
                    if needsLayer {
                        let pad: CGFloat = max(12.0, s.baseWidth * 2.0)
                        context.beginTransparencyLayer(in: InkGeometry.strokeBounds(s).insetBy(dx: -pad, dy: -pad), auxiliaryInfo: nil)
                    }
                } else {
                    context.setAlpha(CGFloat(lyr.opacity))
                }
                let dimmedFill = !dimmed && s.shapeFilled == true && dimFills.contains(s.id)
                if s.tool == .pencil, s.shapeFilled != true, [7, 8, 9, 11].contains(s.inkVersion ?? 0) {
                    StrokeRenderer.drawDust(s, context: context, opacity: dimmed ? 1.0 : CGFloat(lyr.opacity), preferSprites: true)
                } else {
                    StrokeRenderer.draw(s, context: context, includeGrain: true, preferSprites: true, fillAlphaScale: dimmedFill ? 0.20 : 1.0)
                }
                if needsLayer { context.endTransparencyLayer() }
                context.restoreGState()
            }
            for text in nightSlice.texts {
                let lyr = layerFor(text.layerID)
                guard lyr.visible else { continue }
                context.saveGState()
                context.setAlpha(CGFloat(lyr.opacity))
                StrokeRenderer.drawText(text, context: context)
                context.restoreGState()
            }
            for tape in nightSlice.tapes where layerFor(tape.layerID).visible {
                let lyr = layerFor(tape.layerID)
                let dimmed = dimTapes.contains(tape.id)
                context.saveGState()
                context.setAlpha(CGFloat(lyr.opacity) * (dimmed ? 0.20 : 1.0))
                if dimmed {
                    let pad = max(14.0, tape.width * 1.5)
                    let tRect = InkGeometry.bounds(of: tape.points.map(\.cgPoint)).insetBy(dx: -pad, dy: -pad)
                    context.beginTransparencyLayer(in: tRect, auxiliaryInfo: nil)
                }
                StrokeRenderer.drawTape(tape, context: context)
                if dimmed { context.endTransparencyLayer() }
                context.restoreGState()
            }
            for img in nightSlice.images where img.aboveContent == true {
                let lyr = layerFor(img.layerID)
                guard lyr.visible else { continue }
                context.saveGState()
                context.setAlpha(CGFloat(lyr.opacity))
                StrokeRenderer.drawImage(img, context: context)
                context.restoreGState()
            }
            context.restoreGState()
        }
    }
    func clearEraserCursor() {
        eraserCenter = nil
        updateEraserCursorLayer(center: nil, settings: nil)
    }

    @discardableResult
    func applyExternalEraser(from prevPoint: CGPoint?, to point: CGPoint, settings: ToolSettings, allowCrossPageForward: Bool = false, showCursor: Bool = true) -> Bool {
        if !isErasing {
            isErasing = true
            seamBridgeLayer.isHidden = true
            eraseGrid = EraseGrid(strokes)
            onEraseBegan?(pageIndex)
        }
        if let prevPoint {
            previousEraserPoint = prevPoint
        }
        let result = applyEraser(at: point, settings: settings, allowCrossPageForward: allowCrossPageForward, showCursor: showCursor)
        return result.modified
    }
    func finishExternalEraser() {
        guard isErasing else { return }
        if let eraseGrid, eraseGrid.changed { content.strokes = eraseGrid.finalStrokes() }
        onEraseEnded?(pageIndex, content)
        isErasing = false
        eraseBitmapContext = nil
        eraseGrid = nil
        eraserCenter = nil
        previousEraserPoint = nil
        externalCrossErasePrevPoints.removeAll()
        updateEraserCursorLayer(center: nil, settings: nil)
        invalidateCache()
    }

    private var cachedImage: UIImage?
    // The PDFKit overlay stays page sized for hit testing. Only the visible
    // window (plus a pan margin) gets a Retina backing store.
    private final class Surface: UIView {
        weak var owner: InkCanvasView?
        override func draw(_ rect: CGRect) {
            owner?.paintInk(rect)
        }
    }
    private let surface = Surface(frame: .zero)

    private func requestInkDisplay(_ rect: CGRect? = nil) {
        if let rect {
            let damage = rect.intersection(surface.bounds)
            if !damage.isNull { surface.setNeedsDisplay(damage) }
        } else { surface.setNeedsDisplay() }
    }

    private var cachedBoundsSize: CGSize = .zero
    private var cachedScale: CGFloat = 0
    private var cacheExcludingSelection = false
    private var activeDragEffectiveSelection: LassoSelection? = nil
    private var deferShapePreviewClear = false
    private var editingShapeInitialBounds: CGRect = .zero

    private var editableLayerIDSet: Set<UUID> {
        guard let active = layers.first(where: { $0.id == activeLayerID }) ?? layers.last,
              active.visible && !active.locked else {
            return []
        }
        return [active.id]
    }

    private var suppressedEmptyLayerErase = false

    private func hasErasableContentOnActiveLayer(settings: ToolSettings) -> Bool {
        let strokeErasable: (InkStroke) -> Bool = { s in
            self.isEditable(s.layerID)
                && (!settings.eraserHighlighterOnly
                    || s.tool == .highlighter
                    || (s.shapeFilled == true && s.effectiveFillTool == .highlighter))
        }
        if content.strokes.contains(where: strokeErasable) { return true }
        if !settings.eraserHighlighterOnly && content.tapes.contains(where: { isEditable($0.layerID) }) {
            return true
        }
        if content.pdfMarkups.contains(where: { isEditable($0.layerID) && (!settings.eraserHighlighterOnly || $0.hasHighlight) }) {
            return true
        }
        for slice in crossPageOverflow {
            if slice.strokes.contains(where: strokeErasable) { return true }
            if !settings.eraserHighlighterOnly && slice.tapes.contains(where: { isEditable($0.layerID) }) {
                return true
            }
        }
        return false
    }

    private func effectiveSelection(for sel: LassoSelection) -> LassoSelection {
        if textModel?.shouldSuppressOverlaidCompanions(for: sel) == true { return sel }
        return content.selectionWithOverlaidContent(for: sel, editableLayerIDs: editableLayerIDSet, defaultLayerID: layers.first?.id)
    }

    private var currentExcludedSelection: LassoSelection? {
        guard cacheExcludingSelection else { return nil }
        if let active = activeDragEffectiveSelection { return active }
        guard let selection else { return nil }
        return effectiveSelection(for: selection)
    }

    private var activeTouch: UITouch?
    private var activeTouchIsPencil = false
    /// Tool locked for the entire duration of `activeTouch` so releasing Pencil Pro squeeze mid-erase never aborts erasing.
    private var lockedTool: ToolKind?
    private var gpuInk: MetalLiveInkView?
    private var metalBoard: MetalWhiteboardView?
    private let staticInkLayer = CALayer()
    private let seamBridgeLayer = CALayer()
    private let eraserCursorLayer = CAShapeLayer()
    private static let pdfRenderQueue = DispatchQueue(label: "com.lou.inkpage.pdfInk", qos: .userInitiated, attributes: .concurrent)
    private let pageRenderQueue = DispatchQueue(label: "com.lou.inkpage.pageInk", qos: .userInitiated)
    private let dragPrewarmQueue = DispatchQueue(label: "com.lou.inkpage.dragPrewarm", qos: .userInitiated)
    private let pdfRenderGenLock = NSLock()
    private var latestPDFRenderGeneration = 0

    private struct CachedDragSnapshot {
        let strokeIDs: Set<UUID>
        let textIDs: Set<UUID>
        let imageIDs: Set<UUID>
        let tapeIDs: Set<UUID>
        let night: Bool
        let layers: [InkLayer]
        let scaleKey: Int
        let areaSize: CGSize
        let image: CGImage

        func matches(_ sel: LassoSelection, night: Bool, layers: [InkLayer], scaleKey: Int, areaSize: CGSize) -> Bool {
            strokeIDs == sel.strokeIDs
                && textIDs == sel.textIDs
                && imageIDs == sel.imageIDs
                && tapeIDs == sel.tapeIDs
                && self.night == night
                && self.layers == layers
                && abs(self.scaleKey - scaleKey) <= max(5, scaleKey / 20)
                && abs(self.areaSize.width - areaSize.width) < 1.5
                && abs(self.areaSize.height - areaSize.height) < 1.5
        }
    }

    private struct CachedExcludedBackdrop {
        let strokeIDs: Set<UUID>
        let textIDs: Set<UUID>
        let imageIDs: Set<UUID>
        let tapeIDs: Set<UUID>
        let night: Bool
        let layers: [InkLayer]
        let paperStyle: PaperStyle
        let area: CGRect
        let scale: CGFloat
        let image: CGImage

        func matches(_ sel: LassoSelection, night: Bool, layers: [InkLayer], paperStyle: PaperStyle, area: CGRect, scale: CGFloat) -> Bool {
            strokeIDs == sel.strokeIDs
                && textIDs == sel.textIDs
                && imageIDs == sel.imageIDs
                && tapeIDs == sel.tapeIDs
                && self.night == night
                && self.layers == layers
                && self.paperStyle == paperStyle
                && abs(self.area.origin.x - area.origin.x) < 0.5
                && abs(self.area.origin.y - area.origin.y) < 0.5
                && abs(self.area.width - area.width) < 0.5
                && abs(self.area.height - area.height) < 0.5
                && abs(self.scale - scale) < 0.02
        }
    }

    private var cachedDragSnapshot: CachedDragSnapshot?
    private var cachedExcludedBackdrop: CachedExcludedBackdrop?
    private var selectionPrewarmToken = 0
    private var applyingLocalSelectionTranslation = false
    private var keepExcludedBackdropOnNextContentSet = false
    private var pendingDragReveal = false
    private var pendingShapePreviewReveal = false

    private func invalidateSelectionDragCaches(keepExcludedBackdrop: Bool = false) {
        selectionPrewarmToken &+= 1
        cachedDragSnapshot = nil
        if !keepExcludedBackdrop {
            cachedExcludedBackdrop = nil
        }
    }

    @discardableResult
    private func bumpPDFRenderGeneration() -> Int {
        pdfRenderGeneration &+= 1
        pendingStaticInkCommit = nil
        let gen = pdfRenderGeneration
        pdfRenderGenLock.lock()
        latestPDFRenderGeneration = gen
        pdfRenderGenLock.unlock()
        return gen
    }

    private func isPDFRenderGenerationCurrent(_ gen: Int) -> Bool {
        pdfRenderGenLock.lock()
        let current = (latestPDFRenderGeneration == gen)
        pdfRenderGenLock.unlock()
        return current
    }

    private enum SelectionCommitState {
        case none
        case awaitingContentChange(baselineRevision: UInt64)
        case awaitingCurrentRender
        case awaitingRender(Int)
    }

    private var pdfRenderGeneration = 0
    private var pdfAsyncRenderInFlight = false
    private var awaitingAsyncPDFCommit = false
    private var pendingStaticInkCommit: (gen: Int, apply: () -> Void)?
    private var selectionCommitState: SelectionCommitState = .none

    private var hasDeferredSelectionCommit: Bool {
        if case .none = selectionCommitState { return false }
        return true
    }

    private func clearDeferredDragPreview() {
        guard hasDeferredSelectionCommit else { return }
        cancelActiveDragPreview()
    }

    private var needsPersistentCrossPageElevation: Bool {
        guard !isInfiniteWhiteboard else { return false }
        if inlineText != nil { return true }
        if let sel = selection, !isDrawingLasso, lassoPolygon.count > 1 {
            let minX: CGFloat = 14
            let maxX: CGFloat = max(minX, pageSize.width - 14)
            let minY: CGFloat = 14
            // Account for corner knobs and bottom rotation handle (+74pt below selection box)
            let maxY: CGFloat = max(minY, pageSize.height - 82)
            if lassoPolygon.contains(where: { $0.x < minX || $0.x > maxX || $0.y < minY || $0.y > maxY }) {
                return true
            }
            if !sel.bounds.isNull && !sel.bounds.isEmpty {
                if sel.bounds.minX < minX || sel.bounds.maxX > maxX || sel.bounds.minY < minY || sel.bounds.maxY > maxY {
                    return true
                }
            }
        }
        return false
    }

    private func forceClearShapePreviewLayer() {
        deferShapePreviewClear = false
        pendingShapePreviewReveal = false
        guard shapePreviewLayer.path != nil || shapePreviewLayer.fillColor != nil || shapePreviewLayer.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapePreviewLayer.path = nil
        shapePreviewLayer.fillColor = nil
        shapePreviewLayer.isHidden = false
        CATransaction.commit()
    }

    // MARK: - Intent-Aware 60/120Hz Selection-Drag Edge Auto-Scroll

    private var autoScrollLink: CADisplayLink?
    private var autoScrollLastTick: CFTimeInterval = 0
    private var autoScrollWindowPoint: CGPoint = .zero
    private var autoScrollDragStartWindowY: CGFloat = 0
    private var autoScrollZoneEntryWindowY: CGFloat?
    private var autoScrollZoneEnterTime: CFTimeInterval = 0
    private var autoScrollPeakPushWindowY: CGFloat = 0
    private var autoScrollDirection: Int = 0 // -1 = up, 0 = idle, +1 = down
    private var autoScrollIntentConfirmed = false
    private var autoScrollVelocityY: CGFloat = 0 // screen pt/sec (smoothed)
    private var autoScrollIsTextBox = false

    private func beginSelectionAutoScrollTracking(windowPoint: CGPoint, isTextBox: Bool = false) {
        stopSelectionAutoScroll()
        autoScrollWindowPoint = windowPoint
        autoScrollDragStartWindowY = windowPoint.y
        autoScrollZoneEntryWindowY = nil
        autoScrollZoneEnterTime = 0
        autoScrollPeakPushWindowY = windowPoint.y
        autoScrollDirection = 0
        autoScrollIntentConfirmed = false
        autoScrollVelocityY = 0
        autoScrollIsTextBox = isTextBox
    }

    private func updateSelectionAutoScrollTracking(windowPoint: CGPoint) {
        guard let win = window else {
            stopSelectionAutoScroll()
            return
        }
        autoScrollWindowPoint = windowPoint
        let viewportInWin: CGRect
        let topZone: CGFloat
        let bottomZone: CGFloat
        if let sv = enclosingPDFScrollView() {
            viewportInWin = sv.convert(sv.bounds, to: win)
            topZone = max(86, sv.safeAreaInsets.top + 68)
            bottomZone = max(86, sv.safeAreaInsets.bottom + 64)
        } else if isInfiniteWhiteboard {
            viewportInWin = convert(bounds, to: win)
            topZone = max(86, safeAreaInsets.top + 68)
            bottomZone = max(86, safeAreaInsets.bottom + 64)
        } else {
            stopSelectionAutoScroll()
            return
        }
        guard viewportInWin.height > topZone + bottomZone + 40 else {
            stopSelectionAutoScroll()
            return
        }

        let distTop = windowPoint.y - viewportInWin.minY
        let distBottom = viewportInWin.maxY - windowPoint.y
        let newDir: Int
        if distBottom < bottomZone {
            newDir = 1
        } else if distTop < topZone {
            newDir = -1
        } else {
            newDir = 0
        }

        let now = CACurrentMediaTime()
        if newDir == 0 {
            autoScrollDirection = 0
            autoScrollZoneEntryWindowY = nil
            autoScrollIntentConfirmed = false
            // Keep link running briefly to coast velocity smoothly to 0 if already scrolling.
            if abs(autoScrollVelocityY) < 4 {
                stopSelectionAutoScroll()
            }
            return
        }

        if newDir != autoScrollDirection {
            autoScrollDirection = newDir
            autoScrollZoneEntryWindowY = windowPoint.y
            autoScrollZoneEnterTime = now
            autoScrollPeakPushWindowY = windowPoint.y
            autoScrollIntentConfirmed = false
        } else {
            // Update deepest push into the edge zone; detect inward pull-back immediately!
            if newDir > 0 {
                if windowPoint.y > autoScrollPeakPushWindowY {
                    autoScrollPeakPushWindowY = windowPoint.y
                } else if autoScrollPeakPushWindowY - windowPoint.y > 14 {
                    autoScrollIntentConfirmed = false
                    autoScrollZoneEntryWindowY = windowPoint.y
                    autoScrollZoneEnterTime = now
                    autoScrollPeakPushWindowY = windowPoint.y
                }
            } else {
                if windowPoint.y < autoScrollPeakPushWindowY {
                    autoScrollPeakPushWindowY = windowPoint.y
                } else if windowPoint.y - autoScrollPeakPushWindowY > 14 {
                    autoScrollIntentConfirmed = false
                    autoScrollZoneEntryWindowY = windowPoint.y
                    autoScrollZoneEnterTime = now
                    autoScrollPeakPushWindowY = windowPoint.y
                }
            }
        }

        // Strict intent detection: require clear directional movement toward the edge
        // AND either active outward push >= 10pt inside the zone OR deliberate dwell >= 0.16s!
        let totalDirectionalDrag = (windowPoint.y - autoScrollDragStartWindowY) * CGFloat(newDir)
        let pushPastEntry = (windowPoint.y - (autoScrollZoneEntryWindowY ?? windowPoint.y)) * CGFloat(newDir)
        let depthIntoZone = newDir > 0 ? max(0, bottomZone - distBottom) : max(0, topZone - distTop)
        let dwell = now - autoScrollZoneEnterTime
        if !autoScrollIntentConfirmed {
            let approachedTowardEdge = totalDirectionalDrag >= 14 || pushPastEntry >= 10
            let confirmedPush = pushPastEntry >= 12
            let confirmedDwell = dwell >= 0.16 && depthIntoZone >= 16
            if approachedTowardEdge && (confirmedPush || confirmedDwell) {
                autoScrollIntentConfirmed = true
            }
        }

        if autoScrollLink == nil && (autoScrollIntentConfirmed || abs(autoScrollVelocityY) >= 4 || autoScrollDirection != 0) {
            let link = CADisplayLink(target: self, selector: #selector(handleSelectionAutoScrollTick(_:)))
            let hz = Float(window?.screen.maximumFramesPerSecond ?? 60)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, hz), maximum: hz, preferred: hz)
            link.add(to: .main, forMode: .common)
            autoScrollLink = link
            autoScrollLastTick = now
        }
    }

    private func stopSelectionAutoScroll() {
        autoScrollLink?.invalidate()
        autoScrollLink = nil
        autoScrollDirection = 0
        autoScrollZoneEntryWindowY = nil
        autoScrollIntentConfirmed = false
        autoScrollVelocityY = 0
        autoScrollIsTextBox = false
    }

    @objc private func handleSelectionAutoScrollTick(_ link: CADisplayLink) {
        let now = link.timestamp > 0 ? link.timestamp : CACurrentMediaTime()
        let dt = CGFloat(min(max(now - autoScrollLastTick, 1.0 / 240.0), 1.0 / 20.0))
        autoScrollLastTick = now

        let activeDragValid = autoScrollIsTextBox
            ? (isDraggingTextBox && inlineText != nil)
            : (isMovingSelection && handle == nil && activeTouch != nil)
        guard activeDragValid, let win = window else {
            stopSelectionAutoScroll()
            return
        }

        let viewportInWin: CGRect
        let topZone: CGFloat
        let bottomZone: CGFloat
        let pdfScroll = enclosingPDFScrollView()
        if let sv = pdfScroll {
            viewportInWin = sv.convert(sv.bounds, to: win)
            topZone = max(86, sv.safeAreaInsets.top + 68)
            bottomZone = max(86, sv.safeAreaInsets.bottom + 64)
        } else if isInfiniteWhiteboard {
            viewportInWin = convert(bounds, to: win)
            topZone = max(86, safeAreaInsets.top + 68)
            bottomZone = max(86, safeAreaInsets.bottom + 64)
        } else {
            stopSelectionAutoScroll()
            return
        }

        // Re-check dwell intent inside the tick so holding steady inside the hot-zone triggers smoothly even without new touch samples!
        let distTop = autoScrollWindowPoint.y - viewportInWin.minY
        let distBottom = viewportInWin.maxY - autoScrollWindowPoint.y
        if !autoScrollIntentConfirmed && autoScrollDirection != 0 {
            let totalDir = (autoScrollWindowPoint.y - autoScrollDragStartWindowY) * CGFloat(autoScrollDirection)
            let pushPast = (autoScrollWindowPoint.y - (autoScrollZoneEntryWindowY ?? autoScrollWindowPoint.y)) * CGFloat(autoScrollDirection)
            let depth = autoScrollDirection > 0 ? max(0, bottomZone - distBottom) : max(0, topZone - distTop)
            let dwell = CACurrentMediaTime() - autoScrollZoneEnterTime
            if (totalDir >= 14 || pushPast >= 10) && (pushPast >= 12 || (dwell >= 0.16 && depth >= 16)) {
                autoScrollIntentConfirmed = true
            }
        }

        var targetSpeed: CGFloat = 0
        if autoScrollIntentConfirmed && autoScrollDirection != 0 {
            let zoneLen = autoScrollDirection > 0 ? bottomZone : topZone
            let distEdge = autoScrollDirection > 0 ? distBottom : distTop
            let t = min(CGFloat(1), max(CGFloat(0), (zoneLen - distEdge) / max(1, zoneLen)))
            // Smooth quadratic-cubic speed ramp: gentle 115 pt/s near threshold up to 780 pt/s near screen edge.
            targetSpeed = (115.0 + 665.0 * pow(t, 2.15)) * CGFloat(autoScrollDirection)
        }

        // Frame-rate-independent exponential velocity smoothing (silky ease-in & ease-out!).
        let smoothRate: CGFloat = targetSpeed == 0 ? 20.0 : 12.0
        let alpha = 1.0 - exp(-dt * smoothRate)
        autoScrollVelocityY += (targetSpeed - autoScrollVelocityY) * alpha
        if targetSpeed == 0 && abs(autoScrollVelocityY) < 4.0 {
            autoScrollVelocityY = 0
            if autoScrollDirection == 0 { stopSelectionAutoScroll() }
            return
        }

        let stepScreenY = autoScrollVelocityY * dt
        guard abs(stepScreenY) > 0.05 else { return }

        if let sv = pdfScroll {
            let minY = -sv.adjustedContentInset.top
            let maxY = max(minY, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
            let oldY = sv.contentOffset.y
            let nextY = min(max(oldY + stepScreenY, minY), maxY)
            let applied = nextY - oldY
            guard abs(applied) > 0.05 else {
                autoScrollVelocityY = 0
                return
            }
            sv.contentOffset.y = nextY
            if autoScrollIsTextBox, let editor = inlineText {
                let pageDeltaY = applied / max(scaleY * max(zoomRenderScale, 0.01), 0.001)
                if var box = dragBox {
                    box.origin.y += pageDeltaY
                    dragBox = box
                }
                textOrigin.y += pageDeltaY
                clearAlignmentGuides()
                positionText(editor)
            } else {
                // Re-project window touch point into scrolled canvas so dragged selection stays locked 0.0px under finger/Pencil!
                let liveViewPt = convert(autoScrollWindowPoint, from: win)
                let livePagePt = pagePoint(from: liveViewPt)
                moveOffset = CGPoint(x: livePagePt.x - moveStart.x, y: livePagePt.y - moveStart.y)
                clearAlignmentGuides()
                translateDrag(moveOffset)
            }
        } else if isInfiniteWhiteboard {
            let nextCam = CGPoint(x: cameraOffset.x, y: cameraOffset.y - stepScreenY)
            setCamera(zoom: whiteboardZoom, offset: nextCam)
            if autoScrollIsTextBox, let editor = inlineText {
                let pageDeltaY = stepScreenY / max(scaleY, 0.001)
                if var box = dragBox {
                    box.origin.y += pageDeltaY
                    dragBox = box
                }
                textOrigin.y += pageDeltaY
                clearAlignmentGuides()
                positionText(editor)
            } else {
                let liveViewPt = convert(autoScrollWindowPoint, from: win)
                let livePagePt = pagePoint(from: liveViewPt)
                moveOffset = CGPoint(x: livePagePt.x - moveStart.x, y: livePagePt.y - moveStart.y)
                clearAlignmentGuides()
                translateDrag(moveOffset)
            }
        }
    }

    private func cancelActiveDragPreview() {
        selectionCommitState = .none
        pendingDragReveal = false
        pendingShapePreviewReveal = false
        setCrossPageElevation(needsPersistentCrossPageElevation)
        let hadDeferredShape = deferShapePreviewClear
        deferShapePreviewClear = false
        let hasStaleShape = hadDeferredShape || shapePreviewLayer.path != nil || shapePreviewLayer.fillColor != nil || shapePreviewLayer.isHidden
        dragLayerBasePageArea = .null
        guard dragLayer.contents != nil || !dragLayer.isHidden || hasStaleShape else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if hasStaleShape {
            shapePreviewLayer.path = nil
            shapePreviewLayer.fillColor = nil
        }
        shapePreviewLayer.isHidden = false
        dragLayer.removeAllAnimations()
        dragLayer.isHidden = true
        dragLayer.contents = nil
        dragLayer.setAffineTransform(.identity)
        CATransaction.commit()
    }
    private var awaitingMetalHandoff = false
    private var awaitingSurfaceHandoff = false
    private var handoffCPUStroke: InkStroke?
    private var pendingTapes: [TapeAnnotation] = []
    private var gpuHandoffToken: UInt64 = 0
    private var staticInkReady = false

    private final class PreloadedPDFInk {
        let revision: UInt64
        let image: CGImage
        let pageSize: CGSize
        let scale: CGFloat
        let night: Bool
        init(revision: UInt64, image: CGImage, pageSize: CGSize, scale: CGFloat, night: Bool) {
            self.revision = revision
            self.image = image
            self.pageSize = pageSize
            self.scale = scale
            self.night = night
        }
    }

    private static let preloadedPDFInkCache: NSCache<NSString, PreloadedPDFInk> = {
        let c = NSCache<NSString, PreloadedPDFInk>()
        c.countLimit = 8
        c.totalCostLimit = 96 * 1024 * 1024
        return c
    }()
    private static var preloadInFlight: Set<String> = []
    private static let preloadLock = NSLock()

    private static func preloadCacheKey(noteID: UUID, pageIndex: Int, night: Bool) -> String {
        "\(noteID.uuidString)#\(pageIndex)#\(night ? 1 : 0)"
    }

    static func preloadPDFPageInk(
        noteID: UUID,
        pageIndex: Int,
        revision: UInt64,
        pageSize: CGSize,
        content: PageContent,
        template: PageTemplate,
        paperStyle: PaperStyle? = nil,
        layers: [InkLayer],
        night: Bool,
        scale: CGFloat
    ) {
        let style = paperStyle ?? PaperStyle(template: template)
        guard pageSize.width > 1, pageSize.height > 1 else { return }
        guard !content.isEmpty || style.template != .none || !style.isDefaultWhiteBackground else { return }
        let keyStr = preloadCacheKey(noteID: noteID, pageIndex: pageIndex, night: night)
        let nsKey = keyStr as NSString
        if let existing = preloadedPDFInkCache.object(forKey: nsKey),
           existing.revision == revision,
           existing.pageSize == pageSize,
           existing.night == night,
           abs(existing.scale - scale) < 0.25 {
            return
        }
        preloadLock.lock()
        let alreadyRunning = !preloadInFlight.insert(keyStr).inserted
        preloadLock.unlock()
        if alreadyRunning { return }

        let targetScale = min(max(scale, 1.0), 3.0)
        let pxW = max(1, min(3072, Int(ceil(pageSize.width * targetScale))))
        let pxH = max(1, min(3072, Int(ceil(pageSize.height * targetScale))))
        let effScaleX = CGFloat(pxW) / pageSize.width
        let effScaleY = CGFloat(pxH) / pageSize.height
        let worldRect = CGRect(origin: .zero, size: pageSize)

        pdfRenderQueue.async {
            defer {
                preloadLock.lock()
                preloadInFlight.remove(keyStr)
                preloadLock.unlock()
            }
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8,
                                      bytesPerRow: pxW * 4, space: space, bitmapInfo: bitmapInfo) else { return }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.clear(CGRect(x: 0, y: 0, width: pxW, height: pxH))
            ctx.translateBy(x: 0, y: CGFloat(pxH))
            ctx.scaleBy(x: effScaleX, y: -effScaleY)
            UIGraphicsPushContext(ctx)
            StrokeRenderer.drawPage(
                template: style.template,
                content: NightPaper.page(content, night),
                layers: layers,
                in: worldRect,
                cullRect: worldRect,
                context: ctx,
                includeGrain: true,
                infiniteBoard: false,
                paperStyle: style,
                nightPaper: night,
                preferSprites: true
            )
            UIGraphicsPopContext()
            if let cgImage = ctx.makeImage() {
                let entry = PreloadedPDFInk(revision: revision, image: cgImage, pageSize: pageSize, scale: targetScale, night: night)
                preloadedPDFInkCache.setObject(entry, forKey: nsKey, cost: pxW * pxH * 4)
            }
        }
    }

    @discardableResult
    func applyPreloadedPDFInkIfAvailable(noteID: UUID, revision: UInt64, scale: CGFloat) -> Bool {
        guard !isInfiniteWhiteboard, !bounds.isEmpty else { return false }
        let keyStr = Self.preloadCacheKey(noteID: noteID, pageIndex: pageIndex, night: night)
        guard let entry = Self.preloadedPDFInkCache.object(forKey: keyStr as NSString),
              entry.revision == revision,
              entry.night == night,
              abs(entry.pageSize.width - pageSize.width) < 1,
              abs(entry.pageSize.height - pageSize.height) < 1 else {
            return false
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        staticInkLayer.contents = entry.image
        staticInkLayer.frame = bounds
        staticInkLayer.contentsScale = entry.scale
        staticInkLayer.isHidden = isErasing || replayFrame != nil
        staticInkReady = true
        CATransaction.commit()
        return abs(entry.scale - max(scale, 1.0)) < 0.35
    }
    private var hoveredWholeEraseStrokeIDs: Set<UUID> = []
    private var hoveredWholeEraseFillIDs: Set<UUID> = []
    private var hoveredWholeEraseTapeIDs: Set<UUID> = []
    private var hoveredWholeEraseMarkupIDs: Set<UUID> = []
    private var externalHoveredEraseStrokeIDs: Set<UUID> = []
    private var externalHoveredEraseFillIDs: Set<UUID> = []
    private var externalHoveredEraseTapeIDs: Set<UUID> = []
    private var pendingHoverPDFRedraw = false
    private var lastHoverEraseCheckPoint: CGPoint?
    private var lastHoverEraseCheckTime: CFTimeInterval = 0
    private var effectiveHoveredEraseStrokeIDs: Set<UUID> {
        externalHoveredEraseStrokeIDs.isEmpty ? hoveredWholeEraseStrokeIDs : hoveredWholeEraseStrokeIDs.union(externalHoveredEraseStrokeIDs)
    }
    private var effectiveHoveredEraseFillIDs: Set<UUID> {
        externalHoveredEraseFillIDs.isEmpty ? hoveredWholeEraseFillIDs : hoveredWholeEraseFillIDs.union(externalHoveredEraseFillIDs)
    }
    private var effectiveHoveredEraseTapeIDs: Set<UUID> {
        externalHoveredEraseTapeIDs.isEmpty ? hoveredWholeEraseTapeIDs : hoveredWholeEraseTapeIDs.union(externalHoveredEraseTapeIDs)
    }
    private func requestHoverEraseRedraw(changedStrokes: Set<UUID> = [], changedTapes: Set<UUID> = [], changedMarkups: Set<UUID> = []) {
        if usesMetalWhiteboard {
            renderMetalWhiteboard()
        } else if !isInfiniteWhiteboard {
            if pdfAsyncRenderInFlight {
                pendingHoverPDFRedraw = true
                return
            }
            if (!changedStrokes.isEmpty || !changedTapes.isEmpty || !changedMarkups.isEmpty),
               patchPDFStaticInkForHover(changedStrokes: changedStrokes, changedTapes: changedTapes, changedMarkups: changedMarkups) {
                return
            }
            scheduleAsyncPDFInkRender()
        } else {
            invalidateCache()
        }
    }

    /// Fast ~2ms dirty-rect partial patch on `staticInkLayer` when only whole-stroke eraser hover dimming changes,
    /// avoiding a 50-200ms full-page redraw of hundreds of strokes on every Pencil hover movement.
    private func patchPDFStaticInkForHover(changedStrokes: Set<UUID>, changedTapes: Set<UUID>, changedMarkups: Set<UUID>) -> Bool {
        guard !isInfiniteWhiteboard, window != nil, !bounds.isEmpty,
              staticInkReady, !staticInkLayer.isHidden,
              let rawContents = staticInkLayer.contents,
              CFGetTypeID(rawContents as CFTypeRef) == CGImage.typeID else { return false }
        let baseCG = rawContents as! CGImage
        let area = staticInkLayer.frame
        guard !area.isEmpty, area.width > 1, area.height > 1 else { return false }

        var dirtyPage = CGRect.null
        for s in content.strokes where changedStrokes.contains(s.id) {
            let pad = max(12.0, s.baseWidth * 2.2)
            dirtyPage = dirtyPage.union(InkGeometry.strokeBounds(s).insetBy(dx: -pad, dy: -pad))
        }
        for t in content.tapes where changedTapes.contains(t.id) {
            let pad = max(14.0, t.width * 1.6)
            dirtyPage = dirtyPage.union(InkGeometry.bounds(of: t.points.map(\.cgPoint)).insetBy(dx: -pad, dy: -pad))
        }
        for m in content.pdfMarkups where changedMarkups.contains(m.id) {
            for r in m.rects {
                dirtyPage = dirtyPage.union(r.insetBy(dx: -8, dy: -8))
            }
        }
        for slice in crossPageOverflow {
            for s in slice.strokes where changedStrokes.contains(s.id) {
                let pad = max(12.0, s.baseWidth * 2.2)
                dirtyPage = dirtyPage.union(InkGeometry.strokeBounds(s).offsetBy(dx: slice.offset.x, dy: slice.offset.y).insetBy(dx: -pad, dy: -pad))
            }
            for t in slice.tapes where changedTapes.contains(t.id) {
                let pad = max(14.0, t.width * 1.6)
                dirtyPage = dirtyPage.union(InkGeometry.bounds(of: t.points.map(\.cgPoint)).offsetBy(dx: slice.offset.x, dy: slice.offset.y).insetBy(dx: -pad, dy: -pad))
            }
        }
        guard !dirtyPage.isNull, !dirtyPage.isEmpty else { return false }
        let worldRect = CGRect(origin: .zero, size: pageSize)
        dirtyPage = dirtyPage.intersection(worldRect)
        guard !dirtyPage.isEmpty else { return false }
        // If dirty area covers most of the page, fall back to standard async render.
        if dirtyPage.width * dirtyPage.height > worldRect.width * worldRect.height * 0.65 { return false }

        let pxW = baseCG.width
        let pxH = baseCG.height
        guard pxW > 0, pxH > 0 else { return false }
        let effX = CGFloat(pxW) / area.width
        let effY = CGFloat(pxH) / area.height
        let ox = offsetX, oy = offsetY, sx = scaleX, sy = scaleY
        let tpl = paperStyle.template
        let pStyle = paperStyle
        let isNight = night
        let lyr = layers
        let dimStrokes = effectiveHoveredEraseStrokeIDs
        let dimFills = effectiveHoveredEraseFillIDs
        let dimTapes = effectiveHoveredEraseTapeIDs
        let dimMarkups = hoveredWholeEraseMarkupIDs
        let overflowSlices = crossPageOverflow
        let curSettings = settingsProvider()
        let hlStack = curSettings.highlighterStacking
        let hlBlend = curSettings.highlighterBlendMode
        var visible = content
        if inlineText != nil, let id = textModel?.editingText?.id {
            visible.texts = visible.texts.filter { $0.id != id }
        }
        if let excludedSel = currentExcludedSelection {
            visible.strokes.removeAll { excludedSel.strokeIDs.contains($0.id) }
            visible.texts.removeAll { excludedSel.textIDs.contains($0.id) }
            visible.images.removeAll { excludedSel.imageIDs.contains($0.id) }
            visible.tapes.removeAll { excludedSel.tapeIDs.contains($0.id) }
        }

        let gen = bumpPDFRenderGeneration()
        pdfAsyncRenderInFlight = true
        pendingHoverPDFRedraw = false
        pageRenderQueue.async { [weak self] in
            guard let self, self.isPDFRenderGenerationCurrent(gen) else { return }
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8,
                                      bytesPerRow: pxW * 4, space: space, bitmapInfo: bitmapInfo) else {
                DispatchQueue.main.async { [weak self] in
                    if let self, self.pdfRenderGeneration == gen { self.pdfAsyncRenderInFlight = false }
                }
                return
            }
            ctx.setBlendMode(.copy)
            ctx.draw(baseCG, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
            ctx.setBlendMode(.normal)
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.translateBy(x: 0, y: CGFloat(pxH))
            ctx.scaleBy(x: effX, y: -effY)
            ctx.translateBy(x: -area.minX, y: -area.minY)
            ctx.translateBy(x: ox, y: oy)
            ctx.scaleBy(x: sx, y: sy)
            ctx.clip(to: dirtyPage)
            ctx.clear(dirtyPage)
            UIGraphicsPushContext(ctx)
            StrokeRenderer.drawPage(
                template: tpl,
                content: NightPaper.page(visible, isNight),
                layers: lyr,
                in: worldRect,
                cullRect: dirtyPage,
                context: ctx,
                includeGrain: true,
                infiniteBoard: false,
                dimmedStrokeIDs: dimStrokes,
                dimmedFillStrokeIDs: dimFills,
                dimmedTapeIDs: dimTapes,
                dimmedMarkupIDs: dimMarkups,
                paperStyle: pStyle,
                nightPaper: isNight,
                preferSprites: true,
                highlighterStacking: hlStack,
                highlighterBlendMode: hlBlend
            )
            if !overflowSlices.isEmpty {
                self.drawCrossPageOverflow(overflowSlices, layers: lyr, night: isNight, dimmedStrokeIDs: dimStrokes, dimmedFillStrokeIDs: dimFills, dimmedTapeIDs: dimTapes, highlighterStacking: hlStack, highlighterBlendMode: hlBlend, context: ctx)
            }
            UIGraphicsPopContext()
            guard self.isPDFRenderGenerationCurrent(gen) else { return }
            let patched = ctx.makeImage()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pdfRenderGeneration == gen else { return }
                self.pdfAsyncRenderInFlight = false
                if let patched {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.staticInkLayer.contents = patched
                    CATransaction.commit()
                }
                if self.pendingHoverPDFRedraw {
                    self.pendingHoverPDFRedraw = false
                    self.scheduleAsyncPDFInkRender()
                }
            }
        }
        return true
    }
    func setExternalHoveredErasePreview(strokes: Set<UUID>, fills: Set<UUID> = [], tapes: Set<UUID>) {
        guard externalHoveredEraseStrokeIDs != strokes || externalHoveredEraseFillIDs != fills || externalHoveredEraseTapeIDs != tapes else { return }
        let changedS = externalHoveredEraseStrokeIDs.symmetricDifference(strokes).union(externalHoveredEraseFillIDs.symmetricDifference(fills))
        let changedT = externalHoveredEraseTapeIDs.symmetricDifference(tapes)
        externalHoveredEraseStrokeIDs = strokes
        externalHoveredEraseFillIDs = fills
        externalHoveredEraseTapeIDs = tapes
        requestHoverEraseRedraw(changedStrokes: changedS, changedTapes: changedT)
    }
    private var usingGPU = false
    private var cpuOnly = false

    private var usesMetalWhiteboard: Bool {
        isInfiniteWhiteboard && window != nil && MetalWhiteboardView.isSupported
    }

    private func ensureMetalBoardIfNeeded() -> MetalWhiteboardView? {
        guard usesMetalWhiteboard else {
            metalBoard?.isHidden = true
            if surface.isHidden { surface.isHidden = false }
            return nil
        }
        if metalBoard == nil {
            let mb = MetalWhiteboardView(frame: bounds)
            insertSubview(mb, belowSubview: surface)
            metalBoard = mb
        }
        if let mb = metalBoard {
            if mb.frame != bounds { mb.frame = bounds }
            if mb.isHidden { mb.isHidden = false }
        }
        return metalBoard
    }

    private func renderMetalWhiteboard(fromDisplayLink: Bool = false, onPresented: (() -> Void)? = nil) {
        guard let mb = ensureMetalBoardIfNeeded() else {
            onPresented?()
            return
        }
        let needsSurfaceOverlay = (!usingGPU && (!livePoints.isEmpty || snapPreview?.tool == .pencil || tapePoints.count > 1 || tapeSnapPreview != nil || !pendingTapes.isEmpty || awaitingSurfaceHandoff))
        if surface.isHidden == needsSurfaceOverlay {
            surface.isHidden = !needsSurfaceOverlay
            if needsSurfaceOverlay {
                // Full-rect display prevents stale backing-store pixels from the previous pencil stroke ghosting on touchdown!
                surface.setNeedsDisplay()
            } else {
                surface.layer.contents = nil
            }
        }
        let erasingList: [InkStroke]? = (isErasing && eraseGrid != nil)
            ? eraseGrid!.visible(in: visibleWorldRect.insetBy(dx: -80, dy: -80))
            : nil
        let editingID = (inlineText != nil) ? textModel?.editingText?.id : nil
        let excluded = currentExcludedSelection
        mb.render(scene: MetalWhiteboardView.SceneState(
            content: content,
            erasingStrokes: erasingList,
            template: paperStyle.template,
            paperStyle: paperStyle,
            layers: layers,
            cameraOffset: cameraOffset,
            zoom: scaleX,
            night: night,
            isNavigating: isNavigatingWhiteboard || SplitResizeCoordinator.shared.isResizing,
            editingTextID: editingID,
            excludedSelection: excluded,
            searchHighlights: searchHighlightRects,
            dimmedStrokeIDs: hoveredWholeEraseStrokeIDs,
            dimmedFillStrokeIDs: hoveredWholeEraseFillIDs,
            dimmedTapeIDs: hoveredWholeEraseTapeIDs,
            replay: replayFrame,
            highlighterStacking: settingsProvider().highlighterStacking,
            highlighterBlendMode: settingsProvider().highlighterBlendMode,
            contentRevision: contentRevision,
            singleAppendedStrokeID: (lastAppendedRevision == contentRevision) ? lastAppendedStrokeID : nil
        ), fromDisplayLink: fromDisplayLink, onPresented: onPresented)
    }

    private func updateEraserCursorLayer(center: CGPoint?, settings: ToolSettings?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let center, let settings else {
            eraserCursorLayer.path = nil
            return
        }
        let radius = CGFloat(settings.width(for: .eraser) / 2) * pressureEraserScale * scaleX
        let viewCenter = viewPoint(fromPage: center)
        let rect = CGRect(x: viewCenter.x - radius, y: viewCenter.y - radius,
                          width: radius * 2, height: radius * 2).insetBy(dx: 0.6, dy: 0.6)
        eraserCursorLayer.path = CGPath(ellipseIn: rect, transform: nil)
        eraserCursorLayer.lineWidth = max(1.0, 1.2 / max(zoomRenderScale, 0.5))
    }

    private func scheduleAsyncPDFInkRender(areaOverride: CGRect? = nil, scaleOverride: CGFloat? = nil) {
        guard !isInfiniteWhiteboard, window != nil, !bounds.isEmpty else {
            bumpPDFRenderGeneration()
            pdfAsyncRenderInFlight = false
            awaitingAsyncPDFCommit = false
            clearDeferredDragPreview()
            return
        }
        let targetScale = scaleOverride ?? surface.contentScaleFactor
        let area: CGRect = {
            let base = areaOverride ?? surface.bounds
            if areaOverride == nil, let window, max(base.width, base.height) * targetScale > 4096 {
                let visible = convert(window.bounds, from: window).intersection(bounds)
                if !visible.isEmpty {
                    let limit = 4096 / max(targetScale, 0.1)
                    let clamped = visible.insetBy(
                        dx: -max(0, (limit - visible.width) / 2),
                        dy: -max(0, (limit - visible.height) / 2)
                    ).intersection(bounds)
                    if !clamped.isEmpty { return clamped }
                }
            }
            return base
        }()
        guard !area.isEmpty, targetScale > 0.1 else {
            bumpPDFRenderGeneration()
            pdfAsyncRenderInFlight = false
            awaitingAsyncPDFCommit = false
            clearDeferredDragPreview()
            return
        }
        let includedPending = Set(pendingInk.map { $0.0.id })
        let includedPendingTapeIDs = Set(pendingTapes.map(\.id))
        let gen = bumpPDFRenderGeneration()
        let excludingSelectionSnapshot = currentExcludedSelection
        if !cacheExcludingSelection {
            switch selectionCommitState {
            case .awaitingContentChange(let baseline) where contentRevision > baseline:
                selectionCommitState = .awaitingRender(gen)
            case .awaitingCurrentRender:
                selectionCommitState = .awaitingRender(gen)
            case .none, .awaitingContentChange, .awaitingRender:
                break
            }
        }

        if content.isEmpty && crossPageOverflow.isEmpty && template == .none && paperStyle.isDefaultWhiteBackground {
            pdfAsyncRenderInFlight = false
            awaitingAsyncPDFCommit = false
            clearDeferredDragPreview()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            staticInkLayer.contents = nil
            staticInkLayer.isHidden = true
            staticInkReady = false
            seamBridgeLayer.contents = nil
            seamBridgeLayer.isHidden = true
            CATransaction.commit()
            pendingInk = []
            if usingGPU && livePoints.isEmpty {
                gpuInk?.clear()
                usingGPU = false
            }
            requestInkDisplay()
            return
        }

        pdfAsyncRenderInFlight = true
        pendingHoverPDFRedraw = false
        let ox = offsetX, oy = offsetY, sx = scaleX, sy = scaleY
        let tpl = paperStyle.template
        let pStyle = paperStyle
        let lyr = layers
        let isNight = night
        var visible = content
        if inlineText != nil, let id = textModel?.editingText?.id {
            visible.texts = visible.texts.filter { $0.id != id }
        }
        if let excludedSel = excludingSelectionSnapshot {
            visible.strokes.removeAll { excludedSel.strokeIDs.contains($0.id) }
            visible.texts.removeAll { excludedSel.textIDs.contains($0.id) }
            visible.images.removeAll { excludedSel.imageIDs.contains($0.id) }
            visible.tapes.removeAll { excludedSel.tapeIDs.contains($0.id) }
        }
        let worldRect = CGRect(origin: .zero, size: pageSize)
        let clip = CGRect(origin: pagePoint(from: area.origin),
                          size: CGSize(width: area.width / max(sx, 0.0001),
                                       height: area.height / max(sy, 0.0001)))
        let pxW = max(1, min(4096, Int(ceil(area.width * targetScale))))
        let pxH = max(1, min(4096, Int(ceil(area.height * targetScale))))
        let effectiveScaleX = CGFloat(pxW) / area.width
        let effectiveScaleY = CGFloat(pxH) / area.height

        let dimStrokes = effectiveHoveredEraseStrokeIDs
        let dimFills = effectiveHoveredEraseFillIDs
        let dimTapes = effectiveHoveredEraseTapeIDs
        let dimMarkups = hoveredWholeEraseMarkupIDs
        let overflowSlices = crossPageOverflow
        let bakedStrokeIDs = Set(visible.strokes.map(\.id)).union(overflowSlices.flatMap { $0.strokes.map(\.id) })
        let bridgeH = bottomSeamBridgeHeight
        let pgSize = pageSize
        let curPageIdx = pageIndex
        let viewBoundsW = bounds.width
        let viewBoundsH = bounds.height
        let curSettings = settingsProvider()
        let hlStack = curSettings.highlighterStacking
        let hlBlend = curSettings.highlighterBlendMode
        pageRenderQueue.async { [weak self] in
            guard let self, self.isPDFRenderGenerationCurrent(gen) else { return }
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8,
                                      bytesPerRow: pxW * 4, space: space, bitmapInfo: bitmapInfo) else {
                DispatchQueue.main.async { [weak self] in
                    if let self, self.pdfRenderGeneration == gen {
                        self.pdfAsyncRenderInFlight = false
                        self.awaitingAsyncPDFCommit = false
                        if case .awaitingRender(let targetGen) = self.selectionCommitState, gen >= targetGen {
                            self.clearDeferredDragPreview()
                        }
                    }
                }
                return
            }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.clear(CGRect(x: 0, y: 0, width: pxW, height: pxH))
            ctx.translateBy(x: 0, y: CGFloat(pxH))
            ctx.scaleBy(x: effectiveScaleX, y: -effectiveScaleY)
            ctx.translateBy(x: -area.minX, y: -area.minY)
            ctx.translateBy(x: ox, y: oy)
            ctx.scaleBy(x: sx, y: sy)
            UIGraphicsPushContext(ctx)
            StrokeRenderer.drawPage(
                template: tpl,
                content: NightPaper.page(visible, isNight),
                layers: lyr,
                in: worldRect,
                cullRect: clip,
                context: ctx,
                includeGrain: true,
                infiniteBoard: false,
                dimmedStrokeIDs: dimStrokes,
                dimmedFillStrokeIDs: dimFills,
                dimmedTapeIDs: dimTapes,
                dimmedMarkupIDs: dimMarkups,
                paperStyle: pStyle,
                nightPaper: isNight,
                preferSprites: true,
                highlighterStacking: hlStack,
                highlighterBlendMode: hlBlend
            )
            if !overflowSlices.isEmpty {
                self.drawCrossPageOverflow(overflowSlices, layers: lyr, night: isNight, dimmedStrokeIDs: dimStrokes, dimmedFillStrokeIDs: dimFills, dimmedTapeIDs: dimTapes, highlighterStacking: hlStack, highlighterBlendMode: hlBlend, context: ctx)
            }
            UIGraphicsPopContext()
            guard self.isPDFRenderGenerationCurrent(gen) else { return }
            let cgImage = ctx.makeImage()

            // Render a tiny transparent bridge strip across the 2.0pt seamless page gap ONLY when
            // images, shapes, text boxes, tapes, or strokes (either owned by this page OR protruding up from
            // the page below via `overflowSlices`) cross the bottom edge so the seam stays strictly on the bottom layer!
            var bridgeImage: CGImage?
            if bridgeH > 0.1, pgSize.width > 1, pgSize.height > 1 {
                let thresholdY = pgSize.height - 2.0
                let seamImages = visible.images.filter {
                    StrokeRenderer.rotatedBounds(CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height), $0.rotation).maxY > thresholdY
                }
                let seamTexts = visible.texts.filter { StrokeRenderer.actualTextRect($0).maxY > thresholdY }
                let seamStrokes = visible.strokes.filter { InkGeometry.strokeBounds($0).maxY > thresholdY }
                let seamTapes = visible.tapes.filter { InkGeometry.bounds(of: $0.points.map(\.cgPoint)).maxY > thresholdY - $0.width }
                let belowOverflow = overflowSlices.filter { $0.sourcePage > curPageIdx }
                if !seamImages.isEmpty || !seamTexts.isEmpty || !seamStrokes.isEmpty || !seamTapes.isEmpty || !belowOverflow.isEmpty {
                    let stripPageY = pgSize.height
                    let stripPageH = bridgeH
                    let bW = max(1, min(4096, Int(ceil(viewBoundsW * effectiveScaleX))))
                    let bH = max(2, min(256, Int(ceil(stripPageH * sy * effectiveScaleY))))
                    let bScaleX = CGFloat(bW) / max(pgSize.width, 0.0001)
                    let bScaleY = CGFloat(bH) / max(stripPageH, 0.0001)
                    if let bCtx = CGContext(data: nil, width: bW, height: bH, bitsPerComponent: 8,
                                            bytesPerRow: bW * 4, space: space, bitmapInfo: bitmapInfo) {
                        bCtx.setAllowsAntialiasing(true)
                        bCtx.setShouldAntialias(true)
                        bCtx.clear(CGRect(x: 0, y: 0, width: bW, height: bH))
                        bCtx.translateBy(x: 0, y: CGFloat(bH))
                        bCtx.scaleBy(x: bScaleX, y: -bScaleY)
                        bCtx.translateBy(x: 0, y: -stripPageY)
                        let seamContent = PageContent(strokes: seamStrokes, texts: seamTexts, images: seamImages, tapes: seamTapes)
                        let stripRect = CGRect(x: 0, y: stripPageY, width: pgSize.width, height: stripPageH)
                        UIGraphicsPushContext(bCtx)
                        if !seamContent.isEmpty {
                            StrokeRenderer.drawPage(
                                template: .none,
                                content: NightPaper.page(seamContent, isNight),
                                layers: lyr,
                                in: stripRect,
                                cullRect: stripRect.insetBy(dx: -40, dy: -40),
                                context: bCtx,
                                includeGrain: false,
                                infiniteBoard: false,
                                dimmedStrokeIDs: dimStrokes,
                                dimmedFillStrokeIDs: dimFills,
                                dimmedTapeIDs: dimTapes,
                                paperStyle: PaperStyle(template: .none),
                                nightPaper: isNight,
                                preferSprites: true,
                                highlighterStacking: hlStack,
                                highlighterBlendMode: hlBlend
                            )
                        }
                        if !belowOverflow.isEmpty {
                            self.drawCrossPageOverflow(belowOverflow, layers: lyr, night: isNight, dimmedStrokeIDs: dimStrokes, dimmedFillStrokeIDs: dimFills, dimmedTapeIDs: dimTapes, highlighterStacking: hlStack, highlighterBlendMode: hlBlend, context: bCtx)
                        }
                        UIGraphicsPopContext()
                        bridgeImage = bCtx.makeImage()
                    }
                }
            }
            guard self.isPDFRenderGenerationCurrent(gen) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pdfRenderGeneration == gen, !self.isInfiniteWhiteboard else { return }
                let commitStaticInk = { [weak self] in
                    guard let self, self.pdfRenderGeneration == gen, !self.isInfiniteWhiteboard else { return }
                    self.pdfAsyncRenderInFlight = false
                    self.awaitingAsyncPDFCommit = false
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    guard let cgImage else {
                        CATransaction.commit()
                        if case .awaitingRender(let targetGen) = self.selectionCommitState, gen >= targetGen {
                            self.clearDeferredDragPreview()
                        }
                        self.requestInkDisplay()
                        return
                    }
                    if let excl = excludingSelectionSnapshot, !excl.isEmpty,
                       dimStrokes.isEmpty, dimTapes.isEmpty, dimMarkups.isEmpty {
                        self.cachedExcludedBackdrop = CachedExcludedBackdrop(
                            strokeIDs: excl.strokeIDs,
                            textIDs: excl.textIDs,
                            imageIDs: excl.imageIDs,
                            tapeIDs: excl.tapeIDs,
                            night: isNight,
                            layers: lyr,
                            paperStyle: pStyle,
                            area: area,
                            scale: targetScale,
                            image: cgImage
                        )
                    }
                    self.staticInkLayer.contents = cgImage
                    self.staticInkLayer.frame = area
                    self.staticInkLayer.contentsScale = effectiveScaleX
                    self.staticInkLayer.isHidden = self.isErasing || self.replayFrame != nil
                    self.staticInkReady = true
                    if let bridgeImage, bridgeH > 0.1 {
                        self.clipsToBounds = false
                        // Unclip BOTH `_PDFPageOverlayContainerView` (parent) AND `PDFPageView` (grand) so the 2.0pt seam bridge renders above the page gap!
                        if let parent = self.superview, !(parent is UIScrollView) {
                            parent.clipsToBounds = false
                            if let grand = parent.superview, !(grand is UIScrollView) {
                                grand.clipsToBounds = false
                            }
                        }
                        self.seamBridgeLayer.zPosition = 5
                        self.seamBridgeLayer.contents = bridgeImage
                        self.seamBridgeLayer.frame = CGRect(x: 0, y: viewBoundsH, width: viewBoundsW, height: bridgeH * sy)
                        self.seamBridgeLayer.contentsScale = effectiveScaleX
                        self.seamBridgeLayer.isHidden = self.isErasing || self.replayFrame != nil
                    } else {
                        self.seamBridgeLayer.contents = nil
                        self.seamBridgeLayer.isHidden = true
                    }
                    self.cachedImage = nil
                    self.pendingInk.removeAll { includedPending.contains($0.0.id) }
                    if !includedPendingTapeIDs.isEmpty {
                        self.pendingTapes.removeAll { includedPendingTapeIDs.contains($0.id) }
                    }
                    if self.pendingDragReveal && self.cacheExcludingSelection && (self.isMovingSelection || self.activeShapeVertexIndex != nil) {
                        self.pendingDragReveal = false
                        self.dragLayer.isHidden = false
                    }
                    if self.pendingShapePreviewReveal && self.cacheExcludingSelection && self.activeShapeVertexIndex != nil {
                        self.pendingShapePreviewReveal = false
                        self.shapePreviewLayer.isHidden = false
                    }
                    if case .awaitingRender(let targetGen) = self.selectionCommitState, gen >= targetGen {
                        self.selectionCommitState = .none
                        self.setCrossPageElevation(self.needsPersistentCrossPageElevation)
                        if self.deferShapePreviewClear {
                            self.deferShapePreviewClear = false
                            self.shapePreviewLayer.path = nil
                            self.shapePreviewLayer.isHidden = false
                        }
                        self.dragLayer.removeAllAnimations()
                        self.dragLayer.isHidden = true
                        self.dragLayer.contents = nil
                        self.dragLayer.setAffineTransform(.identity)
                    }
                    if self.usingGPU && self.livePoints.isEmpty {
                        self.gpuInk?.cancelActiveStroke()
                        self.usingGPU = false
                    }
                    let retireIDs = self.clearSpilloverOnNextStaticRender
                        ? bakedStrokeIDs.union(self.sealedSpilloverStrokeIDs)
                        : bakedStrokeIDs
                    self.gpuInk?.retireStrokes(retireIDs)
                    if self.clearSpilloverOnNextStaticRender {
                        self.clearSpilloverOnNextStaticRender = false
                        self.sealedSpilloverStrokeIDs.removeAll()
                        self.spilloverActiveFirstPoint = nil
                        self.spilloverActiveStroke = nil
                        self.spilloverCompletedCount = 0
                        if self.spilloverUsesGPU {
                            self.gpuInk?.cancelActiveStroke()
                            self.spilloverUsesGPU = false
                        }
                        self.spilloverStrokes.removeAll()
                        self.spilloverTape = nil
                    }
                    if self.clearSmartHighlightPreviewOnNextStaticRender && gen >= self.smartHighlightClearMinGen {
                        self.clearSmartHighlightPreviewOnNextStaticRender = false
                        self.smartHighlightClearFallback?.cancel()
                        self.smartHighlightClearFallback = nil
                        self.pdfSmartHighlightPreviewLayer.path = nil
                    }
                    let hasSurfaceOverlay = !self.pendingInk.isEmpty || !self.livePoints.isEmpty
                        || self.snapPreview != nil || self.handoffCPUStroke != nil
                        || !self.tapePoints.isEmpty || self.tapeSnapPreview != nil
                        || !self.pendingTapes.isEmpty || !self.spilloverStrokes.isEmpty
                        || self.spilloverTape != nil || !self.searchHighlightRects.isEmpty
                        || self.isErasing || self.replayFrame != nil || self.directViewportDraw
                    if hasSurfaceOverlay {
                        self.requestInkDisplay()
                        self.surface.layer.displayIfNeeded()
                    } else if self.surface.layer.contents != nil {
                        self.surface.layer.contents = nil
                    }
                    CATransaction.commit()
                    if self.pendingHoverPDFRedraw {
                        self.pendingHoverPDFRedraw = false
                        self.scheduleAsyncPDFInkRender()
                    }
                }
                // Never stall an active GPU stroke mid-touch with a 30-46MB staticInkLayer texture upload
                // + gpuInk.retireStrokes() pass; defer swap cleanly until the active stroke finishes.
                if self.activeTouch != nil && !self.isErasing && self.usingGPU
                    && !self.hasDeferredSelectionCommit && !self.pendingDragReveal && !self.pendingShapePreviewReveal {
                    self.pendingStaticInkCommit = (gen: gen, apply: commitStaticInk)
                } else {
                    commitStaticInk()
                }
            }
        }
    }

    /// Lightweight gesture-time update for PDF pages: repositions any open text editor chrome
    /// without main-thread redraws, and proactively pre-renders offscreen ink in the background
    /// so rapid scrolling never reveals blank uncached bands.
    func syncViewportChromeDuringGesture() {
        dismissPaste()
        guard !isInfiniteWhiteboard, let window else { return }
        let unit = convert(CGRect(x: 0, y: 0, width: 1, height: 1), to: window)
        let factor = max(0.01, unit.width, unit.height)
        zoomRenderScale = factor
        if let editor = inlineText {
            repositionTextChromeDuringNavigation(editor)
        }
        guard !isErasing, (!content.isEmpty || !crossPageOverflow.isEmpty || template != .none || !paperStyle.isDefaultWhiteBackground), !pdfAsyncRenderInFlight else { return }
        let visible = convert(window.bounds, from: window).intersection(bounds)
        guard !visible.isEmpty else { return }
        let required = visible.insetBy(dx: -18 / factor, dy: -18 / factor).intersection(bounds)
        let needsPreload = !staticInkReady || !staticInkLayer.frame.contains(required)
        if needsPreload {
            let retina = window.screen.scale
            let targetScale = min(max(retina * factor, 1.0), 16.0)
            var area = Self.renderWindow(page: bounds, visible: visible, magnification: factor)
            let limit = 4096 / max(targetScale, 0.1)
            if max(area.width, area.height) > limit {
                area = visible.insetBy(
                    dx: -max(0, (limit - visible.width) / 2),
                    dy: -max(0, (limit - visible.height) / 2)
                ).intersection(bounds)
            }
            if !area.isEmpty {
                scheduleAsyncPDFInkRender(areaOverride: area, scaleOverride: targetScale)
            }
        }
    }

    private func showLiveInk(_ tool:ToolKind, settings:ToolSettings) -> Bool {
        // Zero-stall Metal live ink across ALL drawing brushes (including graphite `.pencil` on BOTH
        // Metal Whiteboard AND PDF/paged notes, and ALL line styles `.uniform`/`.variable`/`.dashed`/`.dotted`).
        // Never re-enable raw live ink once a shape has been recognized (`snapPreview != nil`).
        let gpuTools: [ToolKind] = [.aeroPen, .calligraphyBrush, .fountainPen, .ballpoint, .highlighter, .inkFeather, .pencil]
        guard snapPreview == nil, !cpuOnly, window != nil, !livePoints.isEmpty, gpuTools.contains(tool) else { return false }
        if gpuInk == nil {
            let view = MetalLiveInkView()
            view.isHidden = true
            view.isOpaque = false
            view.isUserInteractionEnabled = false
            insertSubview(view,aboveSubview:surface)
            view.fallback = { [weak self] in self?.useSoftwareInk() }
            gpuInk = view
        }
        let stroke = makeStroke(points:livePoints,tool:tool,settings:settings)
        let area = usesMetalWhiteboard ? bounds : (surface.bounds.isEmpty ? bounds : surface.bounds)
        let density = usesMetalWhiteboard ? (window?.screen.scale ?? UIScreen.main.scale) : surface.contentScaleFactor
        let activeOpacity = CGFloat(layers.first(where: { $0.id == activeLayerID })?.opacity ?? 1.0)
        usingGPU = gpuInk?.update(NightPaper.stroke(stroke,night),predictions:predictions,
                                   extrapolatedStartIndex:predictionBridgeCount,
                                   area:area,
                                   density:density,origin:CGPoint(x:offsetX,y:offsetY),
                                   sx:scaleX,sy:scaleY,layerOpacity:activeOpacity) == true
        if !usingGPU { useSoftwareInk() }
        return usingGPU
    }

    private func useSoftwareInk() {
        cpuOnly = true
        usingGPU = false
        gpuInk?.clear()
        if !inkDamage.isNull { requestInkDisplay(inkDamage) }
    }

    private var inkStream = InkStream()
    private var lastRawPoint: InkPoint?
    private var predictions: [InkPoint] = []
    private var predictionBridgeCount: Int = 0
    private var previewDamage = CGRect.null
    private var livePoints: [InkPoint] = []
    private var graphiteSeed:UInt32 = 0
    private var strokeStartTime: TimeInterval = 0
    private var lastMoveTime: TimeInterval = 0
    private var filterX = OneEuroFilter()
    private var filterY = OneEuroFilter()
    private var filterPressure = OneEuroFilter()
    private var flowFilter = FlowBezierFilter()
    private var tipPredictor = KinematicTipPredictor()
    private var behindTipSmoothedCount: Int = 0
    private var estimatedPointIndices: [NSNumber: Int] = [:]
    private var peakStrokeForce: Double = 0.08
    private var liveWorldBounds: CGRect = .null
    private var stabilizerX: Double?
    private var stabilizerY: Double?
    private var stabilizerTime: TimeInterval?
    private var eraserCenter: CGPoint?
    private var previousEraserPoint: CGPoint?
    private var viewportIndex: EraseGrid?
    private var eraseGrid: EraseGrid?
    private var isErasing = false
    // Pressure-sensitive eraser & ruler/protractor snap state
    private var pressureEraserScale: CGFloat = 1.0
    private var pressureEraserHoldStart: TimeInterval? = nil
    private var pressureEraserOriginView: CGPoint = .zero
    private var activeMeasuringSnapLock: MeasuringToolController.ActiveSnapLock? = nil
    // Incremental offscreen dirty-rect bitmap used during live PDF erasing so we never
    // fall back to full-page 13MP CPU surface redraws of thousands of strokes on main thread.
    private var eraseBitmapContext: CGContext?
    private var eraseBitmapArea: CGRect = .zero
    private var eraseBitmapPxW: Int = 0
    private var eraseBitmapPxH: Int = 0

    // Lasso / shape / tape state
    private(set) var selection: LassoSelection?
    private var rectangleOutline = false
    private var lassoPolygon: [CGPoint] = []
    private var feedbackObject: AnyObject?
    private var impactFeedbackObject: AnyObject?
    private var lastPulse: CGPoint?
    private var lastPulseTime: CFTimeInterval = 0
    private func pencilPulse(moving:Bool = false, completed:Bool = false) {
        guard #available(iOS 17.5,*), let touch = activeTouch, touch.type == .pencil,
              !UserDefaults.standard.bool(forKey:"disablePencilHaptics") else { return }
        let p = touch.location(in:self)
        let now = CACurrentMediaTime()
        if moving {
            guard let previous = lastPulse else { lastPulse = p; return }
            // Calibrated haptic cadence (-15% gentler than +30% boost: 0.088s / 28pt)
            guard now - lastPulseTime >= 0.088, hypot(p.x - previous.x, p.y - previous.y) * zoomRenderScale >= 28 else { return }
        }
        lastPulseTime = now
        lastPulse = p
        let feedback = (feedbackObject as? UICanvasFeedbackGenerator) ?? UICanvasFeedbackGenerator(view:self)
        feedbackObject = feedback
        if completed { feedback.pathCompleted(at:p) } else { feedback.alignmentOccurred(at:p) }
        // Calibrated Apple Pencil Pro haptic amplitude (-15% softer than previous +30% boost).
        let impact = (impactFeedbackObject as? UIImpactFeedbackGenerator) ?? UIImpactFeedbackGenerator(style: .light, view: self)
        impactFeedbackObject = impact
        impact.impactOccurred(intensity: completed ? 0.75 : 0.52, at: p)
    }

    private var lastSmartHighlightHapticAt: CFTimeInterval = 0

    /// Crisp per-step tactile feedback when smart-highlighting native PDF text.
    /// Fires immediately whenever a new segment/line band is added (`strong: true`),
    /// and with light cadence as the highlight expands along a line.
    func smartHighlightStepHaptic(strong: Bool = false) {
        guard !UserDefaults.standard.bool(forKey: "disablePencilHaptics") else { return }
        let now = CACurrentMediaTime()
        if !strong && (now - lastSmartHighlightHapticAt) < 0.045 { return }
        lastSmartHighlightHapticAt = now
        if #available(iOS 17.5, *), let touch = activeTouch, touch.type == .pencil {
            let p = touch.location(in: self)
            let feedback = (feedbackObject as? UICanvasFeedbackGenerator) ?? UICanvasFeedbackGenerator(view: self)
            feedbackObject = feedback
            feedback.alignmentOccurred(at: p)
            let impact = (impactFeedbackObject as? UIImpactFeedbackGenerator) ?? UIImpactFeedbackGenerator(style: .light, view: self)
            impactFeedbackObject = impact
            impact.impactOccurred(intensity: strong ? 0.58 : 0.42, at: p)
        } else {
            alignHaptic.selectionChanged()
            alignHaptic.prepare()
        }
    }
    private var isDrawingLasso = false
    private var isPendingOutsideLasso = false
    private var isMovingSelection = false
    private var lassoTouchStartView: CGPoint = .zero
    private var lassoMaxViewTravel: CGFloat = 0
    private var moveStart: CGPoint = .zero
    private var moveOffset: CGPoint = .zero
    private var shapeStart: CGPoint?
    private var shapeCurrent: CGPoint?
    private var connectorTargetsCache: [ObjectAnchorEngine.ObjectTarget] = []
    private var connectorStartBinding: ShapeEndpointBinding?
    private var connectorStartNormal: CGPoint?
    private var connectorEndBinding: ShapeEndpointBinding?
    private var connectorEndNormal: CGPoint?
    private var connectorCurveC1: CGPoint?
    private var connectorCurveC2: CGPoint?
    private var lastConnectorSnapKey: String?
    private let connectorAnchorsLayer = CAShapeLayer()
    private let connectorActiveAnchorLayer = CAShapeLayer()
    private var tapePoints: [InkPoint] = []
    private var liveTapeID: UUID = UUID()
    private var tapeSnapPreview: TapeAnnotation?
    // Incremental O(1) Alpha-8 silhouette mask for live tape drawing: stamping only new segments
    // keeps repeated overlapping scribbling locked at 120fps (< 0.4ms/frame) with zero point destruction.
    private var liveTapeMaskCtx: CGContext?
    private var liveTapeMaskWorldRect: CGRect = .zero
    private var liveTapeDirtyWorldRect: CGRect = .null
    private var liveTapeFlushedCount: Int = 0
    private var liveTapeLastNib: CGPoint?
    private var liveTapeLastAccepted: CGPoint?
    private var liveTapeUsesPencil: Bool = false
    private var liveTapeMaskCachedImage: CGImage?
    private var liveTapeMaskNeedsImageRefresh: Bool = false

    private func resetLiveTapeMask() {
        liveTapeMaskCtx = nil
        liveTapeMaskWorldRect = .zero
        liveTapeDirtyWorldRect = .null
        liveTapeFlushedCount = 0
        liveTapeLastNib = nil
        liveTapeLastAccepted = nil
        liveTapeUsesPencil = false
        liveTapeMaskCachedImage = nil
        liveTapeMaskNeedsImageRefresh = false
    }

    private func ensureLiveTapeMaskContext(tapeWidth: Double) -> CGContext? {
        if let existing = liveTapeMaskCtx { return existing }
        let viewBounds = surface.frame.isEmpty ? bounds : surface.frame
        guard viewBounds.width > 1, viewBounds.height > 1 else { return nil }
        let tl = pagePoint(from: CGPoint(x: viewBounds.minX, y: viewBounds.minY))
        let br = pagePoint(from: CGPoint(x: viewBounds.maxX, y: viewBounds.maxY))
        let pad = max(24.0, CGFloat(tapeWidth) * 1.5 + 16.0)
        let worldRect = CGRect(
            x: min(tl.x, br.x) - pad,
            y: min(tl.y, br.y) - pad,
            width: abs(br.x - tl.x) + pad * 2,
            height: abs(br.y - tl.y) + pad * 2
        )
        guard worldRect.width > 1, worldRect.height > 1 else { return nil }
        // Native Retina pixel resolution (up to 3072px, ~5.5MB 8-bit grayscale) eliminates upscaling
        // outer-edge blur during live tape drawing and matches committed `drawTape` sharpness 1:1.
        let screenScale = min(2.0, window?.screen.scale ?? UIScreen.main.scale)
        let rawPxW = viewBounds.width * screenScale
        let rawPxH = viewBounds.height * screenScale
        let maxSide: CGFloat = 3072.0
        let down = min(1.0, maxSide / max(1.0, max(rawPxW, rawPxH)))
        let pxW = max(16, Int(ceil(rawPxW * down)))
        let pxH = max(16, Int(ceil(rawPxH * down)))
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: CGFloat(pxW) / worldRect.width, y: -CGFloat(pxH) / worldRect.height)
        ctx.translateBy(x: -worldRect.minX, y: -worldRect.minY)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        liveTapeMaskCtx = ctx
        liveTapeMaskWorldRect = worldRect
        liveTapeDirtyWorldRect = .null
        liveTapeFlushedCount = 0
        liveTapeLastNib = nil
        liveTapeLastAccepted = nil
        return ctx
    }

    private func flushLiveTapeToMask(tapeWidth: Double) {
        guard tapePoints.count >= 2 else { return }
        if !liveTapeUsesPencil {
            let startIdx = max(0, liveTapeFlushedCount)
            for i in startIdx..<tapePoints.count {
                if abs(tapePoints[i].azimuth) > 1e-4 || tapePoints[i].pressure > 0.75 {
                    liveTapeUsesPencil = true
                    break
                }
            }
        }
        guard let ctx = ensureLiveTapeMaskContext(tapeWidth: tapeWidth) else { return }
        let startSeg = liveTapeFlushedCount > 0 ? liveTapeFlushedCount - 1 : 0
        guard startSeg < tapePoints.count - 1 else { return }
        let pad = CGFloat(tapeWidth) * 0.65 + 4
        // If user somehow dragged beyond the allocated viewport mask, cleanly fall back to full vector draw.
        for i in startSeg..<tapePoints.count {
            if !liveTapeMaskWorldRect.insetBy(dx: pad, dy: pad).contains(tapePoints[i].cgPoint) {
                resetLiveTapeMask()
                return
            }
        }
        let stamped = StrokeRenderer.stampIncrementalTapeSegments(
            points: tapePoints,
            from: startSeg,
            width: tapeWidth,
            usesPencilAngle: liveTapeUsesPencil,
            lastNib: &liveTapeLastNib,
            lastAccepted: &liveTapeLastAccepted,
            into: ctx
        )
        liveTapeFlushedCount = tapePoints.count
        if !stamped.isNull && !stamped.isEmpty {
            liveTapeDirtyWorldRect = liveTapeDirtyWorldRect.isNull ? stamped : liveTapeDirtyWorldRect.union(stamped)
            liveTapeMaskNeedsImageRefresh = true
        }
    }
    private var snapLineLockedAxis: AlignmentGuideEngine.GuideLine.Orientation?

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
        addGestureRecognizer(readingTap)
        let hold = UILongPressGestureRecognizer(target:self,action:#selector(holdText(_:)))
        hold.allowedTouchTypes = [NSNumber(value:UITouch.TouchType.direct.rawValue)]
        hold.cancelsTouchesInView = false
        hold.delaysTouchesBegan = false
        hold.delaysTouchesEnded = false
        addGestureRecognizer(hold)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        // Pencil object taps are gated by the active tool in readingPencilTap.
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        addGestureRecognizer(tap)
        cursor.fillColor = UIColor.systemTeal.withAlphaComponent(0.2).cgColor
        cursor.strokeColor = UIColor.systemTeal.cgColor
        surface.owner = self
        surface.isUserInteractionEnabled = false
        surface.isOpaque = false
        surface.backgroundColor = .clear
        surface.contentMode = .redraw
        addSubview(surface)
        surface.clipsToBounds = true
        let noActions: [String: CAAction] = [
            "position": NSNull(), "bounds": NSNull(), "frame": NSNull(),
            "transform": NSNull(), "sublayerTransform": NSNull(),
            "contents": NSNull(), "hidden": NSNull(), "opacity": NSNull(), "path": NSNull()
        ]
        surface.layer.actions = noActions
        surface.layer.minificationFilter = .trilinear
        surface.layer.magnificationFilter = .linear
        staticInkLayer.actions = noActions
        staticInkLayer.minificationFilter = .trilinear
        staticInkLayer.magnificationFilter = .linear
        staticInkLayer.masksToBounds = true
        staticInkLayer.isHidden = true
        layer.insertSublayer(staticInkLayer, below: surface.layer)
        seamBridgeLayer.actions = noActions
        seamBridgeLayer.minificationFilter = .trilinear
        seamBridgeLayer.magnificationFilter = .linear
        seamBridgeLayer.masksToBounds = true
        seamBridgeLayer.isHidden = true
        seamBridgeLayer.zPosition = 2
        layer.insertSublayer(seamBridgeLayer, above: staticInkLayer)
        seamHairlineLayer.isHidden = true
        seamHairlineLayer.zPosition = -1
        layer.insertSublayer(seamHairlineLayer, below: staticInkLayer)
        surface.layer.addSublayer(navigationLayer)
        layer.addSublayer(dragLayer)
        layer.addSublayer(outline)
        for part in [selectionFrame, knobs, rotationIcon] { layer.addSublayer(part) }
        outline.zPosition = 150
        selectionFrame.zPosition = 151
        knobs.zPosition = 185
        rotationIcon.zPosition = 186
        shapePreviewLayer.zPosition = 140
        for part in [navigationLayer, dragLayer, outline, selectionFrame, knobs, rotationIcon,
                     shapePreviewLayer, connectorAnchorsLayer, connectorActiveAnchorLayer,
                     eraserCursorLayer, pdfTextSelectionFillLayer, pdfTextSelectionHandlesLayer,
                     pdfSmartHighlightPreviewLayer, alignSolidLayer, alignDashedLayer, alignSpacingLayer] as [CALayer] {
            part.actions = noActions
        }
        connectorAnchorsLayer.fillColor = UIColor.systemBackground.withAlphaComponent(0.94).cgColor
        connectorAnchorsLayer.strokeColor = UIColor.systemTeal.cgColor
        connectorAnchorsLayer.zPosition = 175
        connectorActiveAnchorLayer.fillColor = UIColor.systemTeal.withAlphaComponent(0.28).cgColor
        connectorActiveAnchorLayer.strokeColor = UIColor.systemTeal.cgColor
        connectorActiveAnchorLayer.zPosition = 176
        layer.addSublayer(connectorAnchorsLayer)
        layer.addSublayer(connectorActiveAnchorLayer)
        alignSolidLayer.fillColor = nil
        alignSolidLayer.strokeColor = UIColor.systemTeal.cgColor
        alignSolidLayer.zPosition = 170
        alignDashedLayer.fillColor = nil
        alignDashedLayer.strokeColor = UIColor.systemTeal.withAlphaComponent(0.88).cgColor
        alignDashedLayer.zPosition = 170
        alignSpacingLayer.fillColor = nil
        alignSpacingLayer.strokeColor = UIColor.systemOrange.withAlphaComponent(0.92).cgColor
        alignSpacingLayer.zPosition = 171
        for guideLayer in [alignSolidLayer, alignDashedLayer, alignSpacingLayer] {
            layer.addSublayer(guideLayer)
        }
        rotationBadgeLabel.layer.zPosition = 200
        addSubview(rotationBadgeLabel)
        eraserCursorLayer.strokeColor = UIColor.systemGray.cgColor
        eraserCursorLayer.fillColor = UIColor.systemGray.withAlphaComponent(0.10).cgColor
        eraserCursorLayer.lineWidth = 1.2
        eraserCursorLayer.zPosition = 160
        layer.addSublayer(eraserCursorLayer)
        selectionFrame.fillColor = nil
        selectionFrame.strokeColor = selectionTint.cgColor
        knobs.fillColor = selectionTint.cgColor
        let iconSize = CGSize(width: 32, height: 32)
        rotationIcon.contents = UIGraphicsImageRenderer(size: iconSize).image { _ in
            let ring = UIBezierPath(ovalIn: CGRect(x: 1, y: 1, width: 30, height: 30))
            selectionTint.setStroke()
            ring.lineWidth = 1.5
            ring.stroke()
            let icon = UIImage(systemName: "arrow.triangle.2.circlepath")?
                .withTintColor(selectionTint, renderingMode: .alwaysOriginal)
            icon?.draw(in: CGRect(x: 8, y: 9, width: 16, height: 14))
        }.cgImage
        layer.addSublayer(cursor)
        // Dedicated 120fps GPU overlays for live shape drag/vertex edit & GoodNotes laser pointer (zero full-view redraws!)
        shapePreviewLayer.fillColor = nil
        shapePreviewLayer.lineCap = .round
        shapePreviewLayer.lineJoin = .round
        layer.addSublayer(shapePreviewLayer)
        for pdfLayer in [pdfSmartHighlightPreviewLayer, pdfTextSelectionFillLayer, pdfTextSelectionHandlesLayer] {
            layer.addSublayer(pdfLayer)
        }

        outline.strokeColor = UIColor.systemBlue.cgColor
        outline.lineJoin = .round
        outline.lineCap = .round
    }

    private let shapePreviewLayer = CAShapeLayer()
    private let pdfSmartHighlightPreviewLayer = CAShapeLayer()
    private let pdfTextSelectionFillLayer = CAShapeLayer()
    private let pdfTextSelectionHandlesLayer = CAShapeLayer()

    // Smart Object & Shape Alignment Guides (Notability + GoodNotes 6)
    private let alignSolidLayer = CAShapeLayer()
    private let alignDashedLayer = CAShapeLayer()
    private let alignSpacingLayer = CAShapeLayer()
    private let rotationBadgeLabel: UILabel = {
        let label = UILabel()
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.backgroundColor = UIColor(red: 0.02, green: 0.40, blue: 0.47, alpha: 0.92)
        label.textAlignment = .center
        label.layer.cornerRadius = 10
        label.layer.masksToBounds = true
        label.isHidden = true
        label.isUserInteractionEnabled = false
        return label
    }()
    private var alignmentCandidates: [CGRect] = []
    private var lastSnapKeyX: String?
    private var lastSnapKeyY: String?
    private var lastSnapAngleDeg: Int?
    private let alignHaptic = UISelectionFeedbackGenerator()

    // Native PDF text smart-highlight & text-tool selection state
    private var smartHighlightAnchorTokenRange: ClosedRange<Int>?
    private var lastSmartHighlightRange: ClosedRange<Int>?
    private var smartHighlightTimer: Timer?
    private var smartHighlightStartPoint: CGPoint = .zero
    private var smartHighlightStartView: CGPoint = .zero
    private var isSmartHighlightingPDF = false
    private var clearSmartHighlightPreviewOnNextStaticRender = false
    private var smartHighlightClearMinGen: Int = 0
    private var smartHighlightClearFallback: DispatchWorkItem?
    private var smartHighlightRects: [CGRect] = []
    private var smartHighlightText: String = ""
    private static let smartFillMaxRadiusPt: CGFloat = 6.5
    private static let smartFillMaxTravelPt: CGFloat = 14.0
    private var smartFillTimer: Timer?
    private var smartFillStartView: CGPoint = .zero
    private var smartFillStartScreen: CGPoint = .zero
    private var smartFillLastScreen: CGPoint = .zero
    private var smartFillMaxRadiusScreen: CGFloat = 0
    private var smartFillTravelScreen: CGFloat = 0
    private var smartFillStartPage: CGPoint = .zero
    private var didTriggerSmartFill = false
    private var recentHandwritingEndTimes: [CFTimeInterval] = []
    private var lastHandwritingLiftTime: CFTimeInterval = 0
    private var lastHandwritingSpanScreen: CGFloat = 0

    private var pdfSelAnchorStart: CGPoint = .zero
    private var pdfSelAnchorEnd: CGPoint = .zero
    private var pdfSelectedLineRects: [CGRect] = []
    private var pdfSelectedString: String = ""
    /// `0` = dragging start grab handle, `1` = dragging end grab handle
    private var activePDFTextDragMode: Int?

    // MARK: - Native PDF Text Hit-Testing & Selection Helpers

    private func pdfCoord(fromPage pt: CGPoint) -> CGPoint? {
        guard !isInfiniteWhiteboard, let pdfPage else { return nil }
        let crop = pdfPage.bounds(for: .cropBox)
        return CGPoint(x: crop.minX + pt.x, y: crop.minY + (crop.height - pt.y))
    }

    private func pageCoordRect(fromPDF r: CGRect) -> CGRect? {
        guard !isInfiniteWhiteboard, let pdfPage, !r.isNull, !r.isEmpty else { return nil }
        let crop = pdfPage.bounds(for: .cropBox)
        return CGRect(x: r.minX - crop.minX,
                      y: crop.height - (r.maxY - crop.minY),
                      width: r.width,
                      height: r.height)
    }

    private func pdfWordAt(_ pagePt: CGPoint) -> (text: String, rects: [CGRect], startPt: CGPoint, endPt: CGPoint, tokenRange: ClosedRange<Int>)? {
        guard !isInfiniteWhiteboard, let pdfPage,
              let hit = PDFTextLayoutEngine.shared.wordOrToken(at: pagePt, on: pdfPage) else { return nil }
        return (hit.text, hit.rects, hit.startPt, hit.endPt, hit.tokenRange)
    }

    private func pdfRange(from aPage: CGPoint, to bPage: CGPoint) -> (text: String, rects: [CGRect], startPt: CGPoint, endPt: CGPoint)? {
        guard !isInfiniteWhiteboard, let pdfPage else { return nil }
        if !isSmartHighlightingPDF && hypot(aPage.x - bPage.x, aPage.y - bPage.y) < 4 {
            if let word = pdfWordAt(aPage) {
                return (word.text, word.rects, word.startPt, word.endPt)
            }
            return nil
        }
        let anchor = isSmartHighlightingPDF ? smartHighlightAnchorTokenRange : nil
        guard let res = PDFTextLayoutEngine.shared.rangeSelection(
            from: aPage,
            to: bPage,
            anchorRange: anchor,
            on: pdfPage
        ) else { return nil }
        if isSmartHighlightingPDF {
            if res.tokenRange == lastSmartHighlightRange { return nil }
            lastSmartHighlightRange = res.tokenRange
        }
        return (res.text, res.rects, res.startPt, res.endPt)
    }

    private func globalScreenRect(forPageRect pageRect: CGRect) -> CGRect {
        let vr = viewRect(fromPage: pageRect)
        return convert(vr, to: nil)
    }

    /// Generalized N-page native PDF character range extractor.
    /// Pass `startPt = nil` to begin at token 0 of this page, and/or `endPt = nil` to extend to the last token.
    func pdfCharacterRange(from startPt: CGPoint?, to endPt: CGPoint?) -> (text: String, rects: [CGRect])? {
        guard !isInfiniteWhiteboard, let pdfPage else { return nil }
        let anchor: ClosedRange<Int>? = (isSmartHighlightingPDF || smartHighlightAnchorTokenRange != nil)
            ? smartHighlightAnchorTokenRange : nil
        return PDFTextLayoutEngine.shared.characterRange(
            from: startPt,
            to: endPt,
            anchorRange: anchor,
            on: pdfPage
        )
    }

    func deferSmartHighlightPreviewClearUntilStaticRender() {
        guard pdfSmartHighlightPreviewLayer.path != nil else { return }
        clearSmartHighlightPreviewOnNextStaticRender = true
        smartHighlightClearMinGen = pdfRenderGeneration + 1
        smartHighlightClearFallback?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, self.clearSmartHighlightPreviewOnNextStaticRender else { return }
            self.clearSmartHighlightPreviewOnNextStaticRender = false
            self.smartHighlightClearFallback = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.pdfSmartHighlightPreviewLayer.path = nil
            CATransaction.commit()
        }
        smartHighlightClearFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: fallback)
    }

    func setExternalSmartHighlightPreview(rects: [CGRect], colorHex: String, opacity: Double) {
        clearSmartHighlightPreviewOnNextStaticRender = false
        smartHighlightClearFallback?.cancel()
        smartHighlightClearFallback = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard !rects.isEmpty else {
            pdfSmartHighlightPreviewLayer.path = nil
            return
        }
        let path = CGMutablePath()
        for r in rects where !r.isEmpty {
            let padY = min(1.0, max(0.5, r.height * 0.06))
            let padX = min(1.8, max(1.0, r.height * 0.09))
            let vr = viewRect(fromPage: r.insetBy(dx: -padX, dy: -padY))
            path.addPath(UIBezierPath(roundedRect: vr, cornerRadius: min(2.2, vr.height * 0.14)).cgPath)
        }
        pdfSmartHighlightPreviewLayer.zPosition = 149
        pdfSmartHighlightPreviewLayer.path = path
        pdfSmartHighlightPreviewLayer.fillColor = UIColor(hex: colorHex)
            .withAlphaComponent(CGFloat(BrushMath.clamp(opacity, 0.05, 1.0))).cgColor
    }

    private func renderSmartHighlightPreview() {
        clearSmartHighlightPreviewOnNextStaticRender = false
        smartHighlightClearFallback?.cancel()
        smartHighlightClearFallback = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard isSmartHighlightingPDF, !smartHighlightRects.isEmpty else {
            pdfSmartHighlightPreviewLayer.path = nil
            return
        }
        let settings = settingsProvider()
        let path = CGMutablePath()
        for r in smartHighlightRects where !r.isEmpty {
            let padY = min(1.0, max(0.5, r.height * 0.06))
            let padX = min(1.8, max(1.0, r.height * 0.09))
            let vr = viewRect(fromPage: r.insetBy(dx: -padX, dy: -padY))
            path.addPath(UIBezierPath(roundedRect: vr, cornerRadius: min(2.2, vr.height * 0.14)).cgPath)
        }
        pdfSmartHighlightPreviewLayer.zPosition = 149
        pdfSmartHighlightPreviewLayer.path = path
        pdfSmartHighlightPreviewLayer.fillColor = UIColor(hex: settings.colorHex(for: .highlighter))
            .withAlphaComponent(CGFloat(settings.highlighterOpacity)).cgColor
    }

    func clearPDFSelectionOverlay() {
        guard !pdfSelectedLineRects.isEmpty || pdfTextSelectionFillLayer.path != nil else { return }
        pdfSelectedLineRects = []
        pdfSelectedString = ""
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pdfTextSelectionFillLayer.path = nil
        pdfTextSelectionHandlesLayer.path = nil
        CATransaction.commit()
    }

    private func updatePDFSelectionOverlay() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard !pdfSelectedLineRects.isEmpty,
              let first = pdfSelectedLineRects.first,
              let last = pdfSelectedLineRects.last else {
            pdfTextSelectionFillLayer.path = nil
            pdfTextSelectionHandlesLayer.path = nil
            return
        }
        let fillPath = CGMutablePath()
        for r in pdfSelectedLineRects {
            fillPath.addRect(viewRect(fromPage: r.insetBy(dx: -0.8, dy: -0.6)))
        }
        for overlay in [pdfTextSelectionFillLayer,pdfTextSelectionHandlesLayer] {
            overlay.zPosition = 150
            overlay.frame = bounds
            overlay.isHidden = false
        }
        pdfTextSelectionFillLayer.path = fillPath
        pdfTextSelectionFillLayer.fillColor = selectionTint.withAlphaComponent(0.22).cgColor

        let invZoom = 1.0 / max(zoomRenderScale, 0.5)
        let knobR: CGFloat = 5.6 * invZoom
        let firstV = viewRect(fromPage: first)
        let lastV = viewRect(fromPage: last)

        let handlePath = CGMutablePath()
        let stemW = max(1.6 * invZoom, 1.0)
        handlePath.addRect(CGRect(x: firstV.minX - stemW / 2, y: firstV.minY, width: stemW, height: firstV.height))
        handlePath.addEllipse(in: CGRect(x: firstV.minX - knobR, y: firstV.minY - knobR * 2, width: knobR * 2, height: knobR * 2))

        handlePath.addRect(CGRect(x: lastV.maxX - stemW / 2, y: lastV.minY, width: stemW, height: lastV.height))
        handlePath.addEllipse(in: CGRect(x: lastV.maxX - knobR, y: lastV.maxY, width: knobR * 2, height: knobR * 2))

        pdfTextSelectionHandlesLayer.path = handlePath
        pdfTextSelectionHandlesLayer.fillColor = selectionTint.cgColor
    }

    func hitsPDFSelectionHandle(atViewPoint viewPt: CGPoint) -> Bool {
        hitPDFSelectionHandle(at: viewPt) != nil
    }

    private func hitPDFSelectionHandle(at viewPt: CGPoint) -> Int? {
        guard !pdfSelectedLineRects.isEmpty,
              let first = pdfSelectedLineRects.first,
              let last = pdfSelectedLineRects.last else { return nil }
        let firstV = viewRect(fromPage: first)
        let lastV = viewRect(fromPage: last)
        let startKnob = CGPoint(x: firstV.minX, y: firstV.minY - 6 / max(zoomRenderScale, 0.5))
        let endKnob = CGPoint(x: lastV.maxX, y: lastV.maxY + 6 / max(zoomRenderScale, 0.5))
        let hitRadius = 26 / max(zoomRenderScale, 0.5)
        if hypot(viewPt.x - startKnob.x, viewPt.y - startKnob.y) <= hitRadius { return 0 }
        if hypot(viewPt.x - endKnob.x, viewPt.y - endKnob.y) <= hitRadius { return 1 }
        return nil
    }

    private func publishPDFTextSelection() {
        guard let model = textModel else { return }
        if pdfSelectedLineRects.isEmpty {
            if model.activePDFTextSelection?.pageIndex == pageIndex {
                model.activePDFTextSelection = nil
            }
            return
        }
        let union = pdfSelectedLineRects.reduce(CGRect.null) { $0.union($1) }
        model.activePDFTextSelection = ActivePDFTextSelection(
            pageIndex: pageIndex,
            text: pdfSelectedString,
            lineRects: pdfSelectedLineRects,
            screenBounds: globalScreenRect(forPageRect: union)
        )
    }

    private func armSmartHighlight(at point: CGPoint, viewLoc: CGPoint) {
        smartHighlightTimer?.invalidate()
        smartHighlightTimer = nil
        smartFillTimer?.invalidate()
        smartFillTimer = nil
        didTriggerSmartFill = false
        guard !isInfiniteWhiteboard, let pdfPage,
              PDFTextLayoutEngine.shared.shouldArmSmartHighlight(at: point, on: pdfPage) else { return }
        smartHighlightStartPoint = point
        smartHighlightStartView = viewLoc
        let timer = Timer(timeInterval: 0.34, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activeTouch != nil,
                      (self.lockedTool ?? self.settingsProvider().selectedTool) == .highlighter,
                      let hit = self.pdfWordAt(self.smartHighlightStartPoint) else { return }
                self.smartHighlightTimer = nil
                self.isSmartHighlightingPDF = true
                self.smartHighlightAnchorTokenRange = hit.tokenRange
                self.lastSmartHighlightRange = hit.tokenRange
                self.livePoints.removeAll()
                self.predictions.removeAll()
                if self.usingGPU {
                    self.gpuInk?.cancelActiveStroke()
                    self.usingGPU = false
                }
                self.smartHighlightText = hit.text
                self.smartHighlightRects = hit.rects
                self.renderSmartHighlightPreview()
                self.requestInkDisplay()
                self.smartHighlightStepHaptic()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        smartHighlightTimer = timer
    }

    private func closedPolygonArea(of stroke: InkStroke) -> CGFloat {
        let pts = stroke.points
        guard pts.count >= 3 else {
            let b = StrokeRenderer.closedFillPath(for: stroke).boundingBoxOfPath
            return b.isNull ? .greatestFiniteMagnitude : (b.width * b.height)
        }
        var sum: Double = 0
        let n = pts.count
        for i in 0..<n {
            let a = pts[i]
            let b = pts[(i + 1) % n]
            sum += a.x * b.y - b.x * a.y
        }
        let polyArea = abs(sum) * 0.5
        if polyArea > 1.0 { return CGFloat(polyArea) }
        let b = StrokeRenderer.closedFillPath(for: stroke).boundingBoxOfPath
        return b.isNull ? .greatestFiniteMagnitude : (b.width * b.height)
    }

    /// Fast zero-allocation bounding-box reject before computing closed-loop geometry or CGPath.
    private func quickBoundsContains(_ pagePt: CGPoint, in stroke: InkStroke) -> Bool {
        if stroke.shapeKind != nil {
            let b = InkGeometry.strokeBounds(stroke)
            return !b.isNull && b.insetBy(dx: -8, dy: -8).contains(pagePt)
        }
        guard let first = stroke.points.first else { return false }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in stroke.points {
            if p.x < minX { minX = p.x }
            if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y }
            if p.y > maxY { maxY = p.y }
        }
        let pad = max(4.0, stroke.baseWidth)
        let px = Double(pagePt.x), py = Double(pagePt.y)
        return px >= minX - pad && px <= maxX + pad && py >= minY - pad && py <= maxY + pad
    }

    private func fillableStroke(containing pagePt: CGPoint) -> InkStroke? {
        var best: (stroke: InkStroke, area: CGFloat)?
        for stroke in content.strokes.reversed() {
            guard isEditable(stroke.layerID), stroke.isFillOnlyRegion != true,
                  quickBoundsContains(pagePt, in: stroke),
                  stroke.isClosedFillable else { continue }
            let path = StrokeRenderer.closedFillPath(for: stroke)
            let bounds = path.boundingBoxOfPath
            guard !bounds.isNull, bounds.contains(pagePt), path.contains(pagePt, using: .evenOdd) else { continue }
            let area = closedPolygonArea(of: stroke)
            // Always prefer the strictly innermost (smallest enclosed area) closed loop containing the press point
            if best == nil || area < best!.area {
                best = (stroke, area)
            }
        }
        return best?.stroke
    }

    private func existingFillOnlyRegion(containing pagePt: CGPoint) -> InkStroke? {
        var best: (stroke: InkStroke, area: CGFloat)?
        for stroke in content.strokes.reversed() {
            guard isEditable(stroke.layerID), stroke.isFillOnlyRegion == true, stroke.shapeFilled == true,
                  quickBoundsContains(pagePt, in: stroke) else { continue }
            let path = StrokeRenderer.closedFillPath(for: stroke)
            let bounds = path.boundingBoxOfPath
            guard !bounds.isNull, bounds.contains(pagePt), path.contains(pagePt, using: .evenOdd) else { continue }
            let area = closedPolygonArea(of: stroke)
            if best == nil || area < best!.area {
                best = (stroke, area)
            }
        }
        return best?.stroke
    }

    private struct MultiStrokeEnclosedRegion {
        let polygon: [CGPoint]
        let holes: [[CGPoint]]
        let area: CGFloat
        let dominantTool: ToolKind
        let dominantColorHex: String
        let dominantOpacity: Double
        let layerID: UUID?
        let earliestContourStrokeID: UUID?
        let contourStrokeIDs: [UUID]
    }

    /// Samples a stroke's centerline polyline for barrier rasterization (handles both geometric shapes and freehand strokes).
    private func sampledBoundaryPolyline(for stroke: InkStroke) -> [CGPoint] {
        if stroke.tool == .shape || stroke.shapeKind != nil {
            let path = StrokeRenderer.shapeCGPath(for: stroke)
            var pts: [CGPoint] = []
            var cur = CGPoint.zero
            var start = CGPoint.zero
            path.applyWithBlock { elemPtr in
                let elem = elemPtr.pointee
                switch elem.type {
                case .moveToPoint:
                    cur = elem.points[0]
                    start = cur
                    pts.append(cur)
                case .addLineToPoint:
                    cur = elem.points[0]
                    pts.append(cur)
                case .addQuadCurveToPoint:
                    let p0 = cur, p1 = elem.points[0], p2 = elem.points[1]
                    for s in 1...8 {
                        let t: CGFloat = CGFloat(s) / 8.0
                        let mt: CGFloat = 1.0 - t
                        let w0: CGFloat = mt * mt
                        let w1: CGFloat = 2.0 * mt * t
                        let w2: CGFloat = t * t
                        let bx: CGFloat = w0 * p0.x + w1 * p1.x + w2 * p2.x
                        let by: CGFloat = w0 * p0.y + w1 * p1.y + w2 * p2.y
                        pts.append(CGPoint(x: bx, y: by))
                    }
                    cur = p2
                case .addCurveToPoint:
                    let p0 = cur, p1 = elem.points[0], p2 = elem.points[1], p3 = elem.points[2]
                    for s in 1...10 {
                        let t: CGFloat = CGFloat(s) / 10.0
                        let mt: CGFloat = 1.0 - t
                        let mt2: CGFloat = mt * mt
                        let t2: CGFloat = t * t
                        let w0: CGFloat = mt2 * mt
                        let w1: CGFloat = 3.0 * mt2 * t
                        let w2: CGFloat = 3.0 * mt * t2
                        let w3: CGFloat = t2 * t
                        let bx0: CGFloat = w0 * p0.x + w1 * p1.x
                        let bx1: CGFloat = w2 * p2.x + w3 * p3.x
                        let by0: CGFloat = w0 * p0.y + w1 * p1.y
                        let by1: CGFloat = w2 * p2.y + w3 * p3.y
                        pts.append(CGPoint(x: bx0 + bx1, y: by0 + by1))
                    }
                    cur = p3
                case .closeSubpath:
                    pts.append(start)
                    cur = start
                @unknown default:
                    break
                }
            }
            return pts
        }
        return stroke.points.map(\.cgPoint)
    }

    private func rdpSimplifyClosed(_ pts: [CGPoint], epsilon: CGFloat) -> [CGPoint] {
        guard pts.count > 4 else { return pts }
        func simplify(_ slice: ArraySlice<CGPoint>) -> [CGPoint] {
            guard slice.count > 2 else { return Array(slice) }
            let a = slice.first!, b = slice.last!
            let dx = b.x - a.x, dy = b.y - a.y
            let len = max(0.0001, hypot(dx, dy))
            var maxDist: CGFloat = 0
            var splitIdx = slice.startIndex
            for i in (slice.startIndex + 1)..<(slice.endIndex - 1) {
                let p = slice[i]
                let d = abs((p.x - a.x) * dy - (p.y - a.y) * dx) / len
                if d > maxDist {
                    maxDist = d
                    splitIdx = i
                }
            }
            if maxDist > epsilon {
                let left = simplify(slice[slice.startIndex...splitIdx])
                let right = simplify(slice[splitIdx..<slice.endIndex])
                return Array(left.dropLast()) + right
            }
            return [a, b]
        }
        let mid = pts.count / 2
        let firstHalf = simplify(pts[0...mid])
        var secondSlice = Array(pts[mid..<pts.count])
        secondSlice.append(pts[0])
        let secondHalf = simplify(secondSlice[0..<secondSlice.count])
        let combined = Array(firstHalf.dropLast()) + Array(secondHalf.dropLast())
        return combined.count >= 3 ? combined : pts
    }

    /// Detects an enclosed region around `pagePt` formed by 1 or more separate strokes (even across different tools)
    /// using local flood fill, automatic smooth open-gap bridging, high-res tight refinement, and vector-snapped contour fitting.
    private func detectMultiStrokeEnclosedRegion(
        at pagePt: CGPoint,
        settings: ToolSettings
    ) -> MultiStrokeEnclosedRegion? {
        let searchLimit: CGFloat = isInfiniteWhiteboard
            ? max(visibleWorldRect.width, visibleWorldRect.height, 420) * 0.95
            : max(pageSize.width, pageSize.height, 420)
        let searchBox = CGRect(x: pagePt.x - searchLimit, y: pagePt.y - searchLimit,
                               width: searchLimit * 2, height: searchLimit * 2)

        var candidates: [(indexInContent: Int, stroke: InkStroke, bounds: CGRect, poly: [CGPoint])] = []
        var unionRect = CGRect(x: pagePt.x - 10, y: pagePt.y - 10, width: 20, height: 20)
        for (idx, s) in content.strokes.enumerated() {
            guard isEditable(s.layerID), s.isFillOnlyRegion != true, s.tool != .eraser, s.points.count >= 2 else { continue }
            let sb = InkGeometry.strokeBounds(s).insetBy(dx: -CGFloat(s.baseWidth) - 4, dy: -CGFloat(s.baseWidth) - 4)
            guard sb.intersects(searchBox) else { continue }
            let poly = sampledBoundaryPolyline(for: s)
            guard poly.count >= 2 else { continue }
            candidates.append((idx, s, sb, poly))
            unionRect = unionRect.union(sb)
        }
        guard !candidates.isEmpty else { return nil }
        // Bound candidate count on massive dense whiteboards (e.g. 4,000+ strokes) so gap-bridging stays O(1).
        if candidates.count > 120 {
            candidates.sort { a, b in
                let ax = min(max(pagePt.x, a.bounds.minX), a.bounds.maxX) - pagePt.x
                let ay = min(max(pagePt.y, a.bounds.minY), a.bounds.maxY) - pagePt.y
                let bx = min(max(pagePt.x, b.bounds.minX), b.bounds.maxX) - pagePt.x
                let by = min(max(pagePt.y, b.bounds.minY), b.bounds.maxY) - pagePt.y
                return (ax * ax + ay * ay) < (bx * bx + by * by)
            }
            candidates.removeSubrange(120..<candidates.count)
            unionRect = CGRect(x: pagePt.x - 10, y: pagePt.y - 10, width: 20, height: 20)
            for c in candidates { unionRect = unionRect.union(c.bounds) }
        }

        // Clamp grid domain to a local window around candidate strokes (padded so leaks reach border).
        let clampedUnion = unionRect.intersection(searchBox).insetBy(dx: -16, dy: -16)
        guard !clampedUnion.isEmpty, clampedUnion.width >= 12, clampedUnion.height >= 12 else { return nil }

        // Build smooth Hermite bridge polyline between two open endpoints along their local tangents.
        func hermiteBridge(from a: CGPoint, tangentA: CGPoint, to b: CGPoint, tangentB: CGPoint) -> [CGPoint] {
            let d = hypot(b.x - a.x, b.y - a.y)
            let handle = min(d * 0.38, 14.0)
            let c1 = CGPoint(x: a.x + tangentA.x * handle, y: a.y + tangentA.y * handle)
            let c2 = CGPoint(x: b.x + tangentB.x * handle, y: b.y + tangentB.y * handle)
            let steps = max(6, min(14, Int(ceil(d / 2.0))))
            var pts: [CGPoint] = []
            pts.reserveCapacity(steps + 1)
            for s in 0...steps {
                let t = CGFloat(s) / CGFloat(steps)
                let mt = 1.0 - t
                let w0 = mt * mt * mt
                let w1 = 3.0 * mt * mt * t
                let w2 = 3.0 * mt * t * t
                let w3 = t * t * t
                pts.append(CGPoint(
                    x: w0 * a.x + w1 * c1.x + w2 * c2.x + w3 * b.x,
                    y: w0 * a.y + w1 * c1.y + w2 * c2.y + w3 * b.y
                ))
            }
            return pts
        }

        func endTangent(of poly: [CGPoint], atEnd: Bool) -> CGPoint {
            let p0 = atEnd ? poly[poly.count - 1] : poly[0]
            var idx = atEnd ? max(0, poly.count - 2) : min(poly.count - 1, 1)
            var steps = 0
            if atEnd {
                while idx > 0 && steps < 12 && hypot(p0.x - poly[idx].x, p0.y - poly[idx].y) < 2.5 {
                    idx -= 1
                    steps += 1
                }
            } else {
                while idx < poly.count - 1 && steps < 12 && hypot(p0.x - poly[idx].x, p0.y - poly[idx].y) < 2.5 {
                    idx += 1
                    steps += 1
                }
            }
            let p1 = poly[idx]
            let dx = p0.x - p1.x, dy = p0.y - p1.y
            let len = hypot(dx, dy)
            return len > 1e-4 ? CGPoint(x: dx / len, y: dy / len) : .zero
        }

        func buildOpenGapBridges(in domain: CGRect, maxGapOverride: CGFloat? = nil) -> [(poly: [CGPoint], width: CGFloat, candidateIdx: Int)] {
            var bridges: [(poly: [CGPoint], width: CGFloat, candidateIdx: Int)] = []
            func closestPointOnPoly(_ p: CGPoint, poly: [CGPoint]) -> (dist: CGFloat, pt: CGPoint) {
                var bestD2 = CGFloat.greatestFiniteMagnitude
                var bestQ = poly[0]
                for k in 0..<(poly.count - 1) {
                    let a = poly[k], b = poly[k + 1]
                    let dx = b.x - a.x, dy = b.y - a.y
                    let len2 = dx * dx + dy * dy
                    let t: CGFloat = len2 > 1e-6 ? min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0
                    let q = CGPoint(x: a.x + dx * t, y: a.y + dy * t)
                    let d2 = (p.x - q.x) * (p.x - q.x) + (p.y - q.y) * (p.y - q.y)
                    if d2 < bestD2 {
                        bestD2 = d2
                        bestQ = q
                    }
                }
                return (sqrt(bestD2), bestQ)
            }

            // 1) Bridge small self-closure gaps on open single strokes (e.g. an open triangle).
            for (cIdx, entry) in candidates.enumerated() where entry.poly.count >= 5 && entry.bounds.intersects(domain) {
                let pStart = entry.poly.first!
                let pEnd = entry.poly.last!
                let gap = hypot(pEnd.x - pStart.x, pEnd.y - pStart.y)
                let minSpan = min(entry.bounds.width, entry.bounds.height)
                let selfLimit = maxGapOverride ?? max(24.0, min(42.0, max(minSpan * 0.36, CGFloat(entry.stroke.baseWidth) * 4.5)))
                if gap > 0.3 && gap <= selfLimit {
                    let tEnd = endTangent(of: entry.poly, atEnd: true)
                    let tStart = endTangent(of: entry.poly, atEnd: false)
                    bridges.append((hermiteBridge(from: pEnd, tangentA: tEnd, to: pStart, tangentB: tStart),
                                    max(1.2, CGFloat(entry.stroke.baseWidth)), cIdx))
                }
            }
            // 2) Bridge closest dangling endpoint gaps across distinct candidate strokes (tip-to-tip & tip-to-segment T-junctions).
            struct EndTip { let cIdx: Int; let pt: CGPoint; let tan: CGPoint; let w: CGFloat }
            var tips: [EndTip] = []
            for (cIdx, entry) in candidates.enumerated() where entry.stroke.shapeKind == nil && entry.bounds.intersects(domain) {
                tips.append(EndTip(cIdx: cIdx, pt: entry.poly.first!, tan: endTangent(of: entry.poly, atEnd: false), w: CGFloat(entry.stroke.baseWidth)))
                tips.append(EndTip(cIdx: cIdx, pt: entry.poly.last!, tan: endTangent(of: entry.poly, atEnd: true), w: CGFloat(entry.stroke.baseWidth)))
            }
            let crossLimit: CGFloat = maxGapOverride ?? max(18.0, min(28.0, max(domain.width, domain.height) * 0.08))
            var bridgedTips = Set<Int>()
            for i in 0..<tips.count {
                var bestJ = -1
                var bestD = crossLimit * 0.75
                for j in (i + 1)..<tips.count where tips[j].cIdx != tips[i].cIdx {
                    let d = hypot(tips[j].pt.x - tips[i].pt.x, tips[j].pt.y - tips[i].pt.y)
                    if d > 0.3 && d < bestD {
                        bestD = d
                        bestJ = j
                    }
                }
                if bestJ >= 0 {
                    bridgedTips.insert(i)
                    bridgedTips.insert(bestJ)
                    bridges.append((hermiteBridge(from: tips[i].pt, tangentA: tips[i].tan, to: tips[bestJ].pt, tangentB: tips[bestJ].tan),
                                    max(1.2, (tips[i].w + tips[bestJ].w) * 0.5), tips[i].cIdx))
                }
            }
            let segLimit = maxGapOverride ?? min(16.0, crossLimit)
            for (i, tip) in tips.enumerated() where !bridgedTips.contains(i) {
                var bestD = segLimit
                var bestQ: CGPoint? = nil
                var bestW = tip.w
                for (cj, entry) in candidates.enumerated() where cj != tip.cIdx && entry.poly.count >= 2 {
                    guard entry.bounds.insetBy(dx: -segLimit, dy: -segLimit).contains(tip.pt) else { continue }
                    let hit = closestPointOnPoly(tip.pt, poly: entry.poly)
                    if hit.dist > 0.3 && hit.dist < bestD {
                        bestD = hit.dist
                        bestQ = hit.pt
                        bestW = CGFloat(entry.stroke.baseWidth)
                    }
                }
                if let q = bestQ {
                    bridges.append((hermiteBridge(from: tip.pt, tangentA: tip.tan, to: q, tangentB: .zero),
                                    max(1.2, (tip.w + bestW) * 0.5), tip.cIdx))
                }
            }
            return bridges
        }

        struct FloodResult {
            let touchedBorder: Bool
            let cols: Int
            let rows: Int
            let cellSize: CGFloat
            let originX: CGFloat
            let originY: CGFloat
            let ownerGrid: [Int32]
            let centerGrid: [UInt8]
            let visited: [UInt8]
            let queue: [Int]
            let boundaryHits: [Int]
            let maxHalfThickPx: Int
            let worldBounds: CGRect
        }

        func runFlood(domain: CGRect, maxDim: CGFloat, bridges: [(poly: [CGPoint], width: CGFloat, candidateIdx: Int)], maxTotalSteps: Int) -> FloodResult? {
            let cellSize = max(0.05, max(domain.width, domain.height) / maxDim)
            let cols = min(Int(maxDim) + 20, max(16, Int(ceil(domain.width / cellSize)) + 2))
            let rows = min(Int(maxDim) + 20, max(16, Int(ceil(domain.height / cellSize)) + 2))
            let originX = domain.minX - cellSize
            let originY = domain.minY - cellSize
            let total = cols * rows
            let startCol = Int(floor((pagePt.x - originX) / cellSize))
            let startRow = Int(floor((pagePt.y - originY) / cellSize))
            guard startCol > 0, startCol < cols - 1, startRow > 0, startRow < rows - 1 else { return nil }

            var ownerGrid = [Int32](repeating: -1, count: total)
            var centerGrid = [UInt8](repeating: 0, count: total)
            var maxHalfThickPx = 1

            func rasterizePolyline(_ poly: [CGPoint], cid: Int32, strokeWidth: CGFloat) {
                guard poly.count >= 2 else { return }
                let halfThickPx = max(1, Int(round((strokeWidth * 0.5 + 0.35) / cellSize)))
                if halfThickPx > maxHalfThickPx { maxHalfThickPx = halfThickPx }
                let r2 = halfThickPx * halfThickPx
                for i in 0..<(poly.count - 1) {
                    let p0 = poly[i], p1 = poly[i + 1]
                    if max(p0.x, p1.x) < domain.minX - strokeWidth || min(p0.x, p1.x) > domain.maxX + strokeWidth ||
                       max(p0.y, p1.y) < domain.minY - strokeWidth || min(p0.y, p1.y) > domain.maxY + strokeWidth {
                        continue
                    }
                    let dist = hypot(p1.x - p0.x, p1.y - p0.y)
                    let steps = max(1, Int(ceil(dist / (cellSize * 0.25))))
                    var prevGX: Int? = nil
                    var prevGY: Int? = nil
                    for s in 0...steps {
                        let t = CGFloat(s) / CGFloat(steps)
                        let gx = Int(floor((p0.x + (p1.x - p0.x) * t - originX) / cellSize))
                        let gy = Int(floor((p0.y + (p1.y - p0.y) * t - originY) / cellSize))
                        if gx >= 0 && gx < cols && gy >= 0 && gy < rows {
                            centerGrid[gy * cols + gx] = 1
                            // Ensure 4-connected supercover continuity on centerGrid so dilation never jumps diagonally across it.
                            if let pgx = prevGX, let pgy = prevGY, abs(gx - pgx) == 1 && abs(gy - pgy) == 1 {
                                if pgx >= 0 && pgx < cols {
                                    centerGrid[gy * cols + pgx] = 1
                                }
                            }
                            prevGX = gx
                            prevGY = gy
                        } else {
                            prevGX = nil
                            prevGY = nil
                        }
                        let minY = max(0, gy - halfThickPx), maxY = min(rows - 1, gy + halfThickPx)
                        let minX = max(0, gx - halfThickPx), maxX = min(cols - 1, gx + halfThickPx)
                        if minY > maxY || minX > maxX { continue }
                        for yy in minY...maxY {
                            let dy = yy - gy
                            let dy2 = dy * dy
                            let rowBase = yy * cols
                            for xx in minX...maxX {
                                let dx = xx - gx
                                if dx * dx + dy2 <= r2 {
                                    ownerGrid[rowBase + xx] = cid
                                }
                            }
                        }
                    }
                }
            }

            for (cIdx, entry) in candidates.enumerated() {
                rasterizePolyline(entry.poly, cid: Int32(cIdx), strokeWidth: CGFloat(entry.stroke.baseWidth))
            }
            for br in bridges {
                rasterizePolyline(br.poly, cid: Int32(br.candidateIdx), strokeWidth: br.width)
            }
            if ownerGrid[startRow * cols + startCol] >= 0 { return nil }

            var visited = [UInt8](repeating: 0, count: total)
            var queue: [Int] = []
            queue.reserveCapacity(min(total, 8192))
            let startIdx = startRow * cols + startCol
            visited[startIdx] = 1
            queue.append(startIdx)
            var boundaryHits = [Int](repeating: 0, count: candidates.count)
            var head = 0
            var touchedBorder = false
            var minXCell = startCol, maxXCell = startCol, minYCell = startRow, maxYCell = startRow
            while head < queue.count && head < maxTotalSteps {
                let idx = queue[head]
                head += 1
                let cx = idx % cols
                let cy = idx / cols
                if cx == 0 || cx == cols - 1 || cy == 0 || cy == rows - 1 {
                    touchedBorder = true
                    break
                }
                if cx < minXCell { minXCell = cx } else if cx > maxXCell { maxXCell = cx }
                if cy < minYCell { minYCell = cy } else if cy > maxYCell { maxYCell = cy }
                let neighbors = [idx - 1, idx + 1, idx - cols, idx + cols]
                for nIdx in neighbors {
                    let owner = ownerGrid[nIdx]
                    if owner >= 0 {
                        boundaryHits[Int(owner)] += 1
                    } else if visited[nIdx] == 0 {
                        visited[nIdx] = 1
                        queue.append(nIdx)
                    }
                }
            }
            let wb = CGRect(
                x: originX + CGFloat(minXCell) * cellSize,
                y: originY + CGFloat(minYCell) * cellSize,
                width: CGFloat(max(1, maxXCell - minXCell + 1)) * cellSize,
                height: CGFloat(max(1, maxYCell - minYCell + 1)) * cellSize
            )
            return FloodResult(
                touchedBorder: touchedBorder, cols: cols, rows: rows, cellSize: cellSize,
                originX: originX, originY: originY, ownerGrid: ownerGrid, centerGrid: centerGrid,
                visited: visited, queue: queue, boundaryHits: boundaryHits, maxHalfThickPx: maxHalfThickPx,
                worldBounds: wb
            )
        }

        // Pass 1: try local neighborhood first on wide pages so small enclosed shapes aren't swallowed by coarse cells.
        // Always pre-seal hairline multi-stroke T-junction gaps (<= 6.5pt) so nested inner holes don't leak internally.
        var activeBridges: [(poly: [CGPoint], width: CGFloat, candidateIdx: Int)] = []
        var pass1: FloodResult? = nil
        if max(clampedUnion.width, clampedUnion.height) > 320.0 {
            let localW: CGFloat = 180.0
            let localRect = CGRect(x: pagePt.x - localW, y: pagePt.y - localW, width: localW * 2, height: localW * 2)
            let localCands = candidates.filter { $0.bounds.intersects(localRect) }
            if !localCands.isEmpty {
                var localUnion = CGRect(x: pagePt.x - 10, y: pagePt.y - 10, width: 20, height: 20)
                for c in localCands { localUnion = localUnion.union(c.bounds) }
                let localDomain = localUnion.insetBy(dx: -16, dy: -16)
                let hairlineLocal = buildOpenGapBridges(in: localDomain, maxGapOverride: 6.5)
                let p1Local = runFlood(domain: localDomain, maxDim: 240, bridges: hairlineLocal, maxTotalSteps: 80000)
                if let p1 = p1Local, !p1.touchedBorder {
                    activeBridges = hairlineLocal
                    pass1 = p1
                } else {
                    let localBridges = buildOpenGapBridges(in: localDomain)
                    if !localBridges.isEmpty,
                       let p1Br = runFlood(domain: localDomain, maxDim: 240, bridges: localBridges, maxTotalSteps: 80000),
                       !p1Br.touchedBorder {
                        activeBridges = localBridges
                        pass1 = p1Br
                    }
                }
            }
        }
        if pass1 == nil {
            let hairlineFull = buildOpenGapBridges(in: clampedUnion, maxGapOverride: 6.5)
            pass1 = runFlood(domain: clampedUnion, maxDim: 240, bridges: hairlineFull, maxTotalSteps: 80000)
            if let p1 = pass1, !p1.touchedBorder {
                activeBridges = hairlineFull
            } else {
                let bridges = buildOpenGapBridges(in: clampedUnion)
                if !bridges.isEmpty {
                    activeBridges = bridges
                    pass1 = runFlood(domain: clampedUnion, maxDim: 240, bridges: bridges, maxTotalSteps: 80000)
                }
            }
        }
        guard let coarse = pass1, !coarse.touchedBorder else { return nil }

        // Pass 2: tight sub-pixel high-resolution grid around ONLY the discovered enclosed region!
        let maxW = candidates.reduce(CGFloat(2.0)) { max($0, CGFloat($1.stroke.baseWidth)) }
        let tightPad = max(8.0, maxW * 2.2, max(coarse.worldBounds.width, coarse.worldBounds.height) * 0.14)
        let tightDomain = coarse.worldBounds.insetBy(dx: -tightPad, dy: -tightPad)
        var fineOpt = runFlood(domain: tightDomain, maxDim: 560, bridges: activeBridges, maxTotalSteps: 360000)
        // If Pass 1's coarser pixels masked an open gap (> 6.5pt) that opens up at 560x560, retry Pass 2 with full gap bridges.
        if fineOpt == nil || fineOpt!.touchedBorder {
            let fullBridges = buildOpenGapBridges(in: tightDomain)
            if fullBridges.count > activeBridges.count || activeBridges.isEmpty, !fullBridges.isEmpty {
                activeBridges = fullBridges
                fineOpt = runFlood(domain: tightDomain, maxDim: 560, bridges: activeBridges, maxTotalSteps: 360000)
            }
        }
        guard let fine = fineOpt, !fine.touchedBorder else { return nil }

        let cellSize = fine.cellSize
        let cols = fine.cols
        let rows = fine.rows
        let originX = fine.originX
        let originY = fine.originY
        var visited = fine.visited
        let ownerGrid = fine.ownerGrid
        let centerGrid = fine.centerGrid
        let queue = fine.queue
        let boundaryHits = fine.boundaryHits
        let maxHalfThickPx = fine.maxHalfThickPx

        let interiorCells = queue.count
        let enclosedArea = CGFloat(interiorCells) * cellSize * cellSize
        guard enclosedArea >= 48 else { return nil }

        // Compute contour share by ToolKind and pick the dominant tool + representative stroke.
        var toolWeights: [ToolKind: Int] = [:]
        var earliestContentIndex = Int.max
        var earliestStrokeID: UUID? = nil
        var contourStrokeIDs: [UUID] = []
        for (cIdx, hits) in boundaryHits.enumerated() where hits > 0 {
            let entry = candidates[cIdx]
            contourStrokeIDs.append(entry.stroke.id)
            toolWeights[entry.stroke.tool, default: 0] += hits
            if entry.indexInContent < earliestContentIndex {
                earliestContentIndex = entry.indexInContent
                earliestStrokeID = entry.stroke.id
            }
        }
        guard let dominantTool = toolWeights.max(by: { $0.value < $1.value })?.key else { return nil }

        // Within the winning tool category, pick the stroke with the largest perimeter share for color/opacity/layer.
        var bestStroke: InkStroke? = nil
        var bestStrokeHits = -1
        for (cIdx, hits) in boundaryHits.enumerated() where hits > 0 {
            let s = candidates[cIdx].stroke
            if s.tool == dominantTool && hits > bestStrokeHits {
                bestStrokeHits = hits
                bestStroke = s
            }
        }
        guard let rep = bestStroke else { return nil }

        let domOpacity: Double = {
            switch dominantTool {
            case .highlighter:
                return rep.highlighterOpacity ?? settings.highlighterOpacity
            case .pencil:
                return rep.pencilOpacity ?? settings.pencilOpacity
            default:
                return 1.0
            }
        }()

        // Dilate the flood-filled mask outward into adjacent barrier cells ONLY up to the 1px stroke centerline (`centerGrid`).
        var filledCells = queue
        var frontier = queue
        let dilateRings = max(2, maxHalfThickPx + 2)
        for _ in 0..<dilateRings {
            var nextFrontier: [Int] = []
            for idx in frontier {
                if centerGrid[idx] != 0 { continue }
                let cx = idx % cols
                let cy = idx / cols
                guard cx > 1 && cx < cols - 2 && cy > 1 && cy < rows - 2 else { continue }
                let neighbors = [
                    idx - 1, idx + 1, idx - cols, idx + cols
                ]
                for nIdx in neighbors where visited[nIdx] == 0 && ownerGrid[nIdx] >= 0 {
                    visited[nIdx] = 1
                    nextFrontier.append(nIdx)
                    filledCells.append(nIdx)
                }
            }
            if nextFrontier.isEmpty { break }
            frontier = nextFrontier
        }

        // Trace ALL closed boundary loops (outer wall + any inner nested hole islands) using directed grid edges.
        let strideV = cols + 1
        var outgoing: [Int: [Int]] = [:]
        outgoing.reserveCapacity(filledCells.count)

        for idx in filledCells {
            let c = idx % cols
            let r = idx / cols
            let tl = r * strideV + c
            let tr = tl + 1
            let bl = (r + 1) * strideV + c
            let br = bl + 1
            if visited[idx - cols] == 0 {
                outgoing[tl, default: []].append(tr)
            }
            if visited[idx + 1] == 0 {
                outgoing[tr, default: []].append(br)
            }
            if visited[idx + cols] == 0 {
                outgoing[br, default: []].append(bl)
            }
            if visited[idx - 1] == 0 {
                outgoing[bl, default: []].append(tl)
            }
        }
        guard !outgoing.isEmpty else { return nil }

        var rawLoops: [[CGPoint]] = []
        let totalEdgesBudget = max(128, filledCells.count * 4)
        var consumedEdges = 0
        while let startEdgeKey = outgoing.keys.min(), let startNextKey = outgoing[startEdgeKey]?.first, consumedEdges < totalEdgesBudget {
            var loopVerts: [CGPoint] = []
            var curKey = startEdgeKey
            var nextKey = startNextKey
            var prevDir = (1, 0)
            var steps = 0
            let maxSteps = max(64, totalEdgesBudget)
            while steps < maxSteps {
                let vx = curKey % strideV
                let vy = curKey / strideV
                loopVerts.append(CGPoint(x: originX + CGFloat(vx) * cellSize,
                                         y: originY + CGFloat(vy) * cellSize))
                if var list = outgoing[curKey], let pos = list.firstIndex(of: nextKey) {
                    list.remove(at: pos)
                    if list.isEmpty {
                        outgoing.removeValue(forKey: curKey)
                    } else {
                        outgoing[curKey] = list
                    }
                    consumedEdges += 1
                } else {
                    break
                }
                if nextKey == startEdgeKey { break }
                let nx = nextKey % strideV
                let ny = nextKey / strideV
                prevDir = (nx - vx, ny - vy)
                guard let nextList = outgoing[nextKey], !nextList.isEmpty else { break }
                let chosen: Int
                if nextList.count == 1 {
                    chosen = nextList[0]
                } else {
                    let rightDir = (-prevDir.1, prevDir.0)
                    let straightDir = prevDir
                    let leftDir = (prevDir.1, -prevDir.0)
                    let prefOrder = [rightDir, straightDir, leftDir]
                    var pick = nextList[0]
                    var bestRank = 99
                    for cand in nextList {
                        let d = ((cand % strideV) - nx, (cand / strideV) - ny)
                        if let rank = prefOrder.firstIndex(where: { $0.0 == d.0 && $0.1 == d.1 }), rank < bestRank {
                            bestRank = rank
                            pick = cand
                        }
                    }
                    chosen = pick
                }
                curKey = nextKey
                nextKey = chosen
                steps += 1
            }
            if loopVerts.count >= 3 {
                rawLoops.append(loopVerts)
            }
        }
        guard !rawLoops.isEmpty else { return nil }

        var barrierPolys: [[CGPoint]] = []
        for (cIdx, hits) in boundaryHits.enumerated() where hits > 0 {
            barrierPolys.append(candidates[cIdx].poly)
        }
        for br in activeBridges {
            barrierPolys.append(br.poly)
        }

        func snapToBarriers(_ verts: inout [CGPoint], maxDist: CGFloat) {
            guard !barrierPolys.isEmpty else { return }
            let maxD2 = maxDist * maxDist
            for i in 0..<verts.count {
                let p = verts[i]
                var bestPt = p
                var bestD2 = maxD2
                for poly in barrierPolys where poly.count >= 2 {
                    for k in 0..<(poly.count - 1) {
                        let a = poly[k], b = poly[k + 1]
                        let dx = b.x - a.x, dy = b.y - a.y
                        let len2 = dx * dx + dy * dy
                        let t: CGFloat = len2 > 1e-6 ? min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0
                        let q = CGPoint(x: a.x + dx * t, y: a.y + dy * t)
                        let d2 = (p.x - q.x) * (p.x - q.x) + (p.y - q.y) * (p.y - q.y)
                        if d2 < bestD2 {
                            bestD2 = d2
                            bestPt = q
                        }
                    }
                }
                verts[i] = bestPt
            }
        }

        func smoothAndSnapLoop(_ raw: [CGPoint]) -> [CGPoint]? {
            var vectorVerts = rdpSimplifyClosed(raw, epsilon: cellSize * 0.90)
            guard vectorVerts.count >= 3 else { return nil }
            snapToBarriers(&vectorVerts, maxDist: max(cellSize * 4.5, maxW * 0.65))
            // Corner-aware Taubin non-shrinking smoothing eliminates sub-grid sawteeth along curves while locking >30° corners.
            if vectorVerts.count >= 4 {
                for _ in 0..<2 {
                    for weight in [CGFloat(0.36), CGFloat(-0.37)] {
                        let n = vectorVerts.count
                        var next = [CGPoint](repeating: .zero, count: n)
                        for i in 0..<n {
                            let a = vectorVerts[(i + n - 1) % n]
                            let b = vectorVerts[i]
                            let c = vectorVerts[(i + 1) % n]
                            let v1x = b.x - a.x, v1y = b.y - a.y
                            let v2x = c.x - b.x, v2y = c.y - b.y
                            let m1 = hypot(v1x, v1y), m2 = hypot(v2x, v2y)
                            let cosA = (m1 > 1e-4 && m2 > 1e-4) ? (v1x * v2x + v1y * v2y) / (m1 * m2) : 1.0
                            if cosA < 0.86 {
                                next[i] = b
                            } else {
                                let mx = (a.x + c.x) * 0.5
                                let my = (a.y + c.y) * 0.5
                                next[i] = CGPoint(x: b.x + (mx - b.x) * weight,
                                                  y: b.y + (my - b.y) * weight)
                            }
                        }
                        vectorVerts = next
                    }
                }
                snapToBarriers(&vectorVerts, maxDist: cellSize * 2.2)
            }
            let simplified = rdpSimplifyClosed(vectorVerts, epsilon: max(0.04, cellSize * 0.14))
            return simplified.count >= 3 ? simplified : nil
        }

        func polygonArea(_ pts: [CGPoint]) -> CGFloat {
            guard pts.count >= 3 else { return 0 }
            var sum: CGFloat = 0
            for i in 0..<pts.count {
                let a = pts[i], b = pts[(i + 1) % pts.count]
                sum += a.x * b.y - b.x * a.y
            }
            return abs(sum) * 0.5
        }

        let processedLoops = rawLoops.compactMap { raw -> (pts: [CGPoint], area: CGFloat)? in
            guard let smooth = smoothAndSnapLoop(raw) else { return nil }
            let a = polygonArea(smooth)
            return a >= max(16.0, cellSize * cellSize * 8.0) ? (smooth, a) : nil
        }.sorted { $0.area > $1.area }
        guard let outerLoop = processedLoops.first else { return nil }
        let holeLoops = Array(processedLoops.dropFirst().map(\.pts))

        return MultiStrokeEnclosedRegion(
            polygon: outerLoop.pts,
            holes: holeLoops,
            area: enclosedArea,
            dominantTool: dominantTool,
            dominantColorHex: rep.colorHex,
            dominantOpacity: domOpacity,
            layerID: rep.layerID ?? activeLayerID,
            earliestContourStrokeID: earliestStrokeID,
            contourStrokeIDs: contourStrokeIDs
        )
    }

    private func hasPotentialFillTarget(at point: CGPoint) -> Bool {
        // Strict O(1) check on touchesBegan: never scan all strokes or allocate CGPaths synchronously on pen-down!
        // Actual closed-loop / fill-region hit-testing runs only after the 420-540ms stationary hold timer fires.
        content.strokes.contains {
            isEditable($0.layerID) && $0.tool != .eraser && ($0.points.count >= 2 || $0.isFillOnlyRegion == true)
        }
    }

    private func screenPoint(for touch: UITouch) -> CGPoint {
        if let win = window {
            return touch.preciseLocation(in: win)
        }
        let loc = touch.preciseLocation(in: self)
        let z = max(zoomRenderScale, 0.25)
        return CGPoint(x: loc.x * z, y: loc.y * z)
    }

    private func recordCommittedStrokeForSmartFillGuard(_ stroke: InkStroke, isExplicitShape: Bool) {
        let now = CACurrentMediaTime()
        if isExplicitShape || stroke.shapeKind != nil || stroke.isFillOnlyRegion == true {
            recentHandwritingEndTimes.removeAll(keepingCapacity: true)
            lastHandwritingLiftTime = 0
            lastHandwritingSpanScreen = 0
            return
        }
        guard stroke.points.count >= 2 else { return }
        var minX = stroke.points[0].x, maxX = minX
        var minY = stroke.points[0].y, maxY = minY
        for p in stroke.points {
            if p.x < minX { minX = p.x }
            if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y }
            if p.y > maxY { maxY = p.y }
        }
        let screenScale = scaleX * max(zoomRenderScale, 0.25)
        let spanScreen = hypot(maxX - minX, maxY - minY) * screenScale
        // If user just drew a closed loop (e.g. circle/box), clear writing-burst suppression
        // so they can immediately long-press inside the shape they just drew to fill it.
        if let first = stroke.points.first, let last = stroke.points.last {
            let gapScreen = hypot(last.x - first.x, last.y - first.y) * screenScale
            if spanScreen >= 26 && gapScreen <= max(14, spanScreen * 0.22) {
                recentHandwritingEndTimes.removeAll(keepingCapacity: true)
                lastHandwritingLiftTime = 0
                lastHandwritingSpanScreen = 0
                return
            }
        }
        recentHandwritingEndTimes.removeAll { now - $0 > 1.8 }
        if spanScreen < 72 || recentHandwritingEndTimes.count >= 2 {
            recentHandwritingEndTimes.append(now)
        }
        lastHandwritingLiftTime = now
        lastHandwritingSpanScreen = spanScreen
    }

    private func updateSmartFillMotion(for touch: UITouch, event: UIEvent?) {
        guard smartFillTimer != nil else { return }
        let samples = event?.coalescedTouches(for: touch) ?? [touch]
        for sample in samples {
            let pt = screenPoint(for: sample)
            let stepDist = hypot(pt.x - smartFillLastScreen.x, pt.y - smartFillLastScreen.y)
            // Ignore sub-0.35pt 240Hz Apple Pencil digitizer micro-jitter while held still.
            if stepDist >= 0.35 {
                smartFillTravelScreen += stepDist
                smartFillLastScreen = pt
            }
            let radius = hypot(pt.x - smartFillStartScreen.x, pt.y - smartFillStartScreen.y)
            if radius > smartFillMaxRadiusScreen {
                smartFillMaxRadiusScreen = radius
            }
            if smartFillMaxRadiusScreen > Self.smartFillMaxRadiusPt
                || smartFillTravelScreen > Self.smartFillMaxTravelPt {
                smartFillTimer?.invalidate()
                smartFillTimer = nil
                return
            }
        }
    }

    private func liveStrokeScreenTravelAndSpan() -> (travel: CGFloat, span: CGFloat) {
        guard livePoints.count >= 2 else { return (0, 0) }
        let screenScale = scaleX * max(zoomRenderScale, 0.25)
        var travel: Double = 0
        var minX = livePoints[0].x, maxX = minX
        var minY = livePoints[0].y, maxY = minY
        for i in 1..<livePoints.count {
            let a = livePoints[i - 1], b = livePoints[i]
            travel += hypot(b.x - a.x, b.y - a.y)
            if b.x < minX { minX = b.x }
            if b.x > maxX { maxX = b.x }
            if b.y < minY { minY = b.y }
            if b.y > maxY { maxY = b.y }
        }
        return (CGFloat(travel) * screenScale, CGFloat(hypot(maxX - minX, maxY - minY)) * screenScale)
    }

    private func armSmartFill(at point: CGPoint, touch: UITouch, tool: ToolKind, settings: ToolSettings) {
        smartFillTimer?.invalidate()
        smartFillTimer = nil
        didTriggerSmartFill = false
        guard !UserDefaults.standard.bool(forKey: "noFill") else { return }

        let now = CACurrentMediaTime()
        recentHandwritingEndTimes.removeAll { now - $0 > 1.8 }
        let sinceLastLift = now - lastHandwritingLiftTime
        if tool != .shape {
            // Suppress smart-fill arming only during rapid back-to-back handwriting bursts
            // so continuous writing never misfires, while deliberate pauses fill immediately.
            if sinceLastLift < 0.24 && lastHandwritingSpanScreen < 58 {
                return
            }
            if recentHandwritingEndTimes.count >= 3 && sinceLastLift < 0.52 {
                return
            }
        }
        guard hasPotentialFillTarget(at: point) else { return }

        let startScreen = screenPoint(for: touch)
        smartFillStartPage = point
        smartFillStartView = touch.location(in: self)
        smartFillStartScreen = startScreen
        smartFillLastScreen = startScreen
        smartFillMaxRadiusScreen = 0
        smartFillTravelScreen = 0
        let selectedTool = tool
        let selectedHex = settings.colorHex(for: tool)
        let selectedHlOpacity = settings.highlighterOpacity
        let selectedPencilOpacity = settings.pencilOpacity
        let holdDuration: TimeInterval = (tool != .shape && recentHandwritingEndTimes.count >= 2 && sinceLastLift < 0.85) ? 0.54 : 0.42
        let timer = Timer(timeInterval: holdDuration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activeTouch != nil, !self.isSmartHighlightingPDF,
                      self.snapPreview == nil else { return }
                guard self.smartFillMaxRadiusScreen <= Self.smartFillMaxRadiusPt,
                      self.smartFillTravelScreen <= Self.smartFillMaxTravelPt else {
                    self.smartFillTimer = nil
                    return
                }
                let liveMetrics = self.liveStrokeScreenTravelAndSpan()
                guard liveMetrics.travel <= 16.0, liveMetrics.span <= 7.0 else {
                    self.smartFillTimer = nil
                    return
                }

                // 1) If long-pressing inside an existing standalone multi-stroke fill region, toggle it OFF.
                if let existingRegion = self.existingFillOnlyRegion(containing: self.smartFillStartPage) {
                    self.smartFillTimer = nil
                    self.didTriggerSmartFill = true
                    self.clearLiveStrokeForSmartFill()
                    self.textModel?.removeFillRegion(page: self.pageIndex, id: existingRegion.id)
                    self.syncAndPulseAfterSmartFill()
                    return
                }

                // 2) Check both single-stroke closed shapes and multi-stroke enclosed regions; prefer the strictly innermost region.
                let singleTarget = self.fillableStroke(containing: self.smartFillStartPage)
                if let target = singleTarget, target.shapeFilled == true {
                    self.smartFillTimer = nil
                    self.didTriggerSmartFill = true
                    self.clearLiveStrokeForSmartFill()
                    self.textModel?.toggleShapeFill(page: self.pageIndex, id: target.id)
                    self.syncAndPulseAfterSmartFill()
                    return
                }

                let multiRegion = self.detectMultiStrokeEnclosedRegion(at: self.smartFillStartPage, settings: settings)
                let useMulti: Bool = {
                    guard let multi = multiRegion else { return false }
                    guard let target = singleTarget else { return true }
                    // Prefer multi-stroke region whenever it encloses nested inner closed holes or sub-chambers.
                    let singleArea = self.closedPolygonArea(of: target)
                    return !multi.holes.isEmpty || multi.area < singleArea * 0.92
                }()

                if useMulti, let multi = multiRegion {
                    self.smartFillTimer = nil
                    self.didTriggerSmartFill = true
                    self.clearLiveStrokeForSmartFill()
                    let effFillTool: ToolKind = (selectedTool.isDrawingTool || selectedTool == .shape) ? selectedTool : multi.dominantTool
                    let effFillHex: String = (selectedTool.isDrawingTool || selectedTool == .shape) ? selectedHex : multi.dominantColorHex
                    let effFillOpacity: Double = {
                        switch effFillTool {
                        case .highlighter:
                            return selectedTool == .highlighter ? selectedHlOpacity : multi.dominantOpacity
                        case .pencil:
                            return selectedTool == .pencil ? selectedPencilOpacity : multi.dominantOpacity
                        default:
                            return 1.0
                        }
                    }()
                    let fillPoints = multi.polygon.map {
                        InkPoint(x: Double($0.x), y: Double($0.y), pressure: 0.5, altitude: .pi / 2, azimuth: 0, time: 0)
                    }
                    var fillStroke = InkStroke(
                        tool: effFillTool,
                        colorHex: effFillHex,
                        baseWidth: 2.4,
                        pressureSensitivity: 0.5,
                        nibAngleDegrees: nil,
                        tipSharpness: 0.5,
                        velocityThinning: false,
                        points: fillPoints,
                        layerID: multi.layerID
                    )
                    fillStroke.shapeFilled = true
                    fillStroke.isFillOnlyRegion = true
                    fillStroke.fillContourStrokeIDs = multi.contourStrokeIDs
                    if !multi.holes.isEmpty {
                        fillStroke.fillHolePolygons = multi.holes.map { hole in
                            hole.map {
                                InkPoint(x: Double($0.x), y: Double($0.y), pressure: 0.5, altitude: .pi / 2, azimuth: 0, time: 0)
                            }
                        }
                    }
                    fillStroke.shapeFillColorHex = effFillHex
                    fillStroke.shapeFillTool = effFillTool
                    fillStroke.shapeFillOpacity = effFillOpacity
                    if effFillTool == .highlighter {
                        fillStroke.highlighterOpacity = effFillOpacity
                    } else if effFillTool == .pencil {
                        fillStroke.pencilOpacity = effFillOpacity
                        fillStroke.graphiteSeed = UInt32.random(in: 1...UInt32.max)
                    }
                    self.textModel?.addMultiStrokeFillRegion(
                        page: self.pageIndex,
                        fillStroke: fillStroke,
                        insertBeforeStrokeID: multi.earliestContourStrokeID
                    )
                    self.syncAndPulseAfterSmartFill()
                    return
                }

                guard let target = singleTarget else { return }
                self.smartFillTimer = nil
                self.didTriggerSmartFill = true
                self.clearLiveStrokeForSmartFill()
                // Smart fill always uses the active drawing/shape tool's style, color, and opacity.
                let effFillTool: ToolKind = (selectedTool.isDrawingTool || selectedTool == .shape) ? selectedTool : target.tool
                let effFillHex: String = (selectedTool.isDrawingTool || selectedTool == .shape) ? selectedHex : target.colorHex
                let effFillOpacity: Double = {
                    switch effFillTool {
                    case .highlighter:
                        return selectedTool == .highlighter ? selectedHlOpacity : (target.highlighterOpacity ?? selectedHlOpacity)
                    case .pencil:
                        return selectedTool == .pencil ? selectedPencilOpacity : (target.pencilOpacity ?? selectedPencilOpacity)
                    default:
                        return 1.0
                    }
                }()
                self.textModel?.toggleShapeFill(
                    page: self.pageIndex,
                    id: target.id,
                    defaultFillColorHex: effFillHex,
                    fillTool: effFillTool,
                    fillOpacity: effFillOpacity
                )
                self.syncAndPulseAfterSmartFill()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        smartFillTimer = timer
    }

    private func clearLiveStrokeForSmartFill() {
        livePoints.removeAll()
        predictions.removeAll()
        shapeStart = nil
        shapeCurrent = nil
        renderShapePreviewLayer(stroke: nil)
        if usingGPU {
            gpuInk?.cancelActiveStroke()
            usingGPU = false
        }
        if usesMetalWhiteboard {
            surface.isHidden = true
            surface.layer.contents = nil
        }
    }

    private func syncAndPulseAfterSmartFill() {
        if let model = textModel {
            appliedContentRevision = model.pageRevision(for: pageIndex)
            content = model.ink.content(for: pageIndex)
        }
        if activeTouch?.type == .pencil {
            pencilPulse(completed: true)
        } else {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    private var activeShapeVertexIndex: Int?
    private var editingShapeBase: InkStroke?
    private var editingShapeUpdatedStroke: InkStroke?
    private var editingShapePoints: [InkPoint] = []
    /// True ONLY when a single shape was directly tapped (finger or Pencil in Lasso tool) to edit its
    /// vertex control points; drawing a lasso loop around a shape keeps standard lasso mode (`false`).
    private var isShapeVertexEditMode: Bool = false
    private var editShapeLineLockedAxis: AlignmentGuideEngine.GuideLine.Orientation? = nil
    private var dragLayerBasePageArea: CGRect = .null

    /// Returns the selected shape stroke when selection is in direct tap-to-edit vertex mode.
    private var selectedSingleShape: InkStroke? {
        guard isShapeVertexEditMode,
              let sel = selection,
              sel.strokeIDs.count == 1,
              sel.textIDs.isEmpty, sel.imageIDs.isEmpty, sel.tapeIDs.isEmpty,
              let id = sel.strokeIDs.first,
              let stroke = content.strokes.first(where: { $0.id == id }),
              (stroke.tool == .shape || stroke.shapeKind != nil),
              stroke.points.count >= 2 else { return nil }
        return stroke
    }

    /// Returns vertex handle locations in page coordinates matching the 4 Notability reference designs:
    /// Line/Arrow -> 2 endpoints; Triangle -> 3 corners; Rectangle -> 4 corners; Ellipse -> 4 cardinal handles; Polygon -> vertices.
    private func shapeHandlePoints(for shape: InkStroke) -> [CGPoint] {
        let pts = shape.points.map(\.cgPoint)
        guard pts.count >= 2 else { return [] }
        switch shape.shapeKind {
        case .line:
            return [pts.first!, pts.last!]
        case .curve:
            return [pts.first!, pts[pts.count / 2], pts.last!]
        case .arrow:
            if pts.count >= 2 { return [pts[0], pts[1]] }
            return [pts.first!, pts.last!]
        case .triangle:
            if pts.count >= 3 {
                if pts.count <= 4 { return Array(pts.prefix(3)) }
                let c = shapeCorners(shape)
                return [CGPoint(x: (c[0].x + c[1].x) * 0.5, y: (c[0].y + c[1].y) * 0.5), c[2], c[3]]
            }
            return pts
        case .ellipse:
            let c = shapeCorners(shape)
            return [
                CGPoint(x: (c[0].x + c[1].x) * 0.5, y: (c[0].y + c[1].y) * 0.5),
                CGPoint(x: (c[1].x + c[2].x) * 0.5, y: (c[1].y + c[2].y) * 0.5),
                CGPoint(x: (c[2].x + c[3].x) * 0.5, y: (c[2].y + c[3].y) * 0.5),
                CGPoint(x: (c[3].x + c[0].x) * 0.5, y: (c[3].y + c[0].y) * 0.5)
            ]
        case .rectangle:
            if pts.count == 5 { return Array(pts.prefix(4)) }
            return shapeCorners(shape)
        case .pentagon, .hexagon:
            let isClosed = pts.count >= 4 && hypot(pts.first!.x - pts.last!.x, pts.first!.y - pts.last!.y) < 0.5
            return isClosed ? Array(pts.dropLast()) : pts
        case nil:
            let box = InkGeometry.bounds(of: pts)
            return [CGPoint(x: box.minX, y: box.minY),
                    CGPoint(x: box.maxX, y: box.minY),
                    CGPoint(x: box.maxX, y: box.maxY),
                    CGPoint(x: box.minX, y: box.maxY)]
        }
    }

    private func hitShapeVertexIndex(at pagePt: CGPoint) -> Int? {
        guard let shape = selectedSingleShape else { return nil }
        let viewPt = viewPoint(fromPage: pagePt)
        let handles = shapeHandlePoints(for: shape)
        for (i, hp) in handles.enumerated() {
            let vp = viewPoint(fromPage: hp)
            if hypot(vp.x - viewPt.x, vp.y - viewPt.y) * zoomRenderScale < 24 {
                return i
            }
        }
        return nil
    }

    private func updatedShapeStroke(base: InkStroke, vertexIndex: Int, to newPt: CGPoint) -> InkStroke {
        let templateP = base.points.first ?? InkPoint(x: 0, y: 0, pressure: 0.6, altitude: 1, azimuth: 0, time: 0)
        func makePts(_ coords: [CGPoint]) -> [InkPoint] {
            coords.map { InkPoint(x: $0.x, y: $0.y, pressure: templateP.pressure, altitude: templateP.altitude, azimuth: templateP.azimuth, time: 0) }
        }
        var out = base
        let rounded = base.shapeRoundedCorners ?? false
        let handles = shapeHandlePoints(for: base)
        guard handles.indices.contains(vertexIndex) else { return base }
        let zoomScale = effectiveAlignZoomScale

        func refreshConnectorTargetsIfNeeded() -> [ObjectAnchorEngine.ObjectTarget] {
            if connectorTargetsCache.isEmpty {
                connectorTargetsCache = ObjectAnchorEngine.collectTargets(
                    in: content,
                    editableLayers: editableLayerIDSet,
                    defaultLayerID: layers.first?.id,
                    excludingStrokeID: base.id
                )
            }
            return connectorTargetsCache
        }

        switch base.shapeKind {
        case .line:
            let targets = refreshConnectorTargetsIfNeeded()
            let excludeID = vertexIndex == 0 ? base.endBinding?.targetID : base.startBinding?.targetID
            let snapRes = ObjectAnchorEngine.snapEndpoint(newPt, in: targets, zoomScale: zoomScale, excludingTargetID: excludeID)
            updateConnectorAnchorOverlay(nearbyTargets: snapRes.nearbyTargets, activeSnap: snapRes.snapped)
            fireConnectorSnapHapticIfNeeded(snapRes.snapped)
            if vertexIndex == 0 {
                out.startBinding = snapRes.snapped?.binding
            } else {
                out.endBinding = snapRes.snapped?.binding
            }
            let fixedA = base.startBinding.flatMap { ObjectAnchorEngine.resolveBinding($0, in: content)?.point } ?? handles[0]
            let fixedB = base.endBinding.flatMap { ObjectAnchorEngine.resolveBinding($0, in: content)?.point } ?? handles[1]
            let fixedPt = vertexIndex == 0 ? fixedB : fixedA
            var movedPt = snapRes.point
            if snapRes.snapped == nil {
                let prevAxis = editShapeLineLockedAxis
                let aligned = AlignmentGuideEngine.snapDetectedLineEndpoint(from: fixedPt, to: movedPt, lockedAxis: prevAxis)
                editShapeLineLockedAxis = aligned.lockedAxis
                if aligned.lockedAxis != nil && aligned.lockedAxis != prevAxis {
                    if activeTouch?.type == .pencil { pencilPulse(completed: false) }
                    else { alignHaptic.selectionChanged() }
                }
                movedPt = aligned.point
                renderAlignmentGuides(aligned.guide.map { [$0] } ?? [])
            } else {
                editShapeLineLockedAxis = nil
                clearAlignmentGuides()
            }
            let a = vertexIndex == 0 ? movedPt : fixedA
            let b = vertexIndex == 1 ? movedPt : fixedB
            out.points = makePts([a, b])
            return out
        case .curve:
            let isConnector = base.startBinding != nil || base.endBinding != nil || base.curveControl1 != nil || base.curveControl2 != nil || base.tool == .shape
            if vertexIndex == 0 || vertexIndex == 2 {
                let targets = refreshConnectorTargetsIfNeeded()
                let excludeID = vertexIndex == 0 ? base.endBinding?.targetID : base.startBinding?.targetID
                let snapRes = ObjectAnchorEngine.snapEndpoint(newPt, in: targets, zoomScale: zoomScale, excludingTargetID: excludeID)
                updateConnectorAnchorOverlay(nearbyTargets: snapRes.nearbyTargets, activeSnap: snapRes.snapped)
                fireConnectorSnapHapticIfNeeded(snapRes.snapped)
                if vertexIndex == 0 {
                    out.startBinding = snapRes.snapped?.binding
                } else {
                    out.endBinding = snapRes.snapped?.binding
                }
                let startAnchor = out.startBinding.flatMap { ObjectAnchorEngine.resolveBinding($0, in: content) }
                let endAnchor = out.endBinding.flatMap { ObjectAnchorEngine.resolveBinding($0, in: content) }
                let p0 = vertexIndex == 0 ? snapRes.point : (startAnchor?.point ?? handles[0])
                let p2 = vertexIndex == 2 ? snapRes.point : (endAnchor?.point ?? handles[2])
                if isConnector && base.curveConicWeight == nil {
                    let midBias = CGPoint(x: out.curveMidOffsetX ?? 0, y: out.curveMidOffsetY ?? 0)
                    let routed = InkGeometry.curvedConnectorPoints(
                        from: p0, startNormal: startAnchor?.normal,
                        to: p2, endNormal: endAnchor?.normal,
                        midOffset: midBias
                    )
                    out.points = makePts(routed.points)
                    out.curveControl1 = InkPoint(x: routed.c1.x, y: routed.c1.y, pressure: templateP.pressure, altitude: templateP.altitude, azimuth: 0, time: 0)
                    out.curveControl2 = InkPoint(x: routed.c2.x, y: routed.c2.y, pressure: templateP.pressure, altitude: templateP.altitude, azimuth: 0, time: 0)
                } else {
                    // Stretch/rotate conic/function curve proportionally when dragging endpoints
                    let oldStart = handles[0], oldEnd = handles[2], oldMid = handles[1]
                    let odx = oldEnd.x - oldStart.x, ody = oldEnd.y - oldStart.y
                    let origLen = max(1, hypot(odx, ody))
                    let ndx = p2.x - p0.x, ndy = p2.y - p0.y
                    let newLen = max(1, hypot(ndx, ndy))
                    let u0x = odx / origLen, u0y = ody / origLen
                    let n0x = -u0y, n0y = u0x
                    let relX = oldMid.x - oldStart.x, relY = oldMid.y - oldStart.y
                    let along = (relX * u0x + relY * u0y) / origLen
                    let across = (relX * n0x + relY * n0y) / origLen
                    let u1x = ndx / newLen, u1y = ndy / newLen
                    let n1x = -u1y, n1y = u1x
                    let newMid = CGPoint(x: p0.x + u1x * (along * newLen) + n1x * (across * newLen),
                                         y: p0.y + u1y * (along * newLen) + n1y * (across * newLen))
                    let w = CGFloat(base.curveConicWeight ?? 1.0)
                    out.points = makePts(InkGeometry.rationalCurvePoints(from: p0, through: newMid, to: p2, weight: w))
                }
                return out
            } else {
                // Dragging middle curve handle (index 1)
                clearConnectorAnchorOverlay()
                let startAnchor = base.startBinding.flatMap { ObjectAnchorEngine.resolveBinding($0, in: content) }
                let endAnchor = base.endBinding.flatMap { ObjectAnchorEngine.resolveBinding($0, in: content) }
                let p0 = startAnchor?.point ?? handles[0]
                let p2 = endAnchor?.point ?? handles[2]
                if base.startBinding != nil || base.endBinding != nil || base.curveControl1 != nil || base.tool == .shape {
                    let baseAuto = InkGeometry.curvedConnectorPoints(from: p0, startNormal: startAnchor?.normal, to: p2, endNormal: endAnchor?.normal)
                    let autoMid = baseAuto.points[baseAuto.points.count / 2]
                    var bias = CGPoint(x: newPt.x - autoMid.x, y: newPt.y - autoMid.y)
                    let chord = hypot(p2.x - p0.x, p2.y - p0.y)
                    if hypot(bias.x, bias.y) < max(5.0, chord * 0.03) {
                        bias = .zero
                    }
                    let routed = InkGeometry.curvedConnectorPoints(from: p0, startNormal: startAnchor?.normal, to: p2, endNormal: endAnchor?.normal, midOffset: bias)
                    out.curveMidOffsetX = Double(bias.x)
                    out.curveMidOffsetY = Double(bias.y)
                    out.curveConicWeight = nil
                    out.curveControl1 = InkPoint(x: routed.c1.x, y: routed.c1.y, pressure: templateP.pressure, altitude: templateP.altitude, azimuth: 0, time: 0)
                    out.curveControl2 = InkPoint(x: routed.c2.x, y: routed.c2.y, pressure: templateP.pressure, altitude: templateP.altitude, azimuth: 0, time: 0)
                    out.points = makePts(routed.points)
                } else {
                    var mid = newPt
                    let chord = hypot(p2.x - p0.x, p2.y - p0.y)
                    let snapDist = max(6.0, chord * 0.045)
                    if BrushMath.distance(from: mid, toSegment: p0, p2) < snapDist {
                        mid = CGPoint(x: (p0.x + p2.x) * 0.5, y: (p0.y + p2.y) * 0.5)
                    }
                    let w = CGFloat(base.curveConicWeight ?? 1.0)
                    out.points = makePts(InkGeometry.rationalCurvePoints(from: p0, through: mid, to: p2, weight: w))
                }
                return out
            }
        case .arrow:
            let targets = refreshConnectorTargetsIfNeeded()
            let excludeID = vertexIndex == 0 ? base.endBinding?.targetID : base.startBinding?.targetID
            let snapRes = ObjectAnchorEngine.snapEndpoint(newPt, in: targets, zoomScale: zoomScale, excludingTargetID: excludeID)
            updateConnectorAnchorOverlay(nearbyTargets: snapRes.nearbyTargets, activeSnap: snapRes.snapped)
            fireConnectorSnapHapticIfNeeded(snapRes.snapped)
            if vertexIndex == 0 {
                out.startBinding = snapRes.snapped?.binding
            } else {
                out.endBinding = snapRes.snapped?.binding
            }
            let fixedA = base.startBinding.flatMap { ObjectAnchorEngine.resolveBinding($0, in: content)?.point } ?? handles[0]
            let fixedB = base.endBinding.flatMap { ObjectAnchorEngine.resolveBinding($0, in: content)?.point } ?? handles[1]
            let fixedPt = vertexIndex == 0 ? fixedB : fixedA
            var movedPt = snapRes.point
            if snapRes.snapped == nil {
                let prevAxis = editShapeLineLockedAxis
                let aligned = AlignmentGuideEngine.snapDetectedLineEndpoint(from: fixedPt, to: movedPt, lockedAxis: prevAxis)
                editShapeLineLockedAxis = aligned.lockedAxis
                if aligned.lockedAxis != nil && aligned.lockedAxis != prevAxis {
                    if activeTouch?.type == .pencil { pencilPulse(completed: false) }
                    else { alignHaptic.selectionChanged() }
                }
                movedPt = aligned.point
                renderAlignmentGuides(aligned.guide.map { [$0] } ?? [])
            } else {
                editShapeLineLockedAxis = nil
                clearAlignmentGuides()
            }
            let a = vertexIndex == 0 ? movedPt : fixedA
            let b = vertexIndex == 1 ? movedPt : fixedB
            out.points = makePts(InkGeometry.shapePoints(kind: .arrow, from: a, to: b))
            return out
        case .triangle:
            var verts = handles
            verts[vertexIndex] = newPt
            if rounded {
                let box = InkGeometry.bounds(of: verts)
                out.points = makePts(InkGeometry.shapePoints(kind: .triangle, from: CGPoint(x: box.minX, y: box.minY), to: CGPoint(x: box.maxX, y: box.maxY), roundedCorners: true))
            } else {
                out.points = makePts(verts + [verts[0]])
            }
            return out
        case .rectangle:
            let opposite = handles[(vertexIndex + 2) % 4]
            out.points = makePts(InkGeometry.shapePoints(kind: .rectangle, from: opposite, to: newPt, roundedCorners: rounded))
            return out
        case .ellipse:
            var box = InkGeometry.bounds(of: base.points.map(\.cgPoint))
            switch vertexIndex {
            case 0:
                let bottom = box.maxY
                box = CGRect(x: box.minX, y: min(newPt.y, bottom - 4), width: box.width, height: max(4, bottom - newPt.y))
            case 1:
                let left = box.minX
                box = CGRect(x: left, y: box.minY, width: max(4, newPt.x - left), height: box.height)
            case 2:
                let top = box.minY
                box = CGRect(x: box.minX, y: top, width: box.width, height: max(4, newPt.y - top))
            case 3:
                let right = box.maxX
                box = CGRect(x: min(newPt.x, right - 4), y: box.minY, width: max(4, right - newPt.x), height: box.height)
            default: break
            }
            out.points = makePts(InkGeometry.shapePoints(kind: .ellipse, from: CGPoint(x: box.minX, y: box.minY), to: CGPoint(x: box.maxX, y: box.maxY)))
            return out
        case .pentagon, .hexagon:
            var verts = handles
            verts[vertexIndex] = newPt
            out.points = makePts(verts + [verts[0]])
            return out
        case nil:
            return base
        }
    }

    private func updateConnectorAnchorOverlay(nearbyTargets: [ObjectAnchorEngine.ObjectTarget], activeSnap: ObjectAnchorEngine.AnchorPoint?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard !nearbyTargets.isEmpty else {
            connectorAnchorsLayer.path = nil
            connectorActiveAnchorLayer.path = nil
            return
        }
        let unit = 1.0 / max(zoomRenderScale, 0.25)
        let dotR = 3.8 * unit
        let centerR = 3.2 * unit
        let anchorPath = CGMutablePath()
        for tgt in nearbyTargets {
            for a in tgt.anchors {
                let vp = viewPoint(fromPage: a.point)
                let r = a.binding.anchor == .center ? centerR : dotR
                anchorPath.addEllipse(in: CGRect(x: vp.x - r, y: vp.y - r, width: r * 2, height: r * 2))
            }
        }
        connectorAnchorsLayer.lineWidth = 1.5 * unit
        connectorAnchorsLayer.path = anchorPath.isEmpty ? nil : anchorPath

        if let active = activeSnap {
            let vp = viewPoint(fromPage: active.point)
            let ringR = 7.0 * unit
            let activePath = CGMutablePath()
            activePath.addEllipse(in: CGRect(x: vp.x - ringR, y: vp.y - ringR, width: ringR * 2, height: ringR * 2))
            connectorActiveAnchorLayer.lineWidth = 2.0 * unit
            connectorActiveAnchorLayer.path = activePath
        } else {
            connectorActiveAnchorLayer.path = nil
        }
    }

    private func clearConnectorAnchorOverlay() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        connectorAnchorsLayer.path = nil
        connectorActiveAnchorLayer.path = nil
        CATransaction.commit()
        lastConnectorSnapKey = nil
    }

    private func fireConnectorSnapHapticIfNeeded(_ snap: ObjectAnchorEngine.AnchorPoint?) {
        let key = snap?.key
        guard key != lastConnectorSnapKey else { return }
        lastConnectorSnapKey = key
        guard snap != nil else { return }
        if activeTouch?.type == .pencil {
            pencilPulse(completed: false)
        } else {
            alignHaptic.selectionChanged()
        }
    }

    private func renderShapePreviewLayer(stroke: InkStroke?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let stroke, !stroke.points.isEmpty else {
            shapePreviewLayer.path = nil
            shapePreviewLayer.fillColor = nil
            return
        }
        var xform = CGAffineTransform(translationX: offsetX, y: offsetY).scaledBy(x: scaleX, y: scaleY)
        let pagePath = StrokeRenderer.shapeCGPath(for: stroke)
        let viewPath = pagePath.copy(using: &xform) ?? pagePath
        let adapted = NightPaper.stroke(stroke, night)
        let color = UIColor(hex: adapted.colorHex).cgColor
        shapePreviewLayer.path = viewPath
        shapePreviewLayer.strokeColor = color
        if adapted.shapeFilled == true {
            let fillAlpha: CGFloat = adapted.tool == .highlighter ? CGFloat(adapted.highlighterOpacity ?? 0.38) : 0.30
            shapePreviewLayer.fillColor = UIColor(hex: adapted.effectiveFillColorHex).withAlphaComponent(fillAlpha).cgColor
        } else {
            shapePreviewLayer.fillColor = nil
        }
        shapePreviewLayer.opacity = stroke.tool == .highlighter ? Float(stroke.highlighterOpacity ?? 0.38) : 1.0
        shapePreviewLayer.lineWidth = CGFloat(stroke.baseWidth) * scaleX
        shapePreviewLayer.lineCap = .round
        let pts = stroke.points
        let isClosed = pts.count >= 4
            && hypot(pts.first!.x - pts.last!.x, pts.first!.y - pts.last!.y) < 0.5
        let rounded = stroke.shapeRoundedCorners ?? false
        if isClosed && !rounded && (stroke.shapeKind == .rectangle || stroke.shapeKind == .triangle || pts.count <= 6) {
            shapePreviewLayer.lineJoin = .miter
            shapePreviewLayer.miterLimit = 8
        } else {
            shapePreviewLayer.lineJoin = .round
            shapePreviewLayer.miterLimit = 4
        }
        if let style = stroke.lineStyle {
            let w = CGFloat(stroke.baseWidth) * scaleX
            switch style {
            case .dashed: shapePreviewLayer.lineDashPattern = [NSNumber(value: Double(max(5 * scaleX, w * 3.0))), NSNumber(value: Double(max(3.5 * scaleX, w * 2.2)))]
            case .dotted: shapePreviewLayer.lineDashPattern = [0.01, NSNumber(value: Double(max(3.5 * scaleX, w * 2.2)))]
            case .uniform, .variable: shapePreviewLayer.lineDashPattern = nil
            }
        } else {
            shapePreviewLayer.lineDashPattern = nil
        }
    }

    // MARK: - Smart Alignment Guide Helpers

    private var alignmentPageBounds: CGRect? {
        isInfiniteWhiteboard ? nil : CGRect(origin: .zero, size: pageSize)
    }

    private var effectiveAlignZoomScale: CGFloat {
        max(0.25, scaleX * max(1, zoomRenderScale))
    }

    private func collectAlignmentCandidates(excludingSelection sel: LassoSelection? = nil, excludingTextID: UUID? = nil) -> [CGRect] {
        var rects: [CGRect] = []
        let clipWorld: CGRect? = isInfiniteWhiteboard ? visibleWorldRect.insetBy(dx: -420, dy: -420) : nil
        for text in content.texts {
            if let excludingTextID, text.id == excludingTextID { continue }
            if let sel, sel.textIDs.contains(text.id) { continue }
            guard isEditable(text.layerID) else { continue }
            let r = StrokeRenderer.actualTextRect(text)
            if let clipWorld, !r.intersects(clipWorld) { continue }
            rects.append(r)
        }
        for image in content.images {
            if let sel, sel.imageIDs.contains(image.id) { continue }
            guard isEditable(image.layerID) else { continue }
            let r = StrokeRenderer.rotatedBounds(CGRect(x: image.x, y: image.y, width: image.width, height: image.height), image.rotation)
            if let clipWorld, !r.intersects(clipWorld) { continue }
            rects.append(r)
        }
        for stroke in content.strokes where stroke.shapeKind != nil || stroke.tool == .shape {
            if let sel, sel.strokeIDs.contains(stroke.id) { continue }
            guard isEditable(stroke.layerID) else { continue }
            // Use exact geometric centerline bounds (no stroke-width padding) so alignment guides
            // pass dead-center through lines/shapes instead of offset by half stroke width.
            let r = InkGeometry.bounds(of: stroke.points.map(\.cgPoint))
            if let clipWorld, !r.insetBy(dx: -8, dy: -8).intersects(clipWorld) { continue }
            rects.append(r)
        }
        return rects
    }

    /// Returns true geometric bounds for alignment snapping (unpadded centerline for shapes/lines,
    /// standard bounds for mixed/freehand selections) so preview lines align dead-center.
    private func alignmentMovingBounds(for sel: LassoSelection) -> CGRect {
        if sel.textIDs.isEmpty && sel.imageIDs.isEmpty && sel.tapeIDs.isEmpty && !sel.strokeIDs.isEmpty {
            let selectedStrokes = content.strokes.filter { sel.strokeIDs.contains($0.id) }
            if !selectedStrokes.isEmpty && selectedStrokes.allSatisfy({ $0.shapeKind != nil || $0.tool == .shape }) {
                var box = CGRect.null
                for s in selectedStrokes {
                    let b = InkGeometry.bounds(of: s.points.map(\.cgPoint))
                    if !b.isNull { box = box.isNull ? b : box.union(b) }
                }
                if !box.isNull { return box }
            }
        }
        return sel.bounds
    }

    private func renderAlignmentGuides(_ guides: [AlignmentGuideEngine.GuideLine]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if guides.isEmpty {
            alignSolidLayer.path = nil
            alignDashedLayer.path = nil
            alignSpacingLayer.path = nil
            return
        }
        let unit = 1.0 / max(zoomRenderScale, 0.5)
        let solidPath = CGMutablePath()
        let dashedPath = CGMutablePath()
        let spacingPath = CGMutablePath()
        let tick = 4.0 * unit
        for g in guides {
            let p1 = viewPoint(fromPage: g.start)
            let p2 = viewPoint(fromPage: g.end)
            switch g.style {
            case .edgeSolid:
                solidPath.move(to: p1)
                solidPath.addLine(to: p2)
            case .centerDashed:
                dashedPath.move(to: p1)
                dashedPath.addLine(to: p2)
            case .spacing:
                spacingPath.move(to: p1)
                spacingPath.addLine(to: p2)
                if g.orientation == .horizontal {
                    spacingPath.move(to: CGPoint(x: p1.x, y: p1.y - tick))
                    spacingPath.addLine(to: CGPoint(x: p1.x, y: p1.y + tick))
                    spacingPath.move(to: CGPoint(x: p2.x, y: p2.y - tick))
                    spacingPath.addLine(to: CGPoint(x: p2.x, y: p2.y + tick))
                } else {
                    spacingPath.move(to: CGPoint(x: p1.x - tick, y: p1.y))
                    spacingPath.addLine(to: CGPoint(x: p1.x + tick, y: p1.y))
                    spacingPath.move(to: CGPoint(x: p2.x - tick, y: p2.y))
                    spacingPath.addLine(to: CGPoint(x: p2.x + tick, y: p2.y))
                }
            }
        }
        alignSolidLayer.lineWidth = unit * 1.15
        alignDashedLayer.lineWidth = unit * 1.15
        alignDashedLayer.lineDashPattern = [NSNumber(value: Double(4.5 * unit)), NSNumber(value: Double(3.5 * unit))]
        alignSpacingLayer.lineWidth = unit * 1.25
        alignSolidLayer.path = solidPath.isEmpty ? nil : solidPath
        alignDashedLayer.path = dashedPath.isEmpty ? nil : dashedPath
        alignSpacingLayer.path = spacingPath.isEmpty ? nil : spacingPath
    }

    private func clearAlignmentGuides() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        alignSolidLayer.path = nil
        alignDashedLayer.path = nil
        alignSpacingLayer.path = nil
        CATransaction.commit()
        rotationBadgeLabel.isHidden = true
        lastSnapKeyX = nil
        lastSnapKeyY = nil
        lastSnapAngleDeg = nil
    }

    private func fireSnapHapticIfNeeded(keyX: String?, keyY: String?) {
        let newX = (keyX != nil && keyX != lastSnapKeyX)
        let newY = (keyY != nil && keyY != lastSnapKeyY)
        if newX || newY {
            if activeTouch?.type == .pencil {
                pencilPulse(completed: false)
            } else {
                alignHaptic.selectionChanged()
            }
        }
        lastSnapKeyX = keyX
        lastSnapKeyY = keyY
    }

    private var lastLayoutBoundsSize: CGSize = .zero

    private func showRotationBadge(degrees: Int?, rawRadians: CGFloat, at pageCenter: CGPoint) {
        let safeRad = rawRadians.isFinite ? rawRadians : 0
        var deg = Int(round((safeRad * 180.0 / .pi).truncatingRemainder(dividingBy: 360.0)))
        if deg > 180 { deg -= 360 }
        if deg <= -180 { deg += 360 }
        let shown = degrees ?? deg
        let text = "\(shown)°"
        if rotationBadgeLabel.text != text {
            rotationBadgeLabel.text = text
        }
        let targetBG = degrees != nil
            ? UIColor(red: 0.02, green: 0.48, blue: 0.56, alpha: 0.96)
            : UIColor.label.withAlphaComponent(0.76)
        if rotationBadgeLabel.backgroundColor != targetBG {
            rotationBadgeLabel.backgroundColor = targetBG
        }
        let unit = 1.0 / max(zoomRenderScale, 0.5)
        let targetFontSize = 12 * unit
        if abs((rotationBadgeLabel.font?.pointSize ?? 0) - targetFontSize) > 0.05 {
            rotationBadgeLabel.font = .monospacedDigitSystemFont(ofSize: targetFontSize, weight: .semibold)
        }
        rotationBadgeLabel.layer.cornerRadius = 10 * unit
        let w = 48 * unit
        let h = 22 * unit
        let vp = viewPoint(fromPage: pageCenter)
        let targetFrame = CGRect(x: vp.x - w * 0.5, y: vp.y - h * 0.5, width: w, height: h)
        if rotationBadgeLabel.frame != targetFrame {
            rotationBadgeLabel.frame = targetFrame
        }
        if rotationBadgeLabel.isHidden {
            rotationBadgeLabel.isHidden = false
        }
    }

    private let selectionFrame = CAShapeLayer()
    private let knobs = CAShapeLayer()
    private let rotationIcon = CALayer()
    private let selectionTint = UIColor(red: 0.02, green: 0.40, blue: 0.47, alpha: 1)
    private enum Handle { case rotate, resize }
    private var handle: Handle?
    private var transformCenter = CGPoint.zero
    private var dragY: CGFloat = 1
    private var dragScale: CGFloat = 1
    private var dragAngle: CGFloat = 0
    private var geometryTransform: CGAffineTransform {
        CGAffineTransform(translationX: transformCenter.x, y: transformCenter.y)
            .rotated(by: dragAngle).scaledBy(x: dragScale, y: dragY)
            .translatedBy(x: -transformCenter.x, y: -transformCenter.y)
    }

    private func imageCorners(_ sel: LassoSelection) -> [CGPoint]? {
        guard sel.count == 1, let id = sel.imageIDs.first else { return nil }
        let image = content.images.first(where: { $0.id == id })
            ?? textModel?.ink.content(for: pageIndex).images.first(where: { $0.id == id })
        guard let image else { return nil }
        let transform = CGAffineTransform(translationX: image.x, y: image.y).rotated(by: image.rotation ?? 0)
        return controls(CGRect(x: 0, y: 0, width: image.width, height: image.height)).map { $0.applying(transform) }
    }

    private func shapeCorners(_ shape: InkStroke) -> [CGPoint] {
        let pts = shape.points.map(\.cgPoint)
        guard !pts.isEmpty else { return controls(.zero) }
        let angle = CGFloat(shape.shapeRotation ?? 0)
        if abs(angle) < 1e-5 {
            return controls(InkGeometry.bounds(of: pts))
        }
        let rawBox = InkGeometry.bounds(of: pts)
        let center = CGPoint(x: rawBox.midX, y: rawBox.midY)
        let toLocal = CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: -angle)
            .translatedBy(x: -center.x, y: -center.y)
        let localBox = InkGeometry.bounds(of: pts.map { $0.applying(toLocal) })
        let toWorld = CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: angle)
            .translatedBy(x: -center.x, y: -center.y)
        return controls(localBox).map { $0.applying(toWorld) }
    }

    private func rotatableSelectionCorners(_ sel: LassoSelection) -> [CGPoint]? {
        if let img = imageCorners(sel) { return img }
        guard isShapeVertexEditMode,
              sel.count == 1, sel.strokeIDs.count == 1,
              let id = sel.strokeIDs.first else { return nil }
        let stroke = content.strokes.first(where: { $0.id == id })
            ?? textModel?.ink.content(for: pageIndex).strokes.first(where: { $0.id == id })
        guard let stroke,
              (stroke.tool == .shape || stroke.shapeKind != nil),
              stroke.points.count >= 2 else { return nil }
        return shapeCorners(stroke)
    }

    private var orientedSelectionCorners: [CGPoint]? = nil
    private var selectionCumulativeAngle: CGFloat = 0
    private var imageSelected: Bool { selection?.count == 1 && selection?.imageIDs.count == 1 }
    private var rotatableSingleSelected: Bool { imageSelected || selectedSingleShape != nil }
    private var hasOrientedFrame: Bool {
        if rotatableSingleSelected && lassoPolygon.count >= 4 { return true }
        return orientedSelectionCorners?.count == 4
    }
    private var imageAngle: CGFloat {
        if rotatableSingleSelected, lassoPolygon.count >= 4 {
            return atan2(lassoPolygon[1].y - lassoPolygon[0].y, lassoPolygon[1].x - lassoPolygon[0].x)
        }
        if let corners = orientedSelectionCorners, corners.count == 4 {
            return selectionCumulativeAngle
        }
        return 0
    }
    private func frameCorners(_ box: CGRect) -> [CGPoint] {
        if rotatableSingleSelected, lassoPolygon.count >= 4 {
            return lassoPolygon.prefix(4).map { viewPoint(fromPage: $0) }
        }
        if let corners = orientedSelectionCorners, corners.count == 4 {
            return corners.map { viewPoint(fromPage: $0) }
        }
        return controls(box)
    }
    private func oppositeCorner(_ point: CGPoint, box: CGRect) -> CGPoint {
        let corners: [CGPoint]
        if rotatableSingleSelected, lassoPolygon.count >= 4 {
            corners = Array(lassoPolygon.prefix(4))
        } else if let oriented = orientedSelectionCorners, oriented.count == 4 {
            corners = oriented
        } else {
            corners = controls(box)
        }
        return corners.max { hypot($0.x-point.x, $0.y-point.y) < hypot($1.x-point.x, $1.y-point.y) } ?? box.origin
    }
    private var selectionBox: CGRect { viewRect(fromPage: InkGeometry.bounds(of: lassoPolygon)) }
    private func controls(_ box: CGRect) -> [CGPoint] {
        [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
         CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
    }
    private func rotationPoint(_ box: CGRect) -> CGPoint {
        let gap = 74 / zoomRenderScale
        if hasOrientedFrame {
            let c = frameCorners(box)
            let dx = c[2].x - c[1].x, dy = c[2].y - c[1].y
            let len = hypot(dx, dy)
            if len > 0.001 {
                let scale = gap / len
                return CGPoint(x: (c[2].x+c[3].x)/2 + dx*scale, y: (c[2].y+c[3].y)/2 + dy*scale)
            }
            // Degenerate zero-height line: use perpendicular to top edge c[0]->c[1].
            let ex = c[1].x - c[0].x, ey = c[1].y - c[0].y
            let elen = max(0.001, hypot(ex, ey))
            let nx = -ey / elen, ny = ex / elen
            return CGPoint(x: (c[0].x+c[1].x)/2 + nx*gap, y: (c[0].y+c[1].y)/2 + ny*gap)
        }
        return CGPoint(x: box.midX, y: box.maxY + gap < bounds.maxY - 16 / zoomRenderScale
                       ? box.maxY + gap : max(16 / zoomRenderScale, box.minY - gap))
    }
    private func controlHit(_ point: CGPoint) -> Handle? {
        guard let sel = selection, !lassoPolygon.isEmpty else { return nil }
        let box = selectionBox
        let p = viewPoint(fromPage: point)
        func near(_ q: CGPoint) -> Bool { hypot(q.x-p.x,q.y-p.y)*zoomRenderScale < 21 }
        if !sel.isEmpty && near(rotationPoint(box)) { return .rotate }
        return frameCorners(box).contains(where: near) ? .resize : nil
    }

    private func previewTransform(at point: CGPoint) {
        let x = point.x-transformCenter.x, y = point.y-transformCenter.y
        let u = moveStart.x-transformCenter.x, v = moveStart.y-transformCenter.y
        if handle == .rotate {
            let rawAngle = atan2(y, x) - atan2(v, u)
            let snap = AlignmentGuideEngine.snapRotation(rawAngle + imageAngle)
            dragAngle = snap.radians - imageAngle
            showRotationBadge(degrees: snap.snappedDegrees, rawRadians: snap.radians, at: transformCenter)
            if let deg = snap.snappedDegrees, deg != lastSnapAngleDeg {
                if activeTouch?.type == .pencil {
                    pencilPulse(completed: false)
                } else {
                    alignHaptic.selectionChanged()
                }
            }
            lastSnapAngleDeg = snap.snappedDegrees
        }
        else { dragScale = min(8, max(0.1, hypot(x,y)/max(0.01,hypot(u,v)))) }
        dragY = dragScale
        var singleReflowedText: TextAnnotation? = nil
        if handle == .resize, let selection, selection.count == 1, let id = selection.textIDs.first,
           var text = content.texts.first(where: { $0.id == id }), (text.rotation ?? 0) == 0, abs(u)>0.1, abs(v)>0.1 {
            dragScale = min(20,max(0.1,x/u))
            dragY = min(20,max(0.1,y/v))
            let oldRect = StrokeRenderer.actualTextRect(text)
            let geomT = geometryTransform
            let newOrigin = CGPoint(x: text.x, y: text.y).applying(geomT)
            text.x = newOrigin.x
            text.y = newOrigin.y
            text.width = max(20, oldRect.width * dragScale)
            text.minimumHeight = max(12, oldRect.height * dragY)
            singleReflowedText = text
        }
        let origin = viewPoint(fromPage: transformCenter)
        let t = CGAffineTransform(translationX: origin.x, y: origin.y)
            .rotated(by: dragAngle).scaledBy(x: dragScale, y: dragY)
            .translatedBy(x: -origin.x, y: -origin.y)
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let newCorners: [CGPoint]
        if let reflowed = singleReflowedText {
            // Live-reflow single text box at original crisp fontSize (never stretch text like taffy!).
            let reflowRect = StrokeRenderer.actualTextRect(reflowed)
            let paddedPage = reflowRect.insetBy(dx: -16, dy: -16)
            let snapScale = selectionDragScale(for: paddedPage)
            let format = UIGraphicsImageRendererFormat()
            format.scale = snapScale
            format.preferredRange = .standard
            let rendered = UIGraphicsImageRenderer(size: paddedPage.size, format: format).image { renderer in
                let ctx = renderer.cgContext
                ctx.translateBy(x: -paddedPage.minX, y: -paddedPage.minY)
                let nightPage = NightPaper.page(PageContent(strokes: [], texts: [reflowed], images: [], tapes: []), night)
                if let nt = nightPage.texts.first {
                    StrokeRenderer.drawText(nt, context: ctx)
                }
            }
            dragLayer.setAffineTransform(.identity)
            dragLayer.frame = viewRect(fromPage: paddedPage)
            dragLayer.contents = rendered.cgImage
            dragLayer.isHidden = false
            newCorners = controls(viewRect(fromPage: reflowRect))
        } else {
            let c = dragLayer.position
            let q = c.applying(t)
            dragLayer.setAffineTransform(CGAffineTransform(a:t.a,b:t.b,c:t.c,d:t.d,tx:q.x-c.x,ty:q.y-c.y))
            newCorners = frameCorners(selectionBox).map { $0.applying(t) }
        }

        // Keep selection border, 4 corner dots, and rotation button at constant unstretched screen geometry!
        let r = 5.5 / max(zoomRenderScale, 0.2)
        for chrome in [outline, selectionFrame, knobs] as [CALayer] {
            chrome.setAffineTransform(.identity)
        }
        if newCorners.count >= 4 {
            // Show crisp Build-95 outer lasso bounding frame for lasso ink/multi-object selections,
            // while keeping single media objects (image / text box / shape) clean with corner dots only!
            if selectedSingleShape == nil && !rotatableSingleSelected {
                let framePath = CGMutablePath()
                framePath.addLines(between: newCorners)
                framePath.closeSubpath()
                selectionFrame.isHidden = false
                selectionFrame.path = framePath
                selectionFrame.lineWidth = 0.8 / max(zoomRenderScale, 0.2)
            } else {
                selectionFrame.isHidden = true
                selectionFrame.path = nil
            }

            let dots = CGMutablePath()
            for p in newCorners {
                dots.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
            }
            knobs.isHidden = false
            knobs.path = dots

            let gap = 74 / max(zoomRenderScale, 0.2)
            let edgeDX = newCorners[2].x - newCorners[1].x
            let edgeDY = newCorners[2].y - newCorners[1].y
            let edgeLen = hypot(edgeDX, edgeDY)
            let rotPos: CGPoint
            if edgeLen > 0.001 {
                let sc = gap / edgeLen
                rotPos = CGPoint(
                    x: (newCorners[2].x + newCorners[3].x) * 0.5 + edgeDX * sc,
                    y: (newCorners[2].y + newCorners[3].y) * 0.5 + edgeDY * sc
                )
            } else {
                let topDX = newCorners[1].x - newCorners[0].x
                let topDY = newCorners[1].y - newCorners[0].y
                let topLen = max(0.001, hypot(topDX, topDY))
                rotPos = CGPoint(
                    x: (newCorners[0].x + newCorners[1].x) * 0.5 - (topDY / topLen) * gap,
                    y: (newCorners[0].y + newCorners[1].y) * 0.5 + (topDX / topLen) * gap
                )
            }
            rotationIcon.bounds = CGRect(x: 0, y: 0, width: 6 * r, height: 6 * r)
            rotationIcon.position = rotPos
            rotationIcon.setAffineTransform(CGAffineTransform(rotationAngle: dragAngle))
        }
        if singleReflowedText != nil {
            let outPath = CGMutablePath()
            outPath.addLines(between: newCorners)
            outPath.closeSubpath()
            outline.path = outPath
            outline.lineWidth = 1 / max(zoomRenderScale, 0.2)
        } else if lassoPolygon.count > 1 {
            let transformedPoly = lassoPolygon.map { viewPoint(fromPage: $0).applying(t) }
            let outPath = CGMutablePath()
            outPath.move(to: transformedPoly[0])
            var prev = transformedPoly[0]
            for next in transformedPoly.dropFirst() {
                if rectangleOutline {
                    outPath.addLine(to: next)
                } else {
                    outPath.addQuadCurve(to: CGPoint(x: (prev.x + next.x) * 0.5, y: (prev.y + next.y) * 0.5), control: prev)
                }
                prev = next
            }
            outPath.addLine(to: prev)
            outPath.closeSubpath()
            outline.path = outPath
            outline.lineWidth = 1 / max(zoomRenderScale, 0.2)
        }
        CATransaction.commit()
    }

    private let dragLayer = CALayer()
    private let outline = CAShapeLayer()
    private let cursor = CAShapeLayer()
    private var dustStream: StrokeRenderer.DustStream?
    private var hoverTip: InkStroke?
    private struct CursorStyle: Equatable {
        let tool: ToolKind
        let hex: String
        let radius: CGFloat
        let zoom: CGFloat
        let opacity: Double
        let eraserMode: EraserMode
        let night: Bool
        var calChisel: Double = 0
        var calTilt: Double = 0
    }
    private var cursorStyle: CursorStyle?
    private var recentHover: (tool: ToolKind, time: Double, location: CGPoint, ratio: Double)?
    private var landingRatio: Double?
    private lazy var readingTap: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(readingPencilTap(_:)))
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        return tap
    }()

    @objc private func readingPencilTap(_ tap: UITapGestureRecognizer) {
        let tool = settingsProvider().selectedTool
        guard !tool.isDrawingTool, tool != .eraser, tool != .laserPointer else { return }
        if tool == .lasso { return } // Resolved at lift, after lasso state settles.
        if tool == .hand, let hit = tapeHit(at: pagePoint(from: tap.location(in: self))) {
            toggleTapeDebounced(hit.tape.id, onPage: hit.page)
        } else {
            handleTap(tap)
        }
    }
    private weak var textModel: EditorViewModel?
    private var inlineText: UITextView?
    private var textOrigin = CGPoint.zero
    private var textWidth: CGFloat = 320
    private var textAngle: CGFloat = 0
    private var editorControls: [UIView] = []

    private var boxHeight: CGFloat = 0
    private var drawOrigin: CGPoint?
    private let boxGuide = CAShapeLayer()
    private var textLocked: Bool = false
    private var forceKeepEmptyText: Bool = false
    private var forceDeleteActiveText: Bool = false
    private var lastSavedTextID: UUID?
    private var textActions: UIStackView?
    private var textBackdrop: UIVisualEffectView?
    private var textPalettePopover: UIVisualEffectView?
    private var textPaletteOpen = false
    private var isPresentingTextColorPicker = false
    private var activeTextBoxMenuCount = 0
    private var suppressTextBarDismissUntil: CFTimeInterval = 0
    private var textColorPickerCoordinator: TextColorPickerCoordinator?
    private var externalCrossErasePrevPoints: [Int: CGPoint] = [:]

    private enum TextColorPickerTarget {
        case text
        case paperFill
    }

    private final class TextColorPickerCoordinator: NSObject, UIColorPickerViewControllerDelegate, UIPopoverPresentationControllerDelegate {
        let onSelect: (UIColor) -> Void
        let onFinish: () -> Void

        init(onSelect: @escaping (UIColor) -> Void, onFinish: @escaping () -> Void) {
            self.onSelect = onSelect
            self.onFinish = onFinish
        }

        func colorPickerViewControllerDidSelectColor(_ viewController: UIColorPickerViewController) {
            onSelect(viewController.selectedColor)
        }

        func colorPickerViewController(_ viewController: UIColorPickerViewController, didSelect color: UIColor, continuously: Bool) {
            onSelect(color)
        }

        func colorPickerViewControllerDidFinish(_ viewController: UIColorPickerViewController) {
            onFinish()
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            onFinish()
        }
    }
    private var textStyleButton: UIButton?
    private var textPaperButton: UIButton?
    private var textLockButton: UIButton?
    private var textMoreButton: UIButton?
    private var kbPresetButton: UIButton?
    private var kbFontButton: UIButton?
    private var kbSizeButton: UIButton?
    private var kbColorButton: UIButton?
    private var kbBoldButton: UIButton?
    private var kbItalicButton: UIButton?
    private var kbUnderlineButton: UIButton?
    private var kbStrikeButton: UIButton?
    private var kbCodeButton: UIButton?
    private var kbChecklistButton: UIButton?
    private var kbHighlightButton: UIButton?
    private var kbAlignButton: UIButton?

    private func nearestViewController() -> UIViewController? {
        var responder: UIResponder? = next
        while let r = responder {
            if let vc = r as? UIViewController { return vc }
            responder = r.next
        }
        return window?.rootViewController
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if !isInfiniteWhiteboard {
            superview?.clipsToBounds = false
            if let grand = superview?.superview, !(grand is UIScrollView) {
                grand.clipsToBounds = false
            }
        }
    }

    private func setCrossPageElevation(_ elevated: Bool) {
        let z: CGFloat = elevated ? 20 : 0
        layer.zPosition = z
        if elevated {
            clipsToBounds = false
            layer.masksToBounds = false
        }
        guard !isInfiniteWhiteboard else { return }
        if let parent = superview, !(parent is UIScrollView) {
            parent.layer.zPosition = z
            if elevated {
                parent.clipsToBounds = false
                parent.layer.masksToBounds = false
            }
            if let grand = parent.superview, !(grand is UIScrollView) {
                grand.layer.zPosition = z
                if elevated {
                    grand.clipsToBounds = false
                    grand.layer.masksToBounds = false
                }
            }
        }
    }

    /// Hit-tests active text-box chrome (action bar, drag/resize handles, live text box)
    /// and active selection handles even when dragged outside the PDF page bounds.
    /// Once deselected, returns `nil` so parts dragged outside the page cannot be clicked.
    func hitTestOutOfBoundsChrome(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let editor = inlineText {
            if let palette = textPalettePopover, !palette.isHidden {
                let p = convert(point, to: palette)
                if palette.bounds.contains(p), let hit = palette.hitTest(p, with: event) {
                    return hit
                }
            }
            if let panel = textBackdrop, !panel.isHidden {
                let p = convert(point, to: panel)
                if panel.bounds.contains(p), let hit = panel.hitTest(p, with: event) {
                    return hit
                }
            }
            for control in editorControls.reversed() where !control.isHidden {
                let p = convert(point, to: control)
                if control.bounds.insetBy(dx: -8, dy: -8).contains(p) {
                    return control
                }
            }
            let pEditor = convert(point, to: editor)
            if editor.bounds.contains(pEditor) {
                return editor.hitTest(pEditor, with: event) ?? editor
            }
        }
        if selection != nil {
            let pt = pagePoint(from: point)
            if hitShapeVertexIndex(at: pt) != nil || hitTestsActiveSelection(pt) {
                return self
            }
        }
        return nil
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let hit = hitTestOutOfBoundsChrome(point, with: event) {
            return hit
        }
        return super.hitTest(point, with: event)
    }

    private func commitTextAction(_ action: Int) {
        guard let editor = inlineText, let model = textModel else { return }
        if action == 5 {
            // Directly delete the active text box (whether empty, styled, or locked) without drift.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            forceDeleteActiveText = true
            forceKeepEmptyText = false
            textLocked = false
            editor.text = ""
            _ = editor.resignFirstResponder()
            CATransaction.commit()
            return
        }
        // Works immediately upon creation even when the text box is still empty!
        forceKeepEmptyText = true
        let existing = model.editingText?.id
        lastSavedTextID = nil
        _ = editor.resignFirstResponder()
        let page = model.ink.content(for: pageIndex)
        guard let id = lastSavedTextID ?? existing ?? page.texts.last?.id else { return }
        model.selectObjects(in: page, page: pageIndex, id: id)
        switch action {
        case 0: model.duplicateSelection()
        case 1: model.copyInk(cut: true)
        case 2: model.copyInk()
        case 3: model.reorderSelection(.up)
        case 4: model.reorderSelection(.down)
        case 6: model.reorderSelection(.front)
        case 7: model.reorderSelection(.back)
        default: break
        }
    }

    private func toggleTextLock() {
        guard let editor = inlineText else { return }
        textLocked.toggle()
        editor.inputView = textLocked ? UIView(frame: .zero) : nil
        editor.reloadInputViews()
        syncTextLockAppearance(editor)
        positionText(editor)
    }

    private func syncTextLockAppearance(_ editor: UITextView) {
        if let lockBtn = textLockButton {
            var cfg = lockBtn.configuration ?? .plain()
            cfg.image = UIImage(systemName: textLocked ? "lock.fill" : "lock.open", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
            cfg.background.backgroundColor = textLocked ? UIColor.systemOrange.withAlphaComponent(0.16) : .clear
            lockBtn.configuration = cfg
            lockBtn.tintColor = textLocked ? .systemOrange : .label
            lockBtn.accessibilityLabel = L10n(textLocked ? "解锁文本框" : "锁定文本框")
        }
        editor.layer.borderColor = (textLocked ? UIColor.systemOrange : selectionTint).cgColor
        (editor as? BoxEditor)?.isEditingLocked = textLocked
        for control in editorControls {
            control.isHidden = textLocked
            control.isUserInteractionEnabled = !textLocked
        }
    }

    private func rebuildBoxStyleMenu() {
        guard let box = inlineText as? BoxEditor else { return }
        let curBorder = box.paper.effectiveBorderStyle
        let curBorderColor = (box.paper.borderColor?.isEmpty == false) ? box.paper.borderColor! : "#2F7D8C"
        let curFill = box.paper.color ?? ""
        let curPattern = box.paper.pattern
        let curSpacing = box.paper.spacing

        let borderMenu = UIMenu(title: L10n("边框样式"), children: [
            ("无边框", "无"), ("细实线", "实线"), ("虚线框", "虚线"), ("圆角卡片", "圆角"), ("左侧强调线", "强调线")
        ].map { item in
            UIAction(title: L10n(item.0), state: curBorder == item.1 ? .on : .off) { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor else { return }
                ed.paper.borderStyle = item.1 == "无" ? nil : item.1
                if item.1 != "无" && (ed.paper.borderColor?.isEmpty ?? true) {
                    ed.paper.borderColor = "#2F7D8C"
                }
                self.rebuildBoxStyleMenu()
                self.positionText(ed)
            }
        })

        let borderColors: [(String, String)] = [
            ("青墨", "#2F7D8C"), ("炭黑", "#1C1C1E"), ("钴蓝", "#0A5CFF"),
            ("琥珀", "#D97706"), ("绯红", "#DC2626"), ("松绿", "#15803D")
        ]
        let borderColorMenu = UIMenu(title: L10n("边框颜色"), children: borderColors.map { pair in
            UIAction(title: L10n(pair.0), image: InkBoxIcons.colorSwatch(UIColor(hex: pair.1), size: 16),
                     state: curBorderColor.caseInsensitiveCompare(pair.1) == .orderedSame ? .on : .off) { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor else { return }
                ed.paper.borderColor = pair.1
                if ed.paper.effectiveBorderStyle == "无" { ed.paper.borderStyle = "圆角" }
                self.rebuildBoxStyleMenu()
                self.positionText(ed)
            }
        })

        let fills: [(String, String)] = [
            ("透明背景", ""), ("纯白卡片", "#FFFFFF"), ("暖米便签", "#FFF7D6"),
            ("晴蓝便签", "#E3F2FD"), ("浅粉便签", "#FCE7F3"), ("薄荷便签", "#DCFCE7"), ("淡紫便签", "#F3E8FF")
        ]
        let fillMenu = UIMenu(title: L10n("背景底色"), children: fills.map { pair in
            let swatch = pair.1.isEmpty
                ? InkBoxIcons.colorSwatch(.clear, size: 16, hasSlash: true)
                : InkBoxIcons.colorSwatch(UIColor(hex: pair.1), size: 16)
            return UIAction(title: L10n(pair.0), image: swatch,
                            state: curFill.caseInsensitiveCompare(pair.1) == .orderedSame ? .on : .off) { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor else { return }
                ed.paper.color = pair.1.isEmpty ? nil : pair.1
                self.rebuildBoxStyleMenu()
                self.positionText(ed)
            }
        })

        let patternMenu = UIMenu(title: L10n("底纸纹理"), children: ["空白", "横线", "方格", "点阵"].map { pat in
            UIAction(title: L10n(pat), state: curPattern == pat ? .on : .off) { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor else { return }
                ed.paper.pattern = pat
                self.rebuildBoxStyleMenu()
                self.positionText(ed)
            }
        })

        let spacingMenu = UIMenu(title: L10n("纹理间距"), children: [("紧凑 16pt", 16.0), ("标准 22pt", 22.0), ("宽松 30pt", 30.0)].map { item in
            UIAction(title: L10n(item.0), state: abs(curSpacing - item.1) < 1 ? .on : .off) { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor else { return }
                ed.paper.spacing = item.1
                self.rebuildBoxStyleMenu()
                self.positionText(ed)
            }
        })
        _ = fillMenu
        _ = patternMenu
        _ = spacingMenu

        let clearStyle = UIAction(title: L10n("清除边框与底纸"), attributes: .destructive) { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor else { return }
            ed.paper = BoxPaper(color: nil, pattern: "空白", spacing: 22, borderStyle: nil, borderColor: nil, cornerRadius: nil)
            self.rebuildBoxStyleMenu()
            self.positionText(ed)
        }

        if let styleBtn = textStyleButton {
            styleBtn.menu = UIMenu(title: L10n("边框样式"), children: [borderMenu, borderColorMenu, clearStyle])
            styleBtn.tintColor = box.paper.effectiveBorderStyle != "无" ? selectionTint : .label
        }
        if let paperBtn = textPaperButton {
            paperBtn.showsMenuAsPrimaryAction = false
            paperBtn.menu = nil
            let hasStyle = textPaletteOpen || !(box.paper.color ?? "").isEmpty || box.paper.pattern != "空白"
            paperBtn.tintColor = hasStyle ? selectionTint : .label
            var cfg = paperBtn.configuration ?? .plain()
            cfg.background.backgroundColor = textPaletteOpen ? selectionTint.withAlphaComponent(0.16) : .clear
            paperBtn.configuration = cfg
        }
        if textPaletteOpen {
            rebuildTextPalettePopoverContent()
        }
    }

    @objc private func toggleTextPalettePopover() {
        guard let editor = inlineText else { return }
        textPaletteOpen.toggle()
        if textPaletteOpen {
            ensureTextPalettePopover()
            rebuildTextPalettePopoverContent()
        }
        rebuildBoxStyleMenu()
        positionText(editor)
    }

    private func ensureTextPalettePopover() {
        guard textPalettePopover == nil else { return }
        let pop: UIVisualEffectView
        if #available(iOS 26.0, *) {
            pop = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
            pop.cornerConfiguration = .corners(radius: 20)
        } else {
            pop = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
            pop.layer.cornerRadius = 20
            pop.layer.cornerCurve = .continuous
            pop.clipsToBounds = true
        }
        pop.layer.zPosition = 220
        addSubview(pop)
        textPalettePopover = pop
    }

    private func srgbHexString(from color: UIColor) -> String {
        let resolved = color.resolvedColor(with: traitCollection)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let converted = resolved.cgColor.converted(to: srgb, intent: .defaultIntent, options: nil) ?? resolved.cgColor
        let comps = converted.components ?? [0, 0, 0, 1]
        let r: CGFloat = comps.count >= 3 ? comps[0] : comps[0]
        let g: CGFloat = comps.count >= 3 ? comps[1] : comps[0]
        let b: CGFloat = comps.count >= 3 ? comps[2] : comps[0]
        return String(format: "#%02X%02X%02X",
                      Int(round(min(CGFloat(1), max(CGFloat(0), r)) * 255)),
                      Int(round(min(CGFloat(1), max(CGFloat(0), g)) * 255)),
                      Int(round(min(CGFloat(1), max(CGFloat(0), b)) * 255)))
    }

    private func topPresentingViewController() -> UIViewController? {
        guard var vc = window?.rootViewController else { return nil }
        while let next = vc.presentedViewController, !next.isBeingDismissed {
            vc = next
        }
        return vc
    }

    private func applyPickedTextColor(_ targetColor: UIColor) {
        guard let ed = inlineText as? BoxEditor, !textLocked else { return }
        if ed.selectedRange.length > 0 {
            ed.apply { $0[.foregroundColor] = targetColor }
        } else {
            if ed.textStorage.length > 0 {
                ed.textStorage.addAttribute(.foregroundColor, value: targetColor, range: NSRange(location: 0, length: ed.textStorage.length))
            }
            ed.typingAttributes[.foregroundColor] = targetColor
            ed.refresh?()
        }
        syncTextFormattingBar()
        rebuildTextPalettePopoverContent()
    }

    private func presentTextColorPicker(target: TextColorPickerTarget, sourceView: UIView, initialColor: UIColor) {
        guard let presenter = topPresentingViewController() else { return }
        let picker = UIColorPickerViewController()
        picker.supportsAlpha = false
        picker.selectedColor = initialColor
        picker.title = L10n(target == .text ? "选择文字颜色" : "选择底纸背景色")
        let coordinator = TextColorPickerCoordinator(
            onSelect: { [weak self] color in
                guard let self else { return }
                switch target {
                case .text:
                    self.applyPickedTextColor(color)
                case .paperFill:
                    guard let ed = self.inlineText as? BoxEditor else { return }
                    ed.paper.color = self.srgbHexString(from: color)
                    self.rebuildBoxStyleMenu()
                    self.rebuildTextPalettePopoverContent()
                    self.positionText(ed)
                }
            },
            onFinish: { [weak self] in
                guard let self else { return }
                self.isPresentingTextColorPicker = false
                self.textColorPickerCoordinator = nil
                if let editor = self.inlineText, !editor.isFirstResponder {
                    editor.becomeFirstResponder()
                }
            }
        )
        textColorPickerCoordinator = coordinator
        picker.delegate = coordinator
        picker.modalPresentationStyle = .popover
        if let pop = picker.popoverPresentationController {
            pop.sourceView = sourceView
            pop.sourceRect = sourceView.bounds
            pop.permittedArrowDirections = .any
            pop.delegate = coordinator
        }
        isPresentingTextColorPicker = true
        presenter.present(picker, animated: true)
    }

    private func rebuildTextPalettePopoverContent() {
        guard let pop = textPalettePopover, let box = inlineText as? BoxEditor else { return }
        pop.contentView.subviews.forEach { $0.removeFromSuperview() }

        let root = UIStackView()
        root.axis = .vertical
        root.spacing = 10
        root.alignment = .fill
        root.translatesAutoresizingMaskIntoConstraints = false
        pop.contentView.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: pop.contentView.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: pop.contentView.trailingAnchor, constant: -16),
            root.topAnchor.constraint(equalTo: pop.contentView.topAnchor, constant: 14),
            root.bottomAnchor.constraint(equalTo: pop.contentView.bottomAnchor, constant: -14)
        ])

        func makeRowHeader(_ title: String) -> UILabel {
            let lbl = UILabel()
            lbl.text = L10n(title)
            lbl.font = .systemFont(ofSize: 12, weight: .semibold)
            lbl.textColor = .secondaryLabel
            lbl.setContentHuggingPriority(.required, for: .horizontal)
            lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            lbl.widthAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true
            return lbl
        }

        func makeCircleSwatch(hex: String?, selected: Bool, action: @escaping () -> Void) -> UIButton {
            let btn = UIButton(type: .custom)
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.widthAnchor.constraint(equalToConstant: 24).isActive = true
            btn.heightAnchor.constraint(equalToConstant: 24).isActive = true
            btn.layer.cornerRadius = 12
            btn.clipsToBounds = true
            if let hex, !hex.isEmpty {
                btn.backgroundColor = UIColor(hex: hex)
            } else {
                btn.backgroundColor = .clear
                let slash = UIImageView(image: UIImage(systemName: "nosign", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)))
                slash.tintColor = .secondaryLabel
                slash.translatesAutoresizingMaskIntoConstraints = false
                btn.addSubview(slash)
                NSLayoutConstraint.activate([
                    slash.centerXAnchor.constraint(equalTo: btn.centerXAnchor),
                    slash.centerYAnchor.constraint(equalTo: btn.centerYAnchor)
                ])
            }
            btn.layer.borderWidth = selected ? 2.2 : 0.8
            btn.layer.borderColor = selected ? selectionTint.cgColor : UIColor.separator.withAlphaComponent(0.6).cgColor
            btn.addAction(UIAction { _ in action() }, for: .touchUpInside)
            return btn
        }

        func makeCustomColorSwatch(activeHex: String?, action: @escaping (UIButton) -> Void) -> UIButton {
            let btn = UIButton(type: .custom)
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.widthAnchor.constraint(equalToConstant: 24).isActive = true
            btn.heightAnchor.constraint(equalToConstant: 24).isActive = true
            btn.layer.cornerRadius = 12
            btn.clipsToBounds = true
            let plusImg = UIImageView(image: UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)))
            plusImg.translatesAutoresizingMaskIntoConstraints = false
            if let activeHex, !activeHex.isEmpty {
                let c = UIColor(hex: activeHex)
                btn.backgroundColor = c
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
                c.getRed(&r, green: &g, blue: &b, alpha: &a)
                let lum = 0.299 * r + 0.587 * g + 0.114 * b
                plusImg.tintColor = lum > 0.65 ? .black : .white
                btn.layer.borderWidth = 2.2
                btn.layer.borderColor = selectionTint.cgColor
            } else {
                btn.backgroundColor = .secondarySystemFill
                plusImg.tintColor = .label
                btn.layer.borderWidth = 0.9
                btn.layer.borderColor = UIColor.separator.withAlphaComponent(0.7).cgColor
            }
            btn.addSubview(plusImg)
            NSLayoutConstraint.activate([
                plusImg.centerXAnchor.constraint(equalTo: btn.centerXAnchor),
                plusImg.centerYAnchor.constraint(equalTo: btn.centerYAnchor)
            ])
            btn.accessibilityLabel = L10n("自由选择颜色")
            btn.addAction(UIAction { [weak btn] _ in
                guard let btn else { return }
                action(btn)
            }, for: .touchUpInside)
            return btn
        }

        // Row 1: 文字颜色 (Text Color + Free Custom Picker)
        let currentTextColor: UIColor = {
            if box.selectedRange.length > 0 {
                return (box.textStorage.attribute(.foregroundColor, at: box.selectedRange.location, effectiveRange: nil) as? UIColor) ?? .label
            } else if box.textStorage.length > 0 {
                return (box.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor) ?? .label
            } else {
                return (box.typingAttributes[.foregroundColor] as? UIColor) ?? .label
            }
        }()
        let currentTextHex = srgbHexString(from: currentTextColor)
        let textColors = ["#1C1C1E", "#FFFFFF", "#DC2626", "#EA580C", "#D97706", "#15803D", "#0A5CFF", "#7C3AED"]
        let isCustomText = !currentTextHex.isEmpty && !textColors.contains(where: { $0.caseInsensitiveCompare(currentTextHex) == .orderedSame })
        let textColorRow = UIStackView()
        textColorRow.axis = .horizontal
        textColorRow.alignment = .center
        textColorRow.spacing = 7
        textColorRow.addArrangedSubview(makeRowHeader("文字"))
        for hex in textColors {
            let isSel = currentTextHex.caseInsensitiveCompare(hex) == .orderedSame
            textColorRow.addArrangedSubview(makeCircleSwatch(hex: hex, selected: isSel) { [weak self] in
                self?.applyPickedTextColor(UIColor(hex: hex))
            })
        }
        textColorRow.addArrangedSubview(makeCustomColorSwatch(activeHex: isCustomText ? currentTextHex : nil) { [weak self] btn in
            self?.presentTextColorPicker(target: .text, sourceView: btn, initialColor: currentTextColor)
        })
        let textRowSpacer = UIView()
        textColorRow.addArrangedSubview(textRowSpacer)
        root.addArrangedSubview(textColorRow)

        // Row 2: 底纸背景 (Paper Fill + Free Custom Picker)
        let curFill = box.paper.color ?? ""
        let fills: [String?] = [nil, "#FFFFFF", "#FFF7D6", "#E3F2FD", "#FCE7F3", "#DCFCE7", "#F3E8FF"]
        let isCustomFill = !curFill.isEmpty && !fills.compactMap({ $0 }).contains(where: { $0.caseInsensitiveCompare(curFill) == .orderedSame })
        let fillRow = UIStackView()
        fillRow.axis = .horizontal
        fillRow.alignment = .center
        fillRow.spacing = 7
        fillRow.addArrangedSubview(makeRowHeader("底色"))
        for hex in fills {
            let isSel = (hex == nil && curFill.isEmpty) || (hex != nil && curFill.caseInsensitiveCompare(hex!) == .orderedSame)
            fillRow.addArrangedSubview(makeCircleSwatch(hex: hex, selected: isSel) { [weak self] in
                guard let self, let ed = self.inlineText as? BoxEditor else { return }
                ed.paper.color = hex
                self.rebuildBoxStyleMenu()
                self.rebuildTextPalettePopoverContent()
                self.positionText(ed)
            })
        }
        fillRow.addArrangedSubview(makeCustomColorSwatch(activeHex: isCustomFill ? curFill : nil) { [weak self] btn in
            let initial = curFill.isEmpty ? UIColor(hex: "#FFF7D6") : UIColor(hex: curFill)
            self?.presentTextColorPicker(target: .paperFill, sourceView: btn, initialColor: initial)
        })
        let fillSpacer = UIView()
        fillRow.addArrangedSubview(fillSpacer)
        root.addArrangedSubview(fillRow)

        // Row 3: 底纸纹理 (Pattern)
        let patRow = UIStackView()
        patRow.axis = .horizontal
        patRow.alignment = .center
        patRow.spacing = 6
        patRow.addArrangedSubview(makeRowHeader("底纸"))
        for pat in ["空白", "横线", "方格", "点阵"] {
            let active = box.paper.pattern == pat
            let btn = UIButton(type: .system)
            var cfg = UIButton.Configuration.filled()
            cfg.title = L10n(pat)
            cfg.baseBackgroundColor = active ? selectionTint : UIColor.secondarySystemFill
            cfg.baseForegroundColor = active ? .white : .label
            cfg.cornerStyle = .capsule
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 11, bottom: 5, trailing: 11)
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
                var out = attrs
                out.font = .systemFont(ofSize: 12, weight: active ? .semibold : .regular)
                return out
            }
            btn.configuration = cfg
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
            btn.addAction(UIAction { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor else { return }
                ed.paper.pattern = pat
                self.rebuildBoxStyleMenu()
                self.rebuildTextPalettePopoverContent()
                self.positionText(ed)
            }, for: .touchUpInside)
            patRow.addArrangedSubview(btn)
        }
        let patSpacer = UIView()
        patRow.addArrangedSubview(patSpacer)
        root.addArrangedSubview(patRow)

        // Row 4: 纹理间距 + 清除 (Spacing + Clear)
        let footRow = UIStackView()
        footRow.axis = .horizontal
        footRow.alignment = .center
        footRow.spacing = 6
        footRow.addArrangedSubview(makeRowHeader("间距"))
        for (label, sp) in [("紧凑", 16.0), ("标准", 22.0), ("宽松", 30.0)] {
            let active = abs(box.paper.spacing - sp) < 1.0
            let btn = UIButton(type: .system)
            var cfg = UIButton.Configuration.filled()
            cfg.title = L10n(label)
            cfg.baseBackgroundColor = active ? selectionTint : UIColor.secondarySystemFill
            cfg.baseForegroundColor = active ? .white : .label
            cfg.cornerStyle = .capsule
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 11, bottom: 5, trailing: 11)
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
                var out = attrs
                out.font = .systemFont(ofSize: 12, weight: active ? .semibold : .regular)
                return out
            }
            btn.configuration = cfg
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
            btn.addAction(UIAction { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor else { return }
                ed.paper.spacing = sp
                self.rebuildBoxStyleMenu()
                self.rebuildTextPalettePopoverContent()
                self.positionText(ed)
            }, for: .touchUpInside)
            footRow.addArrangedSubview(btn)
        }
        let footSpacer = UIView()
        footRow.addArrangedSubview(footSpacer)
        let clearBtn = UIButton(type: .system)
        var clrCfg = UIButton.Configuration.plain()
        clrCfg.title = L10n("清除")
        clrCfg.baseForegroundColor = .systemRed
        clrCfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 4)
        clrCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var out = attrs
            out.font = .systemFont(ofSize: 12, weight: .medium)
            return out
        }
        clearBtn.configuration = clrCfg
        clearBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
        clearBtn.addAction(UIAction { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor else { return }
            ed.paper = BoxPaper(color: nil, pattern: "空白", spacing: 22, borderStyle: nil, borderColor: nil, cornerRadius: nil)
            self.rebuildBoxStyleMenu()
            self.rebuildTextPalettePopoverContent()
            self.positionText(ed)
        }, for: .touchUpInside)
        footRow.addArrangedSubview(clearBtn)
        root.addArrangedSubview(footRow)
    }

    private func rebuildBoxMoreMenu() {
        guard let moreBtn = textMoreButton else { return }
        let pasteAction = UIAction(title: L10n("粘贴文本"), image: MarkActionIcon.templateUIImage(.paste, size: 17)) { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked,
                  let str = UIPasteboard.general.string, !str.isEmpty else { return }
            ed.insertText(str)
            self.positionText(ed)
        }
        let copyPlain = UIAction(title: L10n("拷贝纯文本"), image: MarkActionIcon.templateUIImage(.copy, size: 17)) { [weak self] _ in
            guard let text = self?.inlineText?.text, !text.isEmpty else { return }
            UIPasteboard.general.string = text
        }
        let stackMenu = UIMenu(title: L10n("层级位置"), children: [
            UIAction(title: L10n("置于顶层"), image: MarkActionIcon.templateUIImage(.bringToFront, size: 17)) { [weak self] _ in self?.commitTextAction(6) },
            UIAction(title: L10n("置于底层"), image: MarkActionIcon.templateUIImage(.sendToBack, size: 17)) { [weak self] _ in self?.commitTextAction(7) }
        ])
        let autoFit = UIAction(title: L10n("自适应宽度"), image: UIImage(systemName: "arrow.left.and.right")) { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
            let unit = max(0.001, self.scaleX * max(1, self.zoomRenderScale))
            if ed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.textWidth = 220
            } else {
                let singleLine = ed.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
                self.textWidth = min(460, max(96, ceil(singleLine.width / unit) + 18))
            }
            self.boxHeight = 0
            self.positionText(ed)
        }
        let clearFmt = UIAction(title: L10n("清除文字格式"), image: UIImage(systemName: "eraser")) { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked, let model = self.textModel else { return }
            ed.clearFormatting(defaultSize: model.settings.width(for: .text), defaultColor: UIColor(hex: model.settings.colorHex(for: .text)))
            self.syncTextFormattingBar()
        }
        let speakAction = UIAction(title: L10n("朗读 / 停止朗读"), image: UIImage(systemName: "speaker.wave.2")) { [weak self] _ in
            (self?.inlineText as? BoxEditor)?.speak()
        }
        let saveDefault = UIAction(title: L10n("设为新建文本框默认样式"), image: UIImage(systemName: "star")) { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor, let model = self.textModel else { return }
            let d = UserDefaults.standard
            d.set(ed.paper.color ?? "", forKey: "box.fill")
            d.set(ed.paper.pattern, forKey: "box.pattern")
            d.set(ed.paper.spacing, forKey: "box.spacing")
            d.set(ed.paper.borderStyle ?? "", forKey: "box.borderStyle")
            d.set(ed.paper.borderColor ?? "", forKey: "box.borderColor")
            let pt = max(10, min(48, Double((ed.currentFont.pointSize / max(0.01, ed.unitScale)).rounded())))
            model.settings.setWidth(pt, for: .text)
            model.settings.setColorHex(ed.currentTextColor.hexString, for: .text)
            model.settings.textBold = ed.isBold
        }
        let savedPresets = UIMenu(title: L10n("常用文字样式"), children: (1...3).map { i -> UIMenu in
            let key = "box.font.\(i)"
            return UIMenu(title: L10nFormat("样式槽位 %d", i), children: [
                UIAction(title: L10nFormat("应用样式 %d", i)) { [weak self] _ in
                    guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked,
                          let data = UserDefaults.standard.data(forKey: key),
                          let run = try? JSONDecoder().decode(BoxRun.self, from: data) else { return }
                    ed.apply { $0 = run.attributes(ed.unitScale) }
                    self.syncTextFormattingBar()
                },
                UIAction(title: L10nFormat("保存到样式 %d", i)) { [weak self] _ in
                    guard let ed = self?.inlineText as? BoxEditor else { return }
                    var run = BoxRun(ed.activeAttributes, range: NSRange(location: 0, length: 0), base: ed.unitScale)
                    run.link = nil
                    UserDefaults.standard.set(try? JSONEncoder().encode(run), forKey: key)
                },
                UIAction(title: L10nFormat("清空样式 %d", i), attributes: .destructive) { _ in
                    UserDefaults.standard.removeObject(forKey: key)
                }
            ])
        })

        moreBtn.menu = UIMenu(children: [
            pasteAction, copyPlain, stackMenu, autoFit, clearFmt, speakAction, savedPresets, saveDefault
        ])
    }

    private func presentLinkDialog() {
        guard let ed = inlineText as? BoxEditor, !textLocked, let vc = nearestViewController(), let model = textModel else { return }
        let existingURL = (ed.activeAttributes[.link] as? URL)?.absoluteString ?? (ed.activeAttributes[.link] as? String) ?? ""
        let initialTarget = MarkableHyperlinkCodec.decode(existingURL)
        let selectedText = ed.selectedRange.length > 0
            ? (ed.textStorage.string as NSString).substring(with: ed.selectedRange)
            : ""
        let sheet = LinkTargetPickerSheet(
            currentItemID: model.item.id,
            currentPageCount: max(1, model.pageCount),
            currentOutline: model.ink.outline,
            allItems: model.store.items,
            initialLabel: selectedText,
            initialTarget: initialTarget,
            initialColorHex: "#0A5CFF",
            allowRemove: !existingURL.isEmpty,
            onConfirm: { [weak self, weak ed] target, label, _ in
                guard let ed else { return }
                let encoded = MarkableHyperlinkCodec.encode(target)
                ed.applyLink(encoded, title: label)
                self?.syncTextFormattingBar()
            },
            onRemove: { [weak self, weak ed] in
                guard let ed else { return }
                ed.applyLink("")
                self?.syncTextFormattingBar()
            }
        )
        let host = UIHostingController(rootView: sheet)
        host.modalPresentationStyle = .formSheet
        vc.present(host, animated: true)
    }

    private func makePillAccessoryButton(title: String? = nil, image: UIImage? = nil, minWidth: CGFloat = 36) -> UIButton {
        let btn = UIButton(type: .system)
        var cfg = UIButton.Configuration.plain()
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: title != nil ? 9 : 5, bottom: 4, trailing: title != nil ? 9 : 5)
        cfg.cornerStyle = .medium
        cfg.title = title
        cfg.image = image
        cfg.imagePadding = 4
        if title != nil {
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .systemFont(ofSize: 13.5, weight: .regular)
                return out
            }
        }
        btn.configuration = cfg
        btn.tintColor = .label
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.heightAnchor.constraint(equalToConstant: 36).isActive = true
        btn.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth).isActive = true
        btn.isPointerInteractionEnabled = true
        return btn
    }

    private func makeAccessoryDivider() -> UIView {
        let v = UIView()
        v.backgroundColor = UIColor.separator.withAlphaComponent(0.45)
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return v
    }

    private func syncTextFormattingBar() {
        guard let box = inlineText as? BoxEditor else { return }
        if let presetBtn = kbPresetButton {
            var cfg = presetBtn.configuration ?? .plain()
            cfg.title = "\(L10n(box.currentPresetTitle)) ▾"
            cfg.background.backgroundColor = UIColor.secondarySystemFill
            presetBtn.configuration = cfg
        }
        if let fontBtn = kbFontButton {
            var cfg = fontBtn.configuration ?? .plain()
            cfg.title = "\(L10n(box.currentFontDisplayName)) ▾"
            cfg.background.backgroundColor = UIColor.secondarySystemFill
            fontBtn.configuration = cfg
        }
        if let sizeBtn = kbSizeButton {
            let pt = Int((box.currentFont.pointSize / max(0.01, box.unitScale)).rounded())
            var cfg = sizeBtn.configuration ?? .plain()
            cfg.title = "\(pt)"
            sizeBtn.configuration = cfg
        }
        if let colorBtn = kbColorButton {
            var cfg = colorBtn.configuration ?? .plain()
            cfg.image = InkBoxIcons.colorSwatch(box.currentTextColor, size: 21)
            colorBtn.configuration = cfg
        }
        func markToggle(_ btn: UIButton?, glyph: InkBoxIcons.Glyph, active: Bool) {
            guard let btn else { return }
            var cfg = btn.configuration ?? .plain()
            cfg.image = InkBoxIcons.icon(glyph, size: 22, weight: active ? 1.85 : 1.35)
            cfg.background.backgroundColor = active ? selectionTint.withAlphaComponent(0.18) : .clear
            btn.configuration = cfg
            btn.tintColor = active ? selectionTint : .label
        }
        markToggle(kbBoldButton, glyph: .bold, active: box.isBold)
        markToggle(kbItalicButton, glyph: .italic, active: box.isItalic)
        markToggle(kbUnderlineButton, glyph: .underline, active: box.isUnderlined)
        markToggle(kbStrikeButton, glyph: .strikethrough, active: box.isStrikethrough)
        markToggle(kbCodeButton, glyph: .code, active: box.isCode)
        markToggle(kbChecklistButton, glyph: .checklist, active: box.isChecklistLine)
        if let hlBtn = kbHighlightButton {
            let hasHL = box.currentHighlightHex != nil
            var cfg = hlBtn.configuration ?? .plain()
            cfg.image = InkBoxIcons.icon(.textHighlight, size: 17, weight: hasHL ? 1.75 : 1.2)
            cfg.background.backgroundColor = hasHL ? UIColor.systemYellow.withAlphaComponent(0.28) : .clear
            hlBtn.configuration = cfg
            hlBtn.tintColor = hasHL ? UIColor.systemOrange : .label
        }
        if let alignBtn = kbAlignButton {
            let glyph: InkBoxIcons.Glyph = box.currentAlignment == .center ? .alignCenter : (box.currentAlignment == .right ? .alignRight : .alignLeft)
            var cfg = alignBtn.configuration ?? .plain()
            cfg.image = InkBoxIcons.icon(glyph, size: 17, weight: 1.2)
            alignBtn.configuration = cfg
        }
    }

    private func installTextTools(_ editor: UITextView) {
        // 1. Complete scrollable Keyboard Formatting Accessory Bar with original InkBoxIcons
        let accessory = UIInputView(frame: CGRect(x: 0, y: 0, width: max(320, bounds.width), height: 48), inputViewStyle: .keyboard)
        accessory.allowsSelfSizing = false
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 4
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)

        // Preset selector
        let presetBtn = makePillAccessoryButton(title: "\(L10n("正文")) ▾", minWidth: 64)
        presetBtn.showsMenuAsPrimaryAction = true
        presetBtn.menu = UIMenu(title: L10n("段落样式"), children: BoxTextPreset.allCases.map { preset in
            UIAction(title: L10n(preset.rawValue)) { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
                ed.applyPreset(preset)
                self.syncTextFormattingBar()
            }
        })
        kbPresetButton = presetBtn

        // Font selector
        let fontBtn = makePillAccessoryButton(title: "\(L10n("系统字体")) ▾", minWidth: 82)
        fontBtn.showsMenuAsPrimaryAction = true
        let fontChoices: [(String, String)] = [
            ("系统字体", "系统字体"), ("苹方", "PingFangSC-Regular"), ("宋体", "STSongti-SC-Regular"),
            ("Georgia", "Georgia"), ("Helvetica Neue", "HelveticaNeue"), ("Avenir Next", "AvenirNext-Regular"),
            ("Menlo 等宽", "Menlo-Regular"), ("Courier New", "CourierNewPSMT")
        ]
        fontBtn.menu = UIMenu(title: L10n("选择字体"), children: fontChoices.map { item in
            UIAction(title: L10n(item.0)) { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
                ed.setFontFace(item.1)
                self.syncTextFormattingBar()
            }
        })
        kbFontButton = fontBtn

        // Size stepper: [-] [18] [+]
        let minusBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.minus, size: 22, weight: 1.35), minWidth: 32)
        minusBtn.accessibilityLabel = L10n("减小字号")
        minusBtn.addTarget(self, action: #selector(smallerType), for: .touchUpInside)

        let sizeBtn = makePillAccessoryButton(title: "18", minWidth: 38)
        sizeBtn.showsMenuAsPrimaryAction = true
        sizeBtn.menu = UIMenu(title: L10n("字号"), children: [12, 14, 16, 18, 20, 24, 28, 36, 48].map { pt in
            UIAction(title: "\(pt) pt") { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
                ed.fontChange { $0.withSize(CGFloat(pt) * ed.unitScale) }
                self.syncTextFormattingBar()
            }
        })
        kbSizeButton = sizeBtn

        let plusBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.plus, size: 22, weight: 1.35), minWidth: 32)
        plusBtn.accessibilityLabel = L10n("增大字号")
        plusBtn.addTarget(self, action: #selector(largerType), for: .touchUpInside)

        // Color swatch picker
        let colorBtn = makePillAccessoryButton(image: InkBoxIcons.colorSwatch(.label, size: 21), minWidth: 34)
        colorBtn.accessibilityLabel = L10n("文字颜色")
        colorBtn.showsMenuAsPrimaryAction = true
        let inkColors: [(String, String)] = [
            ("炭黑", "#1C1C1E"), ("石墨灰", "#52525B"), ("钴蓝", "#0A5CFF"), ("黛青", "#2F7D8C"),
            ("绯红", "#DC2626"), ("琥珀橙", "#D97706"), ("松绿", "#15803D"), ("紫罗兰", "#7C3AED"),
            ("玫红", "#DB2777"), ("纯白", "#FFFFFF")
        ]
        var inkColorActions: [UIMenuElement] = inkColors.map { pair in
            UIAction(title: L10n(pair.0), image: InkBoxIcons.colorSwatch(UIColor(hex: pair.1), size: 16)) { [weak self] _ in
                self?.applyPickedTextColor(UIColor(hex: pair.1))
            }
        }
        inkColorActions.append(
            UIAction(title: L10n("自由选色…"), image: UIImage(systemName: "paintpalette")) { [weak self, weak colorBtn] _ in
                guard let self, let btn = colorBtn, let ed = self.inlineText as? BoxEditor else { return }
                let cur: UIColor = (ed.typingAttributes[.foregroundColor] as? UIColor) ?? .label
                self.presentTextColorPicker(target: .text, sourceView: btn, initialColor: cur)
            }
        )
        colorBtn.menu = UIMenu(title: L10n("文字颜色"), children: inkColorActions)
        kbColorButton = colorBtn

        // B / I / U / S toggles
        let boldBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.bold, size: 22, weight: 1.35), minWidth: 32)
        boldBtn.accessibilityLabel = L10n("粗体")
        boldBtn.addTarget(self, action: #selector(boldType), for: .touchUpInside)
        kbBoldButton = boldBtn

        let italicBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.italic, size: 22, weight: 1.35), minWidth: 32)
        italicBtn.accessibilityLabel = L10n("斜体")
        italicBtn.addTarget(self, action: #selector(italicType), for: .touchUpInside)
        kbItalicButton = italicBtn

        let underlineBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.underline, size: 22, weight: 1.35), minWidth: 32)
        underlineBtn.accessibilityLabel = L10n("下划线")
        underlineBtn.addTarget(self, action: #selector(underlineType), for: .touchUpInside)
        kbUnderlineButton = underlineBtn

        let strikeBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.strikethrough, size: 22, weight: 1.35), minWidth: 32)
        strikeBtn.accessibilityLabel = L10n("删除线")
        strikeBtn.addTarget(self, action: #selector(strikeType), for: .touchUpInside)
        kbStrikeButton = strikeBtn

        let codeBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.code, size: 22, weight: 1.35), minWidth: 34)
        codeBtn.accessibilityLabel = L10n("代码格式")
        codeBtn.addTarget(self, action: #selector(codeType), for: .touchUpInside)
        kbCodeButton = codeBtn

        // Text background highlight menu
        let hlBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.textHighlight, size: 22, weight: 1.35), minWidth: 34)
        hlBtn.accessibilityLabel = L10n("文字高亮")
        hlBtn.showsMenuAsPrimaryAction = true
        let hlColors: [(String, String?)] = [
            ("无高亮", nil), ("柔黄", "#FFF099"), ("浅绿", "#BBF7D0"),
            ("晴蓝", "#BFDBFE"), ("浅粉", "#FBCFE8"), ("淡紫", "#E9D5FF")
        ]
        hlBtn.menu = UIMenu(title: L10n("文字高亮底色"), children: hlColors.map { pair -> UIAction in
            let img: UIImage? = pair.1.map { InkBoxIcons.colorSwatch(UIColor(hex: $0), size: 16) }
                ?? InkBoxIcons.colorSwatch(.clear, size: 16, hasSlash: true)
            return UIAction(title: L10n(pair.0), image: img) { [weak self] _ in
                guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
                ed.setTextHighlight(pair.1)
                self.syncTextFormattingBar()
            }
        })
        kbHighlightButton = hlBtn

        // Link insertion
        let linkBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.link, size: 22, weight: 1.35), minWidth: 34)
        linkBtn.accessibilityLabel = L10n("插入链接")
        linkBtn.addAction(UIAction { [weak self] _ in self?.presentLinkDialog() }, for: .touchUpInside)

        // List buttons: checklist, bullet, numbered
        let checkBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.checklist, size: 22, weight: 1.35), minWidth: 34)
        checkBtn.accessibilityLabel = L10n("待办清单")
        checkBtn.addAction(UIAction { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
            ed.toggleListPrefix("check")
            self.syncTextFormattingBar()
        }, for: .touchUpInside)
        kbChecklistButton = checkBtn

        let bulletBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.bulletList, size: 22, weight: 1.35), minWidth: 34)
        bulletBtn.accessibilityLabel = L10n("无序列表")
        bulletBtn.addAction(UIAction { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
            ed.toggleListPrefix("bullet")
        }, for: .touchUpInside)

        let numBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.numberedList, size: 22, weight: 1.35), minWidth: 34)
        numBtn.accessibilityLabel = L10n("有序列表")
        numBtn.addAction(UIAction { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
            ed.toggleListPrefix("number")
        }, for: .touchUpInside)

        // Indent / Outdent
        let outdentBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.outdent, size: 22, weight: 1.35), minWidth: 34)
        outdentBtn.accessibilityLabel = L10n("减少缩进")
        outdentBtn.addAction(UIAction { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
            ed.paragraph(shift: -16)
        }, for: .touchUpInside)

        let indentBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.indent, size: 22, weight: 1.35), minWidth: 34)
        indentBtn.accessibilityLabel = L10n("增加缩进")
        indentBtn.addAction(UIAction { [weak self] _ in
            guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
            ed.paragraph(shift: 16)
        }, for: .touchUpInside)

        // Alignment + Line spacing menu
        let alignBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.alignLeft, size: 22, weight: 1.35), minWidth: 34)
        alignBtn.accessibilityLabel = L10n("对齐与行距")
        alignBtn.showsMenuAsPrimaryAction = true
        alignBtn.menu = UIMenu(children: [
            UIMenu(title: L10n("对齐方式"), options: .displayInline, children: [
                UIAction(title: L10n("左对齐"), image: InkBoxIcons.icon(.alignLeft, size: 16)) { [weak self] _ in
                    guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
                    ed.paragraph(.left); self.syncTextFormattingBar()
                },
                UIAction(title: L10n("居中对齐"), image: InkBoxIcons.icon(.alignCenter, size: 16)) { [weak self] _ in
                    guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
                    ed.paragraph(.center); self.syncTextFormattingBar()
                },
                UIAction(title: L10n("右对齐"), image: InkBoxIcons.icon(.alignRight, size: 16)) { [weak self] _ in
                    guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
                    ed.paragraph(.right); self.syncTextFormattingBar()
                }
            ]),
            UIMenu(title: L10n("行距"), children: [1.0, 1.25, 1.5, 2.0].map { mult -> UIAction in
                UIAction(title: L10nFormat("%.2g× 行距", mult)) { [weak self] _ in
                    guard let self, let ed = self.inlineText as? BoxEditor, !self.textLocked else { return }
                    ed.setLineHeightMultiple(mult)
                }
            })
        ])
        kbAlignButton = alignBtn

        // Speak button
        let speakBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.speak, size: 22, weight: 1.35), minWidth: 34)
        speakBtn.accessibilityLabel = L10n("朗读文本")
        speakBtn.addAction(UIAction { [weak self] _ in
            (self?.inlineText as? BoxEditor)?.speak()
        }, for: .touchUpInside)

        for view: UIView in [
            presetBtn, fontBtn, makeAccessoryDivider(),
            minusBtn, sizeBtn, plusBtn, makeAccessoryDivider(),
            colorBtn, boldBtn, italicBtn, underlineBtn, strikeBtn, codeBtn, makeAccessoryDivider(),
            hlBtn, linkBtn, makeAccessoryDivider(),
            checkBtn, bulletBtn, numBtn, makeAccessoryDivider(),
            outdentBtn, indentBtn, alignBtn, speakBtn
        ] {
            row.addArrangedSubview(view)
        }

        // Pinned right Done / Dismiss keyboard button
        let doneBtn = makePillAccessoryButton(image: InkBoxIcons.icon(.dismissKeyboard, size: 22, weight: 1.35), minWidth: 40)
        doneBtn.accessibilityLabel = L10n("完成编辑")
        doneBtn.tintColor = selectionTint
        doneBtn.addTarget(self, action: #selector(closeType), for: .touchUpInside)

        let rightSep = makeAccessoryDivider()
        // 75% opacity Liquid Glass backdrop behind the keyboard formatting bar!
        let kbGlass: UIVisualEffectView
        if #available(iOS 26.0, *) {
            kbGlass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
            kbGlass.cornerConfiguration = .capsule()
        } else {
            kbGlass = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
            kbGlass.layer.cornerRadius = 22
            kbGlass.layer.cornerCurve = .continuous
            kbGlass.clipsToBounds = true
        }
        kbGlass.alpha = 0.75
        kbGlass.isUserInteractionEnabled = false
        kbGlass.translatesAutoresizingMaskIntoConstraints = false
        accessory.backgroundColor = .clear
        accessory.addSubview(kbGlass)
        accessory.addSubview(scroll)
        accessory.addSubview(rightSep)
        accessory.addSubview(doneBtn)

        NSLayoutConstraint.activate([
            kbGlass.leadingAnchor.constraint(equalTo: accessory.safeAreaLayoutGuide.leadingAnchor, constant: 6),
            kbGlass.trailingAnchor.constraint(equalTo: accessory.safeAreaLayoutGuide.trailingAnchor, constant: -6),
            kbGlass.topAnchor.constraint(equalTo: accessory.topAnchor, constant: 2),
            kbGlass.bottomAnchor.constraint(equalTo: accessory.bottomAnchor, constant: -2),
            scroll.leadingAnchor.constraint(equalTo: accessory.safeAreaLayoutGuide.leadingAnchor, constant: 10),
            scroll.topAnchor.constraint(equalTo: accessory.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: accessory.bottomAnchor),
            scroll.trailingAnchor.constraint(equalTo: rightSep.leadingAnchor, constant: -6),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -4),
            row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            row.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            rightSep.centerYAnchor.constraint(equalTo: accessory.centerYAnchor),
            rightSep.trailingAnchor.constraint(equalTo: doneBtn.leadingAnchor, constant: -4),
            doneBtn.centerYAnchor.constraint(equalTo: accessory.centerYAnchor),
            doneBtn.trailingAnchor.constraint(equalTo: accessory.safeAreaLayoutGuide.trailingAnchor, constant: -10)
        ])
        editor.inputAccessoryView = accessory

        // 2. Floating Text Box Action Bar above box — Notability SF Symbol layout, ALWAYS clickable immediately upon creation!
        let actions = UIStackView()
        actions.axis = .horizontal
        actions.distribution = .fillEqually
        actions.spacing = 1

        func makeNotabilityButton(image: UIImage?, label: String, tint: UIColor = .label, menuButton: Bool = false) -> UIButton {
            let button: UIButton = menuButton ? TextBoxMenuButton(type: .system) : UIButton(type: .system)
            var config = UIButton.Configuration.plain()
            config.contentInsets = .zero
            config.image = image
            config.baseForegroundColor = tint
            config.cornerStyle = .capsule
            button.configuration = config
            button.configurationUpdateHandler = { [weak self] control in
                guard let self else { return }
                if control.isHighlighted {
                    control.configuration?.background.backgroundColor = .tertiarySystemFill
                } else if control !== self.textLockButton || !self.textLocked {
                    control.configuration?.background.backgroundColor = .clear
                }
            }
            button.isPointerInteractionEnabled = true
            if #available(iOS 17.0, *) {
                button.hoverStyle = UIHoverStyle(effect: .highlight, shape: .capsule)
            }
            button.accessibilityLabel = label
            button.tintColor = tint
            return button
        }
        func makeNotabilityButton(systemName: String, label: String, tint: UIColor = .label, pointSize: CGFloat = 18, menuButton: Bool = false) -> UIButton {
            makeNotabilityButton(
                image: UIImage(systemName: systemName, withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)),
                label: label,
                tint: tint,
                menuButton: menuButton
            )
        }

        let handleTextMenuVisibility: (Bool) -> Void = { [weak self] visible in
            guard let self else { return }
            if visible {
                self.activeTextBoxMenuCount += 1
                self.textActionBarHidden = false
            } else {
                self.activeTextBoxMenuCount = max(0, self.activeTextBoxMenuCount - 1)
                self.suppressTextBarDismissUntil = CACurrentMediaTime() + 0.22
                self.textActionBarHidden = false
                if let panel = self.textBackdrop {
                    panel.isHidden = false
                    panel.alpha = 1
                }
                if let stack = self.textActions {
                    stack.isHidden = false
                    stack.alpha = 1
                }
                if let ed = self.inlineText {
                    self.positionText(ed)
                    self.installTextBarDismissWatcher()
                }
            }
        }

        let styleBtn = makeNotabilityButton(systemName: "pencil", label: L10n("边框样式"), pointSize: 21, menuButton: true)
        styleBtn.showsMenuAsPrimaryAction = true
        (styleBtn as? TextBoxMenuButton)?.onMenuVisibilityChanged = handleTextMenuVisibility
        textStyleButton = styleBtn

        let paperBtn = makeNotabilityButton(systemName: "paintpalette", label: L10n("文字颜色与底纸"))
        paperBtn.addTarget(self, action: #selector(toggleTextPalettePopover), for: .touchUpInside)
        textPaperButton = paperBtn

        let dupBtn = makeNotabilityButton(image: MarkActionIcon.templateUIImage(.duplicate, size: 27), label: L10n("复制一份"))
        dupBtn.addAction(UIAction { [weak self] _ in self?.commitTextAction(0) }, for: .touchUpInside)

        let cutBtn = makeNotabilityButton(image: MarkActionIcon.templateUIImage(.cut, size: 27), label: L10n("剪切"))
        cutBtn.addAction(UIAction { [weak self] _ in self?.commitTextAction(1) }, for: .touchUpInside)

        let copyBtn = makeNotabilityButton(image: MarkActionIcon.templateUIImage(.copy, size: 27), label: L10n("拷贝"))
        copyBtn.addAction(UIAction { [weak self] _ in self?.commitTextAction(2) }, for: .touchUpInside)

        let lockBtn = makeNotabilityButton(systemName: textLocked ? "lock.fill" : "lock.open", label: L10n("锁定文本框"))
        lockBtn.addAction(UIAction { [weak self] _ in self?.toggleTextLock() }, for: .touchUpInside)
        textLockButton = lockBtn

        let upBtn = makeNotabilityButton(image: MarkActionIcon.templateUIImage(.moveUp, size: 27), label: L10n("上移一层"))
        upBtn.addAction(UIAction { [weak self] _ in self?.commitTextAction(3) }, for: .touchUpInside)

        let downBtn = makeNotabilityButton(image: MarkActionIcon.templateUIImage(.moveDown, size: 27), label: L10n("下移一层"))
        downBtn.addAction(UIAction { [weak self] _ in self?.commitTextAction(4) }, for: .touchUpInside)

        let delBtn = makeNotabilityButton(systemName: "trash", label: L10n("删除文本框"), tint: .systemRed)
        delBtn.addAction(UIAction { [weak self] _ in self?.commitTextAction(5) }, for: .touchUpInside)

        let moreBtn = makeNotabilityButton(systemName: "ellipsis.circle", label: L10n("更多操作"), menuButton: true)
        moreBtn.showsMenuAsPrimaryAction = true
        (moreBtn as? TextBoxMenuButton)?.onMenuVisibilityChanged = handleTextMenuVisibility
        textMoreButton = moreBtn

        for btn in [styleBtn, paperBtn, dupBtn, cutBtn, copyBtn, lockBtn, upBtn, downBtn, delBtn, moreBtn] {
            actions.addArrangedSubview(btn)
        }

        rebuildBoxStyleMenu()
        rebuildBoxMoreMenu()

        let material: UIVisualEffectView
        if #available(iOS 26.0, *) {
            // Keep outer UIGlassEffect non-interactive (buttons handle their own hover/press) so iOS 26
            // menu presentation portals never orphan contentView subviews into an empty glass capsule.
            let glass = UIGlassEffect(style: .regular)
            glass.isInteractive = false
            material = UIVisualEffectView(effect: glass)
            material.cornerConfiguration = .capsule()
        } else {
            material = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
            material.layer.cornerRadius = 22
            material.layer.cornerCurve = .continuous
            material.clipsToBounds = true
        }
        actions.translatesAutoresizingMaskIntoConstraints = false
        material.contentView.addSubview(actions)
        NSLayoutConstraint.activate([
            actions.leadingAnchor.constraint(equalTo: material.contentView.leadingAnchor, constant: 5),
            actions.trailingAnchor.constraint(equalTo: material.contentView.trailingAnchor, constant: -5),
            actions.topAnchor.constraint(equalTo: material.contentView.topAnchor, constant: 3),
            actions.bottomAnchor.constraint(equalTo: material.contentView.bottomAnchor, constant: -3)
        ])
        addSubview(material)
        textActions = actions
        textBackdrop = material

        editor.layer.borderWidth = 0.85 / zoomRenderScale
        editor.layer.borderColor = (textLocked ? UIColor.systemOrange : selectionTint).cgColor

        // Notability-style move grip + 4 corner resize handles
        for index in 0..<5 {
            let control = UIButton(type: .system)
            if index == 0 {
                control.setImage(UIImage(systemName: "line.3.horizontal", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)), for: .normal)
                control.backgroundColor = .secondarySystemBackground
                control.layer.borderWidth = 0.6
                control.layer.borderColor = UIColor.separator.withAlphaComponent(0.5).cgColor
                control.accessibilityLabel = L10n("拖动文本框")
                control.addTarget(self, action: #selector(toggleTextActionBarFromHandle), for: .touchUpInside)
            } else {
                let dot = UIGraphicsImageRenderer(size: CGSize(width: 11, height: 11)).image { _ in
                    self.selectionTint.setFill()
                    UIBezierPath(ovalIn: CGRect(x: 1, y: 1, width: 9, height: 9)).fill()
                }.withRenderingMode(.alwaysOriginal)
                control.setImage(dot, for: .normal)
                control.backgroundColor = .clear
                control.accessibilityLabel = L10n("调整文本框大小")
            }
            control.tintColor = selectionTint
            control.tag = index
            control.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(adjustText(_:))))
            addSubview(control)
            editorControls.append(control)
        }
        syncTextLockAppearance(editor)
        syncTextFormattingBar()
    }

    @objc private func smallerType() { guard !textLocked else { return }; changeSize(-1) }
    @objc private func largerType() { guard !textLocked else { return }; changeSize(1) }
    @objc private func closeType() { inlineText?.resignFirstResponder() }
    @objc private func boldType() { guard !textLocked else { return }; (inlineText as? BoxEditor)?.toggle(.traitBold); syncTextFormattingBar() }
    @objc private func italicType() { guard !textLocked else { return }; (inlineText as? BoxEditor)?.toggle(.traitItalic); syncTextFormattingBar() }
    @objc private func underlineType() { guard !textLocked else { return }; (inlineText as? BoxEditor)?.toggleUnderline(); syncTextFormattingBar() }
    @objc private func strikeType() { guard !textLocked else { return }; (inlineText as? BoxEditor)?.toggleStrikethrough(); syncTextFormattingBar() }
    @objc private func codeType() { guard !textLocked else { return }; (inlineText as? BoxEditor)?.toggleCode(); syncTextFormattingBar() }
    private func changeSize(_ delta: Double) {
        guard let editor = inlineText as? BoxEditor else { return }
        editor.fontChange { font in
            font.withSize(min(144, max(6, font.pointSize / editor.unitScale + delta)) * editor.unitScale)
        }
        syncTextFormattingBar()
    }

    private var dragBox: CGRect?
    private var isDraggingTextBox = false
    private var textActionBarHidden = false
    private var lastTextDragEndTime: CFTimeInterval = 0
    private var textOpenTool: ToolKind?

    private final class TextBoxMenuButton: UIButton {
        private(set) var isMenuOpen = false
        var onMenuVisibilityChanged: ((Bool) -> Void)?

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                             animator: UIContextMenuInteractionAnimating?) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            isMenuOpen = true
            onMenuVisibilityChanged?(true)
        }

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willEndFor configuration: UIContextMenuConfiguration,
                                             animator: UIContextMenuInteractionAnimating?) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            if let animator {
                animator.addCompletion { [weak self] in
                    self?.isMenuOpen = false
                    self?.onMenuVisibilityChanged?(false)
                }
            } else {
                isMenuOpen = false
                onMenuVisibilityChanged?(false)
            }
        }
    }

    private final class TextBarDismissWatcher: UIGestureRecognizer {
        weak var owner: InkCanvasView?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            guard let owner,
                  owner.activeTextBoxMenuCount == 0,
                  CACurrentMediaTime() >= owner.suppressTextBarDismissUntil,
                  (owner.textStyleButton as? TextBoxMenuButton)?.isMenuOpen != true,
                  (owner.textMoreButton as? TextBoxMenuButton)?.isMenuOpen != true,
                  let panel = owner.textBackdrop, !panel.isHidden, !owner.isPresentingTextColorPicker else {
                state = .failed
                return
            }
            let hitPanel = touches.contains { touch in
                panel.bounds.insetBy(dx: -4, dy: -4).contains(touch.location(in: panel))
            }
            let hitPalette = owner.textPalettePopover.map { pop in
                !pop.isHidden && touches.contains { touch in
                    pop.bounds.insetBy(dx: -4, dy: -4).contains(touch.location(in: pop))
                }
            } ?? false
            let hitControl = touches.contains { touch in
                owner.editorControls.contains { ctrl in
                    !ctrl.isHidden && ctrl.bounds.insetBy(dx: -12, dy: -12).contains(touch.location(in: ctrl))
                }
            }
            let hitEditor = owner.inlineText.map { editor in
                touches.contains { touch in
                    editor.bounds.insetBy(dx: -8, dy: -8).contains(touch.location(in: editor))
                }
            } ?? false
            // Never dismiss the floating text bar when tapping the software keyboard or its inputAccessoryView bar!
            let hitKeyboardOrAccessory = touches.contains { touch in
                if let accessory = owner.inlineText?.inputAccessoryView,
                   let v = touch.view, v.isDescendant(of: accessory) {
                    return true
                }
                if let touchWin = touch.window, touchWin !== owner.window {
                    return true
                }
                if owner.textBoxLastKeyboardHeight > 20, let win = owner.window {
                    let ptInWin = touch.location(in: win)
                    if ptInWin.y >= win.bounds.maxY - owner.textBoxLastKeyboardHeight - 56 {
                        return true
                    }
                }
                return false
            }
            if !hitPanel && !hitPalette && !hitControl && !hitEditor && !hitKeyboardOrAccessory {
                owner.hideTextActionBar()
            }
            state = .failed
        }
    }

    private var textBarDismissWatcher: TextBarDismissWatcher?

    private func installTextBarDismissWatcher() {
        removeTextBarDismissWatcher()
        guard let win = window else { return }
        let watcher = TextBarDismissWatcher()
        watcher.owner = self
        watcher.cancelsTouchesInView = false
        watcher.delaysTouchesBegan = false
        watcher.delaysTouchesEnded = false
        win.addGestureRecognizer(watcher)
        textBarDismissWatcher = watcher
    }

    private func removeTextBarDismissWatcher() {
        if let watcher = textBarDismissWatcher {
            watcher.view?.removeGestureRecognizer(watcher)
            textBarDismissWatcher = nil
        }
    }

    func hideTextActionBar() {
        textActionBarHidden = true
        textPaletteOpen = false
        textBackdrop?.isHidden = true
        textPalettePopover?.isHidden = true
    }

    @objc private func toggleTextActionBarFromHandle() {
        guard let editor = inlineText, !isDraggingTextBox else { return }
        // Ignore stray touchUpInside right after releasing a drag on the move grip!
        guard CACurrentMediaTime() - lastTextDragEndTime > 0.28 else { return }
        textActionBarHidden.toggle()
        positionText(editor)
        if !textActionBarHidden {
            installTextBarDismissWatcher()
        }
    }

    @objc private func adjustText(_ pan: UIPanGestureRecognizer) {
        guard !textLocked, let editor = inlineText else { return }
        if pan.state == .began {
            let unit = max(0.001, scaleX * max(1, zoomRenderScale))
            dragBox = CGRect(origin: textOrigin, size: CGSize(width: textWidth, height: editor.bounds.height / unit))
            isDraggingTextBox = true
            if (pan.view?.tag ?? 0) == 0, let win = window {
                beginSelectionAutoScrollTracking(windowPoint: pan.location(in: win), isTextBox: true)
            }
            textPaletteOpen = false
            textBackdrop?.isHidden = true
            textPalettePopover?.isHidden = true
            alignmentCandidates = collectAlignmentCandidates(excludingTextID: textModel?.editingText?.id)
            lastSnapKeyX = nil
            lastSnapKeyY = nil
            alignHaptic.prepare()
        }
        guard let start = dragBox else { return }
        let finishing = [.ended, .failed, .cancelled].contains(pan.state)
        defer {
            if finishing {
                stopSelectionAutoScroll()
                lastTextDragEndTime = CACurrentMediaTime()
                dragBox = nil
                isDraggingTextBox = false
                textActionBarHidden = false
                clearAlignmentGuides()
                alignmentCandidates = []
                positionText(editor)
                installTextBarDismissWatcher()
            }
        }
        guard pan.state == .changed || pan.state == .ended else { return }
        let delta = pan.translation(in: self)
        let x = delta.x / scaleX, y = delta.y / scaleY
        let tag = pan.view?.tag ?? 0
        if tag == 0 {
            let rawOrigin = CGPoint(x: start.minX + x, y: start.minY + y)
            let movingRect = CGRect(origin: rawOrigin, size: start.size)
            let snap = AlignmentGuideEngine.snapMove(
                movingRect: movingRect,
                candidates: alignmentCandidates,
                pageBounds: alignmentPageBounds,
                template: template,
                zoomScale: effectiveAlignZoomScale,
                paperStyle: paperStyle,
                isInfiniteWhiteboard: isInfiniteWhiteboard
            )
            textOrigin = CGPoint(x: rawOrigin.x + snap.delta.x, y: rawOrigin.y + snap.delta.y)
            renderAlignmentGuides(snap.guides)
            fireSnapHapticIfNeeded(keyX: snap.snapKeyX, keyY: snap.snapKeyY)
            if pan.state == .changed, let win = window {
                updateSelectionAutoScrollTracking(windowPoint: pan.location(in: win))
            }
        } else {
            let left = tag == 1 || tag == 3, top = tag <= 2
            let c = cos(textAngle), d = sin(textAngle)
            let dx = x * c + y * d, dy = y * c - x * d
            textWidth = max(48, start.width + (left ? -dx : dx))
            let unit = max(0.001, scaleX * max(1, zoomRenderScale))
            let fit = editor.sizeThatFits(CGSize(width: textWidth * unit, height: .greatestFiniteMagnitude))
            boxHeight = max(24, fit.height / unit, start.height + (top ? -dy : dy))
            let u = left ? start.width - textWidth : 0
            let v = top ? start.height - boxHeight : 0
            textOrigin = CGPoint(x: start.minX + u * c - v * d, y: start.minY + u * d + v * c)
            if abs(textAngle) < 0.01 {
                let rawRect = CGRect(x: textOrigin.x, y: textOrigin.y, width: textWidth, height: boxHeight)
                let snap = AlignmentGuideEngine.snapResize(
                    rect: rawRect,
                    movingLeft: left,
                    movingTop: top,
                    candidates: alignmentCandidates,
                    pageBounds: alignmentPageBounds,
                    zoomScale: effectiveAlignZoomScale
                )
                textOrigin = snap.rect.origin
                textWidth = snap.rect.width
                boxHeight = max(fit.height / unit, snap.rect.height)
                renderAlignmentGuides(snap.guides)
            }
        }
        positionText(editor)
    }

    func syncTextEditor(_ model: EditorViewModel) {
        textModel = model
        if model.activePDFTextSelection?.pageIndex != pageIndex && !pdfSelectedLineRects.isEmpty {
            clearPDFSelectionOverlay()
        }
        if !hasActiveTouch, model.settings.selectedTool == .lasso {
            if let target = model.selection, target.pageIndex == pageIndex {
                model.selectionCanvas = self
                if selection != target { adoptSelection(target) }
            } else if selection != nil { adoptSelection(nil) }
        }
        guard let editor = inlineText else { return }
        let toolSwitched = (textOpenTool != nil && model.settings.selectedTool != textOpenTool)
        if model.editingTextPage != pageIndex || toolSwitched {
            DispatchQueue.main.async { editor.resignFirstResponder() }
        } else { positionText(editor) }
    }

    func editSelectedText() {
        guard let model = textModel, let id = model.selection?.textIDs.first,
              let text = content.texts.first(where: { $0.id == id }) else { return }
        model.clearSelection()
        beginText(at: CGPoint(x: text.x, y: text.y), target: id, selectAll: true)
    }

    private var enclosingPDFViewForZoom:PDFView? {
        var v = superview
        while let view = v {
            if let pdf = view as? PDFView { return pdf }
            v = view.superview
        }
        return nil
    }

    @objc private func holdText(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, inlineText == nil else { return }
        let tool = settingsProvider().selectedTool
        if (tool.isDrawingTool || tool == .hand || tool == .lasso) && activeTouch == nil {
            let loc = gesture.location(in:self)
            let point = pagePoint(from:loc)
            if !UserDefaults.standard.bool(forKey:"noFill"),
               let shape = fillableStroke(containing: point) {
                let s = settingsProvider()
                let fillTool: ToolKind = (tool.isDrawingTool || tool == .shape) ? tool : shape.tool
                let defaultHex: String = (tool.isDrawingTool || tool == .shape) ? s.colorHex(for: tool) : shape.colorHex
                let fillOpacity: Double = {
                    switch fillTool {
                    case .highlighter: return tool.isDrawingTool ? s.highlighterOpacity : (shape.highlighterOpacity ?? s.highlighterOpacity)
                    case .pencil: return tool.isDrawingTool ? s.pencilOpacity : (shape.pencilOpacity ?? s.pencilOpacity)
                    default: return 1.0
                    }
                }()
                textModel?.toggleShapeFill(
                    page: pageIndex,
                    id: shape.id,
                    defaultFillColorHex: defaultHex,
                    fillTool: fillTool,
                    fillOpacity: fillOpacity
                )
                if let model = textModel {
                    appliedContentRevision = model.pageRevision(for: pageIndex)
                    content = model.ink.content(for: pageIndex)
                }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            } else if tool.isDrawingTool && UserDefaults.standard.bool(forKey:"holdZoom") {
                if let pdf = enclosingPDFViewForZoom {
                    let target = pdf.convert(loc,from:self)
                    guard let page = pdf.page(for:target,nearest:true) else { return }
                    let anchor = pdf.convert(target,to:page)
                    pdf.scaleFactor = min(pdf.maxScaleFactor,pdf.scaleFactor*1.6)
                    let size = pdf.convert(pdf.bounds,to:page).size
                    pdf.go(to:PDFDestination(page:page,at:CGPoint(x:anchor.x-size.width/2,y:anchor.y+size.height/2)))
                } else if isInfiniteWhiteboard {
                    let z = min(8,whiteboardZoom*1.6)
                    setCamera(zoom:z,offset:CGPoint(x:loc.x-point.x*z,y:loc.y-point.y*z))
                }
            }
            return
        }
        guard tool == .text else { return }
        let p = pagePoint(from:gesture.location(in:self))
        beginText(at:p,box:CGRect(origin:p,size:CGSize(width:180,height:30)))
    }

    func openTextForEditing(at pagePoint: CGPoint, target: UUID) {
        beginText(at: pagePoint, target: target)
    }

    private func beginText(at point: CGPoint, target: UUID? = nil, box: CGRect? = nil, selectAll: Bool = false) {
        guard let model = textModel, inlineText == nil else { return }
        model.textTap(page: pageIndex, point: point, target: target, create: box != nil)
        guard model.showTextEditor else { return }
        let existing = model.editingText
        if let existing {
            textOrigin = CGPoint(x: existing.x, y: existing.y)
        } else if box != nil {
            textOrigin = point
        } else {
            let size = model.settings.width(for: .text)
            let face = UserDefaults.standard.string(forKey: "box.face") ?? ""
            let font = UIFont(name: face, size: size) ?? StrokeRenderer.annotationFont(size: size, bold: model.settings.textBold, italic: false)
            let ins = BoxPaper.current.contentInsets
            let aligned = CGPoint(x: point.x - ins.left, y: point.y - ins.top - font.lineHeight * 0.5)
            textOrigin = aligned
            model.pendingTextPoint = aligned
        }
        textWidth = existing?.width ?? box?.width ?? 180
        boxHeight = existing?.minimumHeight ?? box?.height ?? 0
        textAngle = existing?.rotation ?? 0
        textLocked = existing?.locked == true
        forceKeepEmptyText = false
        forceDeleteActiveText = false
        isDraggingTextBox = false
        textActionBarHidden = false
        textOpenTool = model.settings.selectedTool
        let editor = BoxEditor()
        editor.paper = existing?.paper ?? BoxPaper.current
        editor.spellCheckingType = UserDefaults.standard.bool(forKey: "box.noSpell") ? .no : .yes
        editor.refresh = { [weak self, weak editor] in
            if let self, let editor {
                self.preserveEnclosingScrollOffset(duration: 0.16) {
                    self.positionText(editor)
                }
                self.syncTextFormattingBar()
            }
        }
        editor.backgroundColor = .clear
        editor.textContainer.lineFragmentPadding = 0
        editor.isScrollEnabled = false
        editor.contentInsetAdjustmentBehavior = .never
        if let existing {
            editor.attributedText = StrokeRenderer.styledText(existing)
            editor.normalizeCheckboxGlyphAttributes()
            if editor.attributedText.length > 0 {
                let probe = (existing.text.hasPrefix("☐ ") || existing.text.hasPrefix("☑ "))
                    ? min(2, editor.attributedText.length - 1)
                    : 0
                editor.typingAttributes = editor.attributedText.attributes(at: probe, effectiveRange: nil)
                editor.sanitizeSelectionAndTypingAttributes()
            } else {
                let fallbackFont = StrokeRenderer.annotationFont(size: existing.fontSize, bold: existing.bold, italic: existing.italic == true)
                editor.font = fallbackFont
                editor.typingAttributes = [.font: fallbackFont, .foregroundColor: UIColor(hex: existing.colorHex)]
            }
        } else {
            let size = model.settings.width(for: .text)
            let face = UserDefaults.standard.string(forKey: "box.face") ?? ""
            let font = UIFont(name: face, size: size) ?? StrokeRenderer.annotationFont(size: size, bold: model.settings.textBold, italic: false)
            editor.font = font
            editor.typingAttributes = [.font: font, .foregroundColor: UIColor(hex: model.settings.colorHex(for: .text))]
        }
        editor.applyPaperInsets()
        editor.applyRuledLineAlignment()
        editor.delegate = self
        if textLocked {
            editor.inputView = UIView(frame: .zero)
        }
        inlineText = editor
        addSubview(editor)
        installTextTools(editor)
        if !isInfiniteWhiteboard { setCrossPageElevation(true) }
        positionText(editor)
        installTextBarDismissWatcher()
        if existing != nil {
            invalidateCache()
            onTextEditingStateChanged?()
        }
        textBoxIsNewlyCreated = (existing == nil)
        textBoxLastKeyboardHeight = 0
        installTextKeyboardScrollGuard()
        preserveEnclosingScrollOffset(duration: 0.65) {
            editor.becomeFirstResponder()
            if selectAll, !textLocked, editor.textStorage.length > 0 {
                editor.selectedRange = NSRange(location: 0, length: editor.textStorage.length)
                syncTextFormattingBar()
            } else if existing != nil, !textLocked,
               let caret = editor.closestPosition(to: editor.convert(viewPoint(fromPage: point), from: self)) {
                editor.selectedTextRange = editor.textRange(from: caret, to: caret)
            }
        }
        if textBoxIsNewlyCreated {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                guard let self, self.inlineText != nil, self.textBoxLastKeyboardHeight < 1 else { return }
                self.smoothScrollTextBoxIntoView(keyboardEndFrameInScreen: nil, duration: 0.28)
            }
        }
        syncTextFormattingBar()
    }

    private var editorLayoutScale: CGFloat = 1
    private var editorLayoutDensity: CGFloat = 1
    private var textScrollLockToken: UInt64 = 0
    private var textScrollLockedOffset: CGPoint?
    private var textKeyboardObservers: [NSObjectProtocol] = []
    private var textBoxIsNewlyCreated = false
    private var textBoxLastKeyboardHeight: CGFloat = 0
    private var lastKnownKeyboardScreenFrame: CGRect?
    private var whiteboardTextScrollTimer: Timer?
    private weak var savedTextScrollView: UIScrollView?
    private var savedTextScrollBottomInset: CGFloat?
    private weak var pendingTextDismissTouch: UITouch?
    private var pendingTextDismissStartWin: CGPoint = .zero

    /// Finds the enclosing PDFView's internal UIScrollView (skipping the UITextView itself).
    private func enclosingPDFScrollView() -> UIScrollView? {
        guard !isInfiniteWhiteboard else { return nil }
        var view = superview
        while let current = view {
            if let scroll = current as? UIScrollView, !(scroll is UITextView) {
                return scroll
            }
            view = current.superview
        }
        return nil
    }

    /// Prevents UIKit's UIScrollView caret/keyboard auto-scroll from teleporting the PDF page
    /// when a transformed BoxEditor becomes first responder or updates its layout/selection.
    private func preserveEnclosingScrollOffset(duration: TimeInterval, around work: () -> Void) {
        guard let scroll = enclosingPDFScrollView(),
              !scroll.isDragging, !scroll.isTracking, !scroll.isDecelerating, !scroll.isZooming else {
            work()
            return
        }
        let savedOffset = scroll.contentOffset
        textScrollLockedOffset = savedOffset
        textScrollLockToken &+= 1
        let token = textScrollLockToken
        work()
        let restoreIfUninterrupted: () -> Void = { [weak self, weak scroll] in
            guard let self, let scroll,
                  self.textScrollLockToken == token,
                  self.inlineText != nil else { return }
            if scroll.isDragging || scroll.isTracking || scroll.isZooming {
                self.textScrollLockedOffset = nil
                self.textScrollLockToken &+= 1
                return
            }
            if abs(scroll.contentOffset.x - savedOffset.x) > 0.5 ||
               abs(scroll.contentOffset.y - savedOffset.y) > 0.5 {
                UIView.performWithoutAnimation {
                    scroll.setContentOffset(savedOffset, animated: false)
                }
            }
        }
        restoreIfUninterrupted()
        let checkpoints: [TimeInterval] = duration > 0.25 ? [0.0, 0.05, 0.16, 0.32, 0.55] : [0.0, 0.05]
        for delay in checkpoints where delay <= duration {
            if delay == 0 {
                DispatchQueue.main.async(execute: restoreIfUninterrupted)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: restoreIfUninterrupted)
            }
        }
    }

    private func installTextKeyboardScrollGuard() {
        removeTextKeyboardScrollGuard()
        let names: [Notification.Name] = [
            UIResponder.keyboardWillShowNotification,
            UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillChangeFrameNotification
        ]
        textKeyboardObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, self.inlineText != nil else { return }
                let kbFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval) ?? 0.28

                if !self.isInfiniteWhiteboard,
                   let scroll = self.enclosingPDFScrollView(),
                   let locked = self.textScrollLockedOffset,
                   !scroll.isDragging, !scroll.isTracking, !scroll.isZooming {
                    // First cancel any wild UIKit transformed-UITextView teleportation.
                    if abs(scroll.contentOffset.x - locked.x) > 0.5 ||
                       abs(scroll.contentOffset.y - locked.y) > 0.5 {
                        UIView.performWithoutAnimation {
                            scroll.setContentOffset(locked, animated: false)
                        }
                    }
                }

                // Always keep text box & caret unobstructed by the keyboard at the current viewport zoom.
                if let kbFrame {
                    self.lastKnownKeyboardScreenFrame = kbFrame
                }
                let kbHeight = kbFrame?.height ?? self.lastKnownKeyboardScreenFrame?.height ?? 0
                if kbHeight > 20 {
                    self.textBoxLastKeyboardHeight = kbHeight
                    self.smoothScrollTextBoxIntoView(
                        keyboardEndFrameInScreen: kbFrame ?? self.lastKnownKeyboardScreenFrame,
                        duration: duration
                    )
                }
            }
        }
    }

    /// Computes the minimal horizontal & vertical shift so the active text box (and/or active cursor
    /// at high zoom) is comfortably visible without being occluded by the keyboard or top chrome,
    /// adding temporary bottom scroll clearance if needed so even bottom-of-page boxes scroll cleanly.
    private func smoothScrollTextBoxIntoView(keyboardEndFrameInScreen: CGRect?, duration: TimeInterval) {
        guard let editor = inlineText, let win = window else { return }
        let editorRectInWin = editor.convert(editor.bounds, to: win)
        guard !editorRectInWin.isNull, !editorRectInWin.isEmpty else { return }

        let rawKB = keyboardEndFrameInScreen ?? lastKnownKeyboardScreenFrame
        let kbRectInWin: CGRect = {
            guard let raw = rawKB, raw.height > 20 else { return .zero }
            return win.convert(raw, from: nil)
        }()

        // Compute the visible focus band: prefer full text box (+18pt bottom drag handle clearance)
        // when it fits cleanly above the keyboard; if zoomed in / tall box, focus on active caret band!
        let caretRectInWin: CGRect = {
            let pos = editor.selectedTextRange?.end ?? editor.endOfDocument
            let raw = editor.caretRect(for: pos)
            guard !raw.isNull, !raw.isInfinite, raw.height > 0 else { return editorRectInWin }
            return editor.convert(raw, to: win)
        }()

        func computeShift(
            in viewportRect: CGRect,
            topSafeY: CGFloat,
            bottomSafeY: CGFloat,
            leftSafeX: CGFloat,
            rightSafeX: CGFloat
        ) -> CGPoint {
            let boxPad = CGRect(
                x: editorRectInWin.minX - 6,
                y: editorRectInWin.minY - 8,
                width: editorRectInWin.width + 12,
                height: editorRectInWin.height + 24
            )
            let availH = max(44, bottomSafeY - topSafeY)
            let focusBand: CGRect
            if boxPad.height <= availH {
                focusBand = boxPad
            } else {
                // High zoom or tall text box: guarantee the active caret & its immediate neighborhood stay visible.
                focusBand = CGRect(
                    x: min(caretRectInWin.minX - 18, editorRectInWin.minX),
                    y: max(boxPad.minY, caretRectInWin.minY - 22),
                    width: max(40, caretRectInWin.width + 36),
                    height: min(availH, max(44, caretRectInWin.height + 54))
                )
            }

            var deltaY: CGFloat = 0
            if focusBand.maxY > bottomSafeY {
                deltaY = focusBand.maxY - bottomSafeY
                let maxUp = max(0, focusBand.minY - topSafeY)
                if boxPad.height > availH {
                    // When tall/zoomed, don't clip the caret below the keyboard just to preserve box top above viewport!
                    deltaY = focusBand.maxY - bottomSafeY
                } else {
                    deltaY = min(deltaY, maxUp)
                }
            } else if focusBand.minY < topSafeY {
                deltaY = focusBand.minY - topSafeY
            }

            var deltaX: CGFloat = 0
            if focusBand.maxX > rightSafeX {
                let needed = focusBand.maxX - rightSafeX
                let headroom = max(0, focusBand.minX - leftSafeX)
                deltaX = focusBand.width > (rightSafeX - leftSafeX)
                    ? (caretRectInWin.midX - (leftSafeX + rightSafeX) * 0.5)
                    : min(needed, headroom)
            } else if focusBand.minX < leftSafeX {
                deltaX = focusBand.minX - leftSafeX
            }
            return CGPoint(x: deltaX, y: deltaY)
        }

        if isInfiniteWhiteboard {
            let viewportInWin = convert(bounds, to: win)
            let topSafeY = viewportInWin.minY + max(win.safeAreaInsets.top + 88, 118)
            let kbTopY = kbRectInWin.height > 20 ? kbRectInWin.minY : viewportInWin.maxY
            let bottomSafeY = min(viewportInWin.maxY, kbTopY) - 24
            let delta = computeShift(
                in: viewportInWin,
                topSafeY: topSafeY,
                bottomSafeY: bottomSafeY,
                leftSafeX: viewportInWin.minX + 20,
                rightSafeX: viewportInWin.maxX - 20
            )
            guard hypot(delta.x, delta.y) > 1.5 else { return }
            let startOffset = cameraOffset
            let targetOffset = CGPoint(x: startOffset.x - delta.x, y: startOffset.y - delta.y)
            whiteboardTextScrollTimer?.invalidate()
            let totalDuration = max(0.22, min(0.36, duration))
            let startTime = CACurrentMediaTime()
            whiteboardTextScrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
                guard let self, let activeEditor = self.inlineText else {
                    timer.invalidate()
                    return
                }
                let elapsed = CACurrentMediaTime() - startTime
                let rawT = min(1.0, max(0.0, elapsed / totalDuration))
                let eased = 1.0 - pow(1.0 - rawT, 3.0)
                let nextOffset = CGPoint(
                    x: startOffset.x + (targetOffset.x - startOffset.x) * CGFloat(eased),
                    y: startOffset.y + (targetOffset.y - startOffset.y) * CGFloat(eased)
                )
                self.cameraOffset = nextOffset
                self.positionText(activeEditor)
                if rawT >= 1.0 {
                    timer.invalidate()
                    self.whiteboardTextScrollTimer = nil
                }
            }
            return
        }

        guard let scroll = enclosingPDFScrollView(),
              !scroll.isDragging, !scroll.isTracking, !scroll.isZooming else { return }
        let scrollRectInWin = scroll.convert(scroll.bounds, to: win)
        guard scrollRectInWin.width > 1, scrollRectInWin.height > 1 else { return }

        let topSafeY = scrollRectInWin.minY + max(scroll.adjustedContentInset.top, win.safeAreaInsets.top + 96, 118)
        let kbTopY = kbRectInWin.height > 20 ? kbRectInWin.minY : scrollRectInWin.maxY
        let bottomSafeY = min(scrollRectInWin.maxY, kbTopY) - 24

        // Add temporary bottom contentInset while editing so bottom-of-page / last-page text boxes
        // can actually scroll upward above the keyboard instead of hitting maxY prematurely.
        let kbOverlap = max(0, scrollRectInWin.maxY - kbTopY)
        if kbOverlap > 20 {
            if savedTextScrollView !== scroll {
                if let oldScroll = savedTextScrollView, let oldInset = savedTextScrollBottomInset {
                    oldScroll.contentInset.bottom = oldInset
                }
                savedTextScrollView = scroll
                savedTextScrollBottomInset = scroll.contentInset.bottom
            }
            let baseBottom = savedTextScrollBottomInset ?? scroll.contentInset.bottom
            let neededBottom = baseBottom + (kbOverlap + 44) * (scroll.bounds.height / scrollRectInWin.height)
            if scroll.contentInset.bottom < neededBottom - 1 {
                scroll.contentInset.bottom = neededBottom
            }
        }

        let delta = computeShift(
            in: scrollRectInWin,
            topSafeY: topSafeY,
            bottomSafeY: bottomSafeY,
            leftSafeX: scrollRectInWin.minX + 16,
            rightSafeX: scrollRectInWin.maxX - 16
        )
        guard hypot(delta.x, delta.y) > 1.5 else { return }

        let baseOffset = textScrollLockedOffset ?? scroll.contentOffset
        let ratioX = scroll.bounds.width / scrollRectInWin.width
        let ratioY = scroll.bounds.height / scrollRectInWin.height
        let minX = -scroll.adjustedContentInset.left
        let maxX = max(minX, scroll.contentSize.width - scroll.bounds.width + scroll.adjustedContentInset.right)
        let minY = -scroll.adjustedContentInset.top
        let maxY = max(minY, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let targetOffset = CGPoint(
            x: min(maxX, max(minX, baseOffset.x + delta.x * ratioX)),
            y: min(maxY, max(minY, baseOffset.y + delta.y * ratioY))
        )
        guard hypot(targetOffset.x - baseOffset.x, targetOffset.y - baseOffset.y) > 1.0 else { return }

        textScrollLockedOffset = targetOffset
        textScrollLockToken &+= 1
        let animDuration = max(0.24, min(0.38, duration))
        UIView.animate(
            withDuration: animDuration,
            delay: 0,
            usingSpringWithDamping: 0.92,
            initialSpringVelocity: 0,
            options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
            scroll.contentOffset = targetOffset
        } completion: { [weak self] _ in
            guard let self, let activeEditor = self.inlineText else { return }
            self.positionText(activeEditor)
        }
    }

    private func removeTextKeyboardScrollGuard() {
        for observer in textKeyboardObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        textKeyboardObservers.removeAll()
        whiteboardTextScrollTimer?.invalidate()
        whiteboardTextScrollTimer = nil
        if let scroll = savedTextScrollView, let baseBottom = savedTextScrollBottomInset {
            scroll.contentInset.bottom = baseBottom
        }
        savedTextScrollView = nil
        savedTextScrollBottomInset = nil
        textScrollLockedOffset = nil
        textScrollLockToken &+= 1
        textBoxIsNewlyCreated = false
        textBoxLastKeyboardHeight = 0
        lastKnownKeyboardScreenFrame = nil
        pendingTextDismissTouch = nil
    }

    /// Hides ONLY the floating action bar during scroll/pan/zoom while keeping keyboard & drag handles active.
    private func repositionTextChromeDuringNavigation(_ editor: UITextView) {
        textScrollLockedOffset = nil
        textScrollLockToken &+= 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if isInfiniteWhiteboard {
            let ratio = scaleX / max(0.001, editorLayoutScale)
            let d = max(1, editorLayoutDensity)
            editor.layer.position = viewPoint(fromPage: textOrigin)
            editor.transform = CGAffineTransform(rotationAngle: textAngle).scaledBy(x: ratio / d, y: ratio / d)
        }
        let unit = 1 / max(0.05, zoomRenderScale)
        hideTextActionBar()
        for control in editorControls {
            let x = control.tag == 0 ? editor.bounds.width * 0.5 : (control.tag % 2 == 0 ? editor.bounds.width : 0)
            control.transform = CGAffineTransform(scaleX: unit, y: unit)
            let p = editor.convert(
                CGPoint(x: x, y: control.tag == 0 ? -18 * unit * max(1, editorLayoutDensity) : (control.tag >= 3 ? editor.bounds.height : 0)),
                to: self
            )
            control.center = p
            control.isHidden = textLocked
        }
    }

    private func positionText(_ editor: UITextView) {
        if isNavigatingWhiteboard {
            repositionTextChromeDuringNavigation(editor)
            return
        }
        editorLayoutScale = scaleX
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let density = max(1, zoomRenderScale)
        editorLayoutDensity = density
        guard let box = editor as? BoxEditor else { return }
        box.resize(to: scaleX * density)
        box.applyPaperInsets()
        let font = box.currentFont
        let width = max(1, textWidth * scaleX * density)
        let height = editor.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let ins = box.paper.contentInsets
        editor.layer.anchorPoint = .zero
        editor.layer.borderWidth = (textLocked ? 1.1 : 0.8) * density / zoomRenderScale
        editor.layer.borderColor = (textLocked ? UIColor.systemOrange : selectionTint).cgColor
        editor.bounds = CGRect(
            x: 0, y: 0, width: width,
            height: max(boxHeight * box.unitScale, font.lineHeight + 4 + (ins.top + ins.bottom) * box.unitScale, height)
        )
        editor.setNeedsDisplay()
        editor.layer.position = viewPoint(fromPage: textOrigin)
        editor.transform = CGAffineTransform(rotationAngle: textAngle).scaledBy(x: 1 / density, y: 1 / density)
        if editor.contentOffset != .zero { editor.setContentOffset(.zero, animated: false) }
        let unit = 1 / zoomRenderScale
        if let panel = textBackdrop {
            let shouldHide = isDraggingTextBox || textActionBarHidden
            panel.isHidden = shouldHide
            let winArea = window.map { convert($0.bounds, from: $0) }
            let w = min(420, max(220, ((winArea?.width ?? bounds.width) / unit) - 24))
            panel.bounds = CGRect(x: 0, y: 0, width: w, height: 44)
            panel.transform = CGAffineTransform(scaleX: unit, y: unit)
            let center = editor.convert(CGPoint(x: width / 2, y: 0), to: self)
            let y = center.y - 68 * unit
            let topLimit = (winArea?.minY ?? bounds.minY) + 90 * unit
            panel.center = CGPoint(
                x: center.x,
                y: y > topLimit ? y : editor.frame.maxY + 34 * unit
            )
            if let actions = textActions {
                if actions.superview !== panel.contentView {
                    actions.removeFromSuperview()
                    actions.translatesAutoresizingMaskIntoConstraints = false
                    panel.contentView.addSubview(actions)
                    NSLayoutConstraint.activate([
                        actions.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor, constant: 5),
                        actions.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor, constant: -5),
                        actions.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 3),
                        actions.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -3)
                    ])
                }
                actions.isHidden = false
                actions.isUserInteractionEnabled = true
                actions.alpha = 1
                for sub in actions.arrangedSubviews {
                    sub.isHidden = false
                    sub.alpha = 1
                }
                panel.layoutIfNeeded()
                actions.layoutIfNeeded()
            }
            if let pop = textPalettePopover {
                let showPop = textPaletteOpen && !shouldHide
                pop.isHidden = !showPop
                if showPop {
                    let fitted = pop.contentView.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
                    let popW: CGFloat = max(364, ceil(fitted.width))
                    let popH: CGFloat = max(168, ceil(fitted.height))
                    pop.bounds = CGRect(x: 0, y: 0, width: popW, height: popH)
                    pop.transform = CGAffineTransform(scaleX: unit, y: unit)
                    let minWinY = (winArea?.minY ?? bounds.minY) + 56 * unit
                    let maxWinY = (winArea?.maxY ?? bounds.maxY) - 24 * unit
                    let aboveCenterY = panel.frame.minY - 8 * unit - (popH * 0.5) * unit
                    let belowCenterY = panel.frame.maxY + 8 * unit + (popH * 0.5) * unit
                    let panelAboveBox = panel.center.y < editor.frame.midY
                    let popCenterY: CGFloat
                    if panelAboveBox {
                        // Prefer opening UPWARD away from text box center unless squeezed at top
                        let aboveFits = (aboveCenterY - (popH * 0.5) * unit >= minWinY)
                        popCenterY = aboveFits ? aboveCenterY : belowCenterY
                    } else {
                        // Bar is below text box -> prefer opening DOWNWARD away from text box center unless squeezed at bottom
                        let belowFits = (belowCenterY + (popH * 0.5) * unit <= maxWinY)
                        popCenterY = belowFits ? belowCenterY : aboveCenterY
                    }
                    var popCenterX = panel.center.x
                    if let winArea {
                        let halfW = (popW * 0.5) * unit
                        popCenterX = min(winArea.maxX - halfW - 10 * unit, max(winArea.minX + halfW + 10 * unit, popCenterX))
                    }
                    pop.center = CGPoint(x: popCenterX, y: popCenterY)
                    bringSubviewToFront(pop)
                }
            }
        }
        for control in editorControls {
            let x = control.tag == 0 ? width * 0.5 : (control.tag % 2 == 0 ? width : 0)
            if control.tag == 0 {
                control.bounds = CGRect(x: 0, y: 0, width: 38, height: 18)
                control.layer.cornerRadius = 9
            } else {
                control.bounds = CGRect(x: 0, y: 0, width: 28, height: 28)
                control.layer.cornerRadius = 14
            }
            control.transform = CGAffineTransform(scaleX: unit, y: unit)
            let p = editor.convert(
                CGPoint(x: x, y: control.tag == 0 ? -18 * unit * density : (control.tag >= 3 ? editor.bounds.height : 0)),
                to: self
            )
            control.center = p
            control.isHidden = textLocked
        }
    }

    func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
        if URL.scheme?.lowercased() == MarkableHyperlinkCodec.scheme,
           let target = MarkableHyperlinkCodec.decode(URL.absoluteString),
           let model = textModel {
            alignHaptic.selectionChanged()
            textView.resignFirstResponder()
            model.navigateToLinkTarget(target, fromPage: pageIndex)
            return false
        }
        return true
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard !textLocked else { return false }
        if let box = textView as? BoxEditor {
            if text == "\n" {
                return box.handleReturnKey(in: range)
            }
            if text.isEmpty && range.length == 1 {
                return box.handleBackspaceKey(in: range)
            }
        }
        return true
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        guard inlineText === textView else { return }
        textActionBarHidden = false
        positionText(textView)
        installTextBarDismissWatcher()
        syncTextFormattingBar()
    }

    func textViewDidChange(_ textView: UITextView) {
        preserveEnclosingScrollOffset(duration: 0.16) {
            positionText(textView)
        }
        if let kbFrame = lastKnownKeyboardScreenFrame, kbFrame.height > 20 {
            smoothScrollTextBoxIntoView(keyboardEndFrameInScreen: kbFrame, duration: 0.22)
        }
        syncTextFormattingBar()
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        (textView as? BoxEditor)?.sanitizeSelectionAndTypingAttributes()
        syncTextFormattingBar()
        if let kbFrame = lastKnownKeyboardScreenFrame, kbFrame.height > 20 {
            smoothScrollTextBoxIntoView(keyboardEndFrameInScreen: kbFrame, duration: 0.20)
        }
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        guard inlineText === textView, !isPresentingTextColorPicker else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        inlineText = nil
        if let model = textModel {
            let box = textView as? BoxEditor
            let base = model.settings.width(for: .text) * (box?.unitScale ?? 1)
            let runs = BoxRun.capture(textView.textStorage, base: base)
            let deleting = forceDeleteActiveText
            lastSavedTextID = model.saveText(
                deleting ? "" : textView.text,
                origin: textOrigin,
                width: textWidth,
                rotation: textAngle,
                runs: runs,
                paper: deleting ? nil : box?.paper,
                minimumHeight: boxHeight,
                locked: deleting ? false : textLocked,
                preserveEmpty: deleting ? false : forceKeepEmptyText
            )
            content = model.ink.content(for: pageIndex)
        }
        forceKeepEmptyText = false
        forceDeleteActiveText = false
        textLocked = false
        isDraggingTextBox = false
        textActionBarHidden = false
        textOpenTool = nil
        activeTextBoxMenuCount = 0
        suppressTextBarDismissUntil = 0
        removeTextBarDismissWatcher()
        removeTextKeyboardScrollGuard()
        if !isInfiniteWhiteboard { setCrossPageElevation(needsPersistentCrossPageElevation) }
        invalidateCache()
        onTextEditingStateChanged?()
        surface.layer.displayIfNeeded()
        textView.removeFromSuperview()
        editorControls.forEach { $0.removeFromSuperview() }
        editorControls.removeAll()
        textBackdrop?.removeFromSuperview()
        textBackdrop = nil
        textPalettePopover?.removeFromSuperview()
        textPalettePopover = nil
        textPaletteOpen = false
        textActions = nil
        textStyleButton = nil
        textPaperButton = nil
        textLockButton = nil
        textMoreButton = nil
        kbPresetButton = nil
        kbFontButton = nil
        kbSizeButton = nil
        kbColorButton = nil
        kbBoldButton = nil
        kbItalicButton = nil
        kbUnderlineButton = nil
        kbStrikeButton = nil
        kbCodeButton = nil
        kbChecklistButton = nil
        kbHighlightButton = nil
        kbAlignButton = nil
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil {
            gpuLaser?.clear()
            if let touch = activeTouch { touchesCancelled([touch], with: nil) }
            recordPencilEndIfNeeded()
            removeTextBarDismissWatcher()
            removeTextKeyboardScrollGuard()
            stopSelectionAutoScroll()
            inlineText?.resignFirstResponder()
        }
        super.willMove(toWindow: newWindow)
    }

    private func clearHoveredWholeErasePreview(redraw: Bool = true) {
        lastHoverEraseCheckPoint = nil
        let hadLocal = !hoveredWholeEraseStrokeIDs.isEmpty
            || !hoveredWholeEraseFillIDs.isEmpty
            || !hoveredWholeEraseTapeIDs.isEmpty
            || !hoveredWholeEraseMarkupIDs.isEmpty
        guard hadLocal else { return }
        let oldS = hoveredWholeEraseStrokeIDs.union(hoveredWholeEraseFillIDs)
        let oldT = hoveredWholeEraseTapeIDs
        let oldM = hoveredWholeEraseMarkupIDs
        hoveredWholeEraseStrokeIDs.removeAll()
        hoveredWholeEraseFillIDs.removeAll()
        hoveredWholeEraseTapeIDs.removeAll()
        hoveredWholeEraseMarkupIDs.removeAll()
        onHoverErasePreviewChanged?([], [], [])
        guard redraw else { return }
        requestHoverEraseRedraw(changedStrokes: oldS, changedTapes: oldT, changedMarkups: oldM)
    }

    private func updateHoveredWholeErasePreview(at viewPoint: CGPoint, settings: ToolSettings) {
        let now = CACurrentMediaTime()
        if let prev = lastHoverEraseCheckPoint,
           hypot(viewPoint.x - prev.x, viewPoint.y - prev.y) < 0.8,
           now - lastHoverEraseCheckTime < 0.008 {
            return
        }
        lastHoverEraseCheckPoint = viewPoint
        lastHoverEraseCheckTime = now

        let center = pagePoint(from: viewPoint)
        let radius = (settings.width(for: .eraser) / 2) * Double(pressureEraserScale)
        let hitBox = CGRect(origin: center, size: .zero).insetBy(dx: -radius - 4, dy: -radius - 4)

        var nextStrokes = Set<UUID>()
        var nextFillStrokes = Set<UUID>()
        if !content.strokes.isEmpty {
            if viewportIndex == nil { viewportIndex = EraseGrid(content.strokes) }
            let candidates = viewportIndex?.visible(in: hitBox) ?? content.strokes
            for stroke in candidates {
                guard isEditable(stroke.layerID),
                      InkGeometry.strokeBounds(stroke).intersects(hitBox) else { continue }
                if (!settings.eraserHighlighterOnly || stroke.tool == .highlighter),
                   BrushMath.strokeHit(stroke, center: center, radius: radius) {
                    nextStrokes.insert(stroke.id)
                } else if stroke.shapeFilled == true,
                          (!settings.eraserHighlighterOnly || stroke.effectiveFillTool == .highlighter),
                          StrokeRenderer.closedFillPath(for: stroke).contains(center, using: .evenOdd) {
                    nextFillStrokes.insert(stroke.id)
                }
            }
        }

        var nextTapes = Set<UUID>()
        if !settings.eraserHighlighterOnly && !content.tapes.isEmpty {
            for tape in content.tapes where isEditable(tape.layerID) {
                let reach = radius + tape.width / 2
                let pts = tape.points.map(\.cgPoint)
                guard InkGeometry.bounds(of: pts).insetBy(dx: -reach, dy: -reach).contains(center) else { continue }
                if (tape.isFilledShape == true && InkGeometry.pointInPolygon(center, polygon: pts))
                    || pts.contains(where: { hypot($0.x - center.x, $0.y - center.y) <= reach })
                    || zip(pts, pts.dropFirst()).contains(where: { BrushMath.distance(from: center, toSegment: $0, $1) <= reach }) {
                    nextTapes.insert(tape.id)
                }
            }
        }

        // Also hit-test cross-page overflow strokes & tapes so hovering on EITHER page dims both pages simultaneously!
        for slice in crossPageOverflow {
            let np = CGPoint(x: center.x - slice.offset.x, y: center.y - slice.offset.y)
            let npBox = CGRect(origin: np, size: .zero).insetBy(dx: -radius - 4, dy: -radius - 4)
            for stroke in slice.strokes {
                guard isEditable(stroke.layerID),
                      InkGeometry.strokeBounds(stroke).intersects(npBox) else { continue }
                if (!settings.eraserHighlighterOnly || stroke.tool == .highlighter),
                   BrushMath.strokeHit(stroke, center: np, radius: radius) {
                    nextStrokes.insert(stroke.id)
                } else if stroke.shapeFilled == true,
                          (!settings.eraserHighlighterOnly || stroke.effectiveFillTool == .highlighter),
                          StrokeRenderer.closedFillPath(for: stroke).contains(np, using: .evenOdd) {
                    nextFillStrokes.insert(stroke.id)
                }
            }
            if !settings.eraserHighlighterOnly {
                for tape in slice.tapes where isEditable(tape.layerID) {
                    let reach = radius + tape.width / 2
                    let pts = tape.points.map(\.cgPoint)
                    guard InkGeometry.bounds(of: pts).insetBy(dx: -reach, dy: -reach).contains(np) else { continue }
                    if (tape.isFilledShape == true && InkGeometry.pointInPolygon(np, polygon: pts))
                        || pts.contains(where: { hypot($0.x - np.x, $0.y - np.y) <= reach })
                        || zip(pts, pts.dropFirst()).contains(where: { BrushMath.distance(from: np, toSegment: $0, $1) <= reach }) {
                        nextTapes.insert(tape.id)
                    }
                }
            }
        }

        var nextMarkups = Set<UUID>()
        if !content.pdfMarkups.isEmpty {
            for markup in content.pdfMarkups where isEditable(markup.layerID) {
                if settings.eraserHighlighterOnly && !markup.hasHighlight { continue }
                if markup.rects.contains(where: { $0.insetBy(dx: -radius, dy: -radius).contains(center) }) {
                    nextMarkups.insert(markup.id)
                }
            }
        }

        guard nextStrokes != hoveredWholeEraseStrokeIDs
                || nextFillStrokes != hoveredWholeEraseFillIDs
                || nextTapes != hoveredWholeEraseTapeIDs
                || nextMarkups != hoveredWholeEraseMarkupIDs else { return }
        let changedS = hoveredWholeEraseStrokeIDs.symmetricDifference(nextStrokes).union(hoveredWholeEraseFillIDs.symmetricDifference(nextFillStrokes))
        let changedT = hoveredWholeEraseTapeIDs.symmetricDifference(nextTapes)
        let changedM = hoveredWholeEraseMarkupIDs.symmetricDifference(nextMarkups)
        hoveredWholeEraseStrokeIDs = nextStrokes
        hoveredWholeEraseFillIDs = nextFillStrokes
        hoveredWholeEraseTapeIDs = nextTapes
        hoveredWholeEraseMarkupIDs = nextMarkups
        onHoverErasePreviewChanged?(nextStrokes, nextFillStrokes, nextTapes)
        requestHoverEraseRedraw(changedStrokes: changedS, changedTapes: changedT, changedMarkups: changedM)
    }

    @objc private func trackHover(_ gesture: UIHoverGestureRecognizer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let settings = settingsProvider()
        let tool = settings.selectedTool
        guard activeTouch == nil, gesture.state == .began || gesture.state == .changed,
              !UserDefaults.standard.bool(forKey:"noHover"), tool != .hand,
              !(tool == .laserPointer && settings.laserMode == .trail),
              inlineText == nil else {
            clearHoveredWholeErasePreview()
            clearConnectorAnchorOverlay()
            if (gesture.state == .ended || gesture.state == .cancelled) && cursor.path != nil && cursor.opacity > 0.01 {
                let currentOp = cursor.presentation()?.opacity ?? cursor.opacity
                CATransaction.commit()
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = currentOp
                fade.toValue = Float(0.0)
                fade.duration = 0.16
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                cursor.add(fade, forKey: "hoverFadeOut")
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cursor.opacity = 0.0
                return
            }
            cursor.removeAnimation(forKey: "hoverFadeOut")
            cursor.opacity = 0.0
            cursor.path = nil
            cursor.setAffineTransform(.identity)
            return
        }
        cursor.removeAnimation(forKey: "hoverFadeOut")
        var proximityOpacity: Float = 1.0
        if #available(iOS 16.4, *) {
            let z = max(0.0, min(1.0, gesture.zOffset))
            let t = max(0.0, min(1.0, (0.96 - z) / 0.78))
            let smooth = t * t * (3.0 - 2.0 * t)
            proximityOpacity = Float(0.06 + 0.94 * smooth)
        }
        cursor.opacity = proximityOpacity
        let p = gesture.location(in: self)
        cursor.position = p
        if tool == .eraser && settings.eraserMode == .whole {
            updateHoveredWholeErasePreview(at: p, settings: settings)
        } else {
            clearHoveredWholeErasePreview()
        }
        if tool == .shape && settings.shapeKind.isConnectorTool {
            let pagePt = pagePoint(from: p)
            let targets = ObjectAnchorEngine.collectTargets(in: content, editableLayers: editableLayerIDSet, defaultLayerID: layers.first?.id)
            let snap = ObjectAnchorEngine.snapEndpoint(pagePt, in: targets, zoomScale: effectiveAlignZoomScale)
            updateConnectorAnchorOverlay(nearbyTargets: snap.nearbyTargets, activeSnap: snap.snapped)
        } else if activeShapeVertexIndex == nil {
            clearConnectorAnchorOverlay()
        }
        var width = settings.width(for: tool)
        let hex = settings.colorHex(for: tool)
        var alpha: CGFloat = 0.9
        var calHoverNib: Double = 45.0 * Double.pi / 180.0
        var calHoverTilt: Double = 0.0
        let variable = tool != .pencil && tool.isDrawingTool && settings.lineStyle(for: tool) == .variable
        if variable || tool == .calligraphyBrush {
            var altitude = CGFloat.pi / 2
            var azimuth: CGFloat = 0
            if #available(iOS 16.4, *), tool == .pencil || tool == .inkFeather || tool == .calligraphyBrush {
                altitude = gesture.altitudeAngle
                azimuth = gesture.azimuthAngle(in: self)
            }
            // No UUID, date, sample array or color parsing on position-only events.
            if hoverTip?.tool != tool { hoverTip = makeStroke(points: [], tool: tool, settings: settings) }
            guard var stroke = hoverTip else { return }
            stroke.baseWidth = width
            stroke.pressureSensitivity = settings.pressureSensitivity
            stroke.tiltShading = settings.tiltShading
            stroke.flowFlex = tool == .aeroPen ? settings.aeroFlex : settings.pressureSensitivity
            stroke.flowChisel = tool == .aeroPen ? settings.aeroChisel : (settings.followsPencil ? 0.28 : 0.12)
            if tool == .aeroPen { stroke.flowTaper = settings.aeroTaper }
            if tool == .calligraphyBrush {
                stroke.inkVersion = 10
                stroke.calibratedPressure = true
                stroke.nibAngleDegrees = 45.0
                stroke.flowFlex = settings.calligraphyFlex
                stroke.flowTaper = settings.calligraphyTaper
                stroke.flowChisel = settings.calligraphyChisel
                stroke.flowEntry = settings.calligraphyEntry
                let altD = Double(altitude)
                let baseAngle = 45.0 * Double.pi / 180.0
                let tiltBlend = (altD > 0.01 && altD < 1.34) ? BrushMath.smoothstep(1.34, 1.08, altD) : 0.0
                calHoverTilt = tiltBlend
                calHoverNib = baseAngle + atan2(sin(Double(azimuth) + 10.5 * Double.pi / 180.0 - baseAngle),
                                                cos(Double(azimuth) + 10.5 * Double.pi / 180.0 - baseAngle)) * tiltBlend
            }
            if tool == .inkFeather {
                stroke.flowFlex = settings.featherFlex
                stroke.flowTiltShade = settings.featherTiltShade
            }
            if tool == .fountainPen { stroke.inkVersion = 5 }
            let sample = InkPoint(x: 0, y: 0, pressure: (tool == .fountainPen || tool == .aeroPen) ? 0.08 : (tool == .calligraphyBrush ? 0.34 : 0.28),
                                  altitude: altitude, azimuth: azimuth, time: 0)
            width = tool == .fountainPen ? BrushMath.entryWidth(stroke,sample) : BrushMath.width(for: stroke, point: sample, direction: 0, velocity: 0)
            alpha = 1
            recentHover = (tool, CACurrentMediaTime(), p, width/max(0.01, stroke.baseWidth))
        }
        let r = tool == .laserPointer ? laserDiameter(settings)/2 : width / 2 * scaleX
        if tool == .tape {
            var hoverAngle: CGFloat = 0
            if #available(iOS 16.4, *) {
                hoverAngle = gesture.azimuthAngle(in: self)
            }
            if #available(iOS 17.5, *) {
                hoverAngle += gesture.rollAngle
            }
            cursor.setAffineTransform(CGAffineTransform(rotationAngle: -hoverAngle + .pi / 2))
        } else if tool == .calligraphyBrush {
            cursor.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(calHoverNib)))
        } else if tool == .pencil {
            if #available(iOS 16.4, *) {
                var az = gesture.azimuthAngle(in: self)
                if #available(iOS 17.5, *) {
                    az += gesture.rollAngle
                }
                let alt = Double(gesture.altitudeAngle)
                let tilt = BrushMath.clamp((Double.pi / 2.0 - alt) / (Double.pi / 2.0), 0.0, 1.0)
                let t = BrushMath.clamp((tilt - 0.03) / 0.65, 0.0, 1.0)
                let angleEffect = t * t * (3.0 - 2.0 * t)
                let rxScale = settings.tiltShading ? 0.85 : 0.48
                let ryScale = settings.tiltShading ? 0.42 : 0.24
                let ryFloor = settings.tiltShading ? 0.45 : 0.62
                let sx = CGFloat(1.0 + rxScale * angleEffect)
                let sy = CGFloat(max(ryFloor, 1.0 - ryScale * angleEffect))
                cursor.setAffineTransform(CGAffineTransform(rotationAngle: .pi / 2 - az).scaledBy(x: sx, y: sy))
            } else {
                cursor.setAffineTransform(.identity)
            }
        } else {
            cursor.setAffineTransform(.identity)
        }
        // Position-only hover events need no path allocation or raster change.
        let qChisel = tool == .calligraphyBrush ? (settings.calligraphyChisel * 50.0).rounded() / 50.0 : 0.0
        let qTilt = tool == .calligraphyBrush ? (calHoverTilt * 25.0).rounded() / 25.0 : 0.0
        let style = CursorStyle(tool: tool, hex: night ? NightPaper.hex(hex) : hex, radius: CGFloat(r),
                                zoom: zoomRenderScale, opacity: Double(settings.highlighterOpacity),
                                eraserMode: settings.eraserMode, night: night,
                                calChisel: qChisel, calTilt: qTilt)
        if cursor.path != nil, let old = cursorStyle, old == style { return }
        cursorStyle = style
        let color = UIColor(hex:night ? NightPaper.hex(hex) : hex)
        let box = CGRect(x: -r, y: -r, width: 2*r, height: 2*r)
        var path = UIBezierPath(ovalIn: box)
        cursor.lineDashPattern = nil
        cursor.lineWidth = 1 / zoomRenderScale
        cursor.strokeColor = UIColor.clear.cgColor
        cursor.fillColor = color.withAlphaComponent(alpha).cgColor
        switch tool {
        case .laserPointer:
            cursor.fillColor = UIColor.white.cgColor
            cursor.strokeColor = laserColor(settings).cgColor
            cursor.lineWidth = 0.66*r
            path = UIBezierPath(ovalIn:box.insetBy(dx:r*0.33,dy:r*0.33))
        case .eraser:
            if settings.eraserMode == .whole {
                // Whole-stroke eraser hover preview: pure blank circle (no outer outline), dark-mode inverted
                cursor.fillColor = (night ? UIColor.black : UIColor.white).cgColor
                cursor.strokeColor = UIColor.clear.cgColor
                cursor.lineWidth = 0
            } else {
                cursor.fillColor = UIColor.white.withAlphaComponent(0.45).cgColor
                cursor.strokeColor = UIColor.darkGray.cgColor
            }
        case .highlighter: cursor.fillColor = color.withAlphaComponent(settings.highlighterOpacity).cgColor
        case .lasso:
            let size = 1.0 / zoomRenderScale
            path = UIBezierPath(ovalIn: CGRect(x: -size/2, y: -size/2, width: size, height: size))
            cursor.fillColor = UIColor.systemBlue.cgColor
        case .tape:
            // Exact physical chisel-capsule nib preview (matches Freeform / Notability swept nib 1-to-1).
            let barH = max(8 / zoomRenderScale, 2 * r)
            let barW = max(2.6 / zoomRenderScale, barH * 0.20)
            let rect = CGRect(x: -barW * 0.5, y: -barH * 0.5, width: barW, height: barH)
            path = UIBezierPath(roundedRect: rect, cornerRadius: barW * 0.5)
            cursor.fillColor = color.withAlphaComponent(0.88).cgColor
            var th: CGFloat = 0, ts: CGFloat = 0, tb: CGFloat = 0, ta: CGFloat = 1
            let rimColor = color.getHue(&th, saturation: &ts, brightness: &tb, alpha: &ta)
                ? UIColor(hue: th, saturation: min(1, ts * 1.15), brightness: max(0.18, tb * 0.65), alpha: 0.65)
                : color.withAlphaComponent(0.65)
            cursor.strokeColor = rimColor.cgColor
            cursor.lineWidth = 0.9 / zoomRenderScale
        case .text: path = UIBezierPath(rect: CGRect(x: 0, y: -r, width: 1.5, height: 2*r))
        case .shape:
            path = UIBezierPath()
            path.move(to: CGPoint(x: -7, y: 0))
            path.addLine(to: CGPoint(x: 7, y: 0))
            path.move(to: CGPoint(x: 0, y: -7))
            path.addLine(to: CGPoint(x: 0, y: 7))
            cursor.strokeColor = color.cgColor
        case .pencil:
            cursor.fillColor = color.withAlphaComponent(0.25).cgColor
            path = UIBezierPath()
            var seed:UInt32 = 0x8F31B3
            func random() -> CGFloat {
                seed = seed &* 1664525 &+ 1013904223
                return CGFloat(seed >> 8) / 16777216
            }
            for i in 0..<42 {
                let angle = CGFloat(i)*2.399963 + random()*0.4
                let grain = r*(0.07+random()*0.12)
                let d = (r-grain)*sqrt((CGFloat(i)+random())/42)
                path.append(UIBezierPath(ovalIn:CGRect(x:d*cos(angle)-grain,y:d*sin(angle)-grain,width:2*grain,height:2*grain)))
            }
        case .calligraphyBrush:
            // Live calligraphic wolf-hair nib footprint: pointed almond ellipse matching real touchdown 1:1.
            let rx = max(1.6 / zoomRenderScale, r * 1.12)
            let flatRatio = CGFloat(BrushMath.calligraphyAspect(chisel: style.calChisel, tilt: style.calTilt))
            let ry = max(0.8 / zoomRenderScale, rx * 0.88 * flatRatio)
            let nibPath = UIBezierPath()
            nibPath.move(to: CGPoint(x: -rx, y: 0))
            nibPath.addCurve(to: CGPoint(x: rx, y: 0),
                             controlPoint1: CGPoint(x: -rx * 0.35, y: -ry * 1.25),
                             controlPoint2: CGPoint(x: rx * 0.65, y: -ry * 1.05))
            nibPath.addCurve(to: CGPoint(x: -rx, y: 0),
                             controlPoint1: CGPoint(x: rx * 0.65, y: ry * 1.05),
                             controlPoint2: CGPoint(x: -rx * 0.35, y: ry * 1.25))
            nibPath.close()
            path = nibPath
            cursor.fillColor = color.withAlphaComponent(0.76).cgColor
            cursor.strokeColor = (night ? UIColor.white : UIColor.black).withAlphaComponent(0.28).cgColor
            cursor.lineWidth = 0.85 / zoomRenderScale
        default: break
        }
        cursor.path = path.cgPath
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // iPadOS 18+ can deliver Pencil events closer to the display deadline.
    // Keep this scoped to active inking, never expensive viewport changes.
    private var pencilUpdates: AnyObject?
    private var lowLatencyBudget: CFTimeInterval = 0

    private func stopPencilUpdates() {
        if #available(iOS 18.0, *) {
            (pencilUpdates as? UIUpdateLink)?.isEnabled = false
        }
        lowLatencyBudget = 0
    }

    private func startPencilUpdates() {
        guard #available(iOS 18.0, *), let screen = window?.screen,
              !isNavigatingWhiteboard, let tool = lockedTool,
              (tool.isDrawingTool || tool == .laserPointer),
              (usesMetalWhiteboard || staticInkReady || cachedImage != nil || tool == .laserPointer) else { return }
        let link = (pencilUpdates as? UIUpdateLink) ?? UIUpdateLink(view:self)
        pencilUpdates = link
        let hz = Float(screen.maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum:min(60,hz),maximum:hz,preferred:hz)
        link.wantsLowLatencyEventDispatch = true
        link.wantsImmediatePresentation = true
        lowLatencyBudget = 0.35 / Double(hz)
        link.isEnabled = true
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { dismissPaste(); stopPencilUpdates(); pencilUpdates = nil }
        updateBackingScaleIfNeeded()
        if usesMetalWhiteboard {
            renderMetalWhiteboard()
        } else if !isInfiniteWhiteboard, window != nil {
            scheduleAsyncPDFInkRender()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let sizeChanged = bounds.size != lastLayoutBoundsSize
        if sizeChanged { lastLayoutBoundsSize = bounds.size }
        if SplitResizeCoordinator.shared.isResizing {
            if usesMetalWhiteboard {
                if metalBoard?.frame != bounds { metalBoard?.frame = bounds }
                if sizeChanged { renderMetalWhiteboard() }
            } else {
                if paperView?.frame != bounds { paperView?.frame = bounds }
            }
            return
        }
        updateSeamHairlineLayer()
        if paperView?.frame != bounds { paperView?.frame = bounds }
        updateCenterButton()
        updateBackingScaleIfNeeded()
        if usesMetalWhiteboard {
            if metalBoard?.frame != bounds { metalBoard?.frame = bounds }
            if sizeChanged { renderMetalWhiteboard() }
            return
        }
        if sizeChanged && bounds.size != cachedBoundsSize {
            invalidateCache()
        }
    }

    func setZoomRenderScale(_ scale: CGFloat) {
        let next = max(0.01, scale)
        if abs(next - zoomRenderScale) > 0.001 {
            outline.removeAnimation(forKey: "march")
            zoomRenderScale = next
            updateSeamHairlineLayer()
        }
        refreshViewport()
    }

    private func computeTargetBackingScale() -> CGFloat { surface.contentScaleFactor }

    private func updateBackingScaleIfNeeded() { refreshViewport() }

    static func scrollDrag(_ speed: CGFloat) -> CGFloat {
        11 - 7.5 * BrushMath.smoothstep(120,2400,speed)
    }

    static func renderWindow(page: CGRect, visible: CGRect, magnification: CGFloat) -> CGRect {
        // Keep the entire sheet pre-rendered for normal and moderately zoomed pages
        // so fast flick scrolling never reveals uncached blank bands.
        if page.width * magnification <= 1650 && page.height * magnification <= 2050 { return page }
        let mag = max(0.01, magnification)
        let margin = max(520 / mag, max(visible.width, visible.height) * 0.85)
        let padded = visible.insetBy(dx: -margin, dy: -margin)
        return page.intersection(padded)
    }

    private var directViewportDraw = false
    private var pinchReuseCount = 0
    private var viewportRebuildCount = 0
    func refreshViewport(duringPinch: Bool = false) {
        guard !bounds.isEmpty else { return }
        let retina = window?.screen.scale ?? UIScreen.main.scale
        var area = bounds
        var factor: CGFloat = 1
        if !isInfiniteWhiteboard, let window {
            let unit = convert(CGRect(x: 0,y: 0,width: 1,height: 1), to: window)
            factor = max(0.01,unit.width,unit.height)
            let visible = convert(window.bounds,from: window).intersection(bounds)
            guard !visible.isEmpty else { return }
            // The scroll view already scales the existing ink backing. Only
            // expand when the gesture reveals uncached paper.
            if duringPinch, surface.layer.contents != nil, surface.bounds.contains(visible) {
                zoomRenderScale = factor
                pinchReuseCount += 1
                if let editor = inlineText { repositionTextChromeDuringNavigation(editor) }
                return
            }
            let required = visible.insetBy(dx: -10/factor,dy: -10/factor).intersection(bounds)
            let canReuse = surface.bounds.contains(required) && bounds.contains(surface.bounds)
                && abs(surface.contentScaleFactor - retina*factor) < 0.001
            area = canReuse ? surface.bounds : Self.renderWindow(page: bounds,visible: visible,magnification: factor)
            // Shed padding, never resolution.
            let limit = 4096 / (retina * factor)
            if max(area.width,area.height) > limit {
                area = visible.insetBy(dx:-max(0,(limit-visible.width)/2),dy:-max(0,(limit-visible.height)/2)).intersection(bounds)
            }
            zoomRenderScale = factor
            if let editor = inlineText {
                if duringPinch {
                    repositionTextChromeDuringNavigation(editor)
                } else {
                    positionText(editor)
                }
            }
        }
        let target = retina*factor
        let staticNeedsScale = !isInfiniteWhiteboard && staticInkReady && abs(staticInkLayer.contentsScale - target) > 0.05
        guard surface.bounds != area || abs(surface.contentScaleFactor-target) > 0.001 || staticNeedsScale else { return }
        viewportRebuildCount += 1
        directViewportDraw = duringPinch && !isInfiniteWhiteboard
        UIView.performWithoutAnimation {
            surface.bounds = area
            surface.center = CGPoint(x: area.midX,y: area.midY)
            surface.contentScaleFactor = target
        }
        if let gpu = gpuInk, gpu.hasQueuedOrActiveStrokes {
            let gpuArea = usesMetalWhiteboard ? bounds : (area.isEmpty ? bounds : area)
            let gpuDensity = usesMetalWhiteboard ? (window?.screen.scale ?? UIScreen.main.scale) : target
            gpu.updateViewport(area: gpuArea, density: gpuDensity, origin: CGPoint(x: offsetX, y: offsetY), sx: scaleX, sy: scaleY)
        }
        if let editor = inlineText { positionText(editor) }
        invalidateCache()
    }

    func refresh() {
        invalidateCache()
    }

    func installCrossPageDragHandoff(contents: Any, frame: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setCrossPageElevation(true)
        dragLayer.removeAllAnimations()
        dragLayer.setAffineTransform(.identity)
        dragLayer.contents = contents
        dragLayer.frame = frame
        dragLayer.isHidden = false
        selectionCommitState = .awaitingCurrentRender
        CATransaction.commit()
    }

    func adoptExternalSelection(_ moved: LassoSelection, polygon: [CGPoint]? = nil, rectangular: Bool? = nil) {
        forceClearShapePreviewLayer()
        textModel?.selectionCanvas = self
        selection = moved
        if let rectangular { rectangleOutline = rectangular }
        if let corners = rotatableSelectionCorners(moved) {
            lassoPolygon = corners
        } else if let polygon, polygon.count >= 3 {
            lassoPolygon = polygon
        } else {
            lassoPolygon = controls(moved.bounds)
        }
        isDrawingLasso = false
        isMovingSelection = false
        isPendingOutsideLasso = false
        moveOffset = .zero
        updateOutline()
        // Reuse the handed-off dragLayer CGImage immediately so a second drag on this page starts in <0.1ms!
        if !moved.isEmpty, let cg = dragLayer.contents, CFGetTypeID(cg as CFTypeRef) == CGImage.typeID {
            let area = moved.bounds.insetBy(dx: -18, dy: -18)
            if area.width > 1, area.height > 1 {
                let snapScale = selectionDragScale(for: area)
                let scaleKey = Int((snapScale * 100).rounded())
                let effective = effectiveSelection(for: moved)
                cachedDragSnapshot = CachedDragSnapshot(
                    strokeIDs: effective.strokeIDs,
                    textIDs: effective.textIDs,
                    imageIDs: effective.imageIDs,
                    tapeIDs: effective.tapeIDs,
                    night: night,
                    layers: layers,
                    scaleKey: scaleKey,
                    areaSize: area.size,
                    image: cg as! CGImage
                )
            }
        }
        var prewarmSel = effectiveSelection(for: moved)
        prewarmSel.bounds = moved.bounds
        prewarmSelectionDragCaches(for: prewarmSel)
    }

    func adoptCrossPageLasso(_ polygon: [CGPoint], rectangular: Bool) {
        rectangleOutline = rectangular
        lassoPolygon = polygon
        isDrawingLasso = false
        isMovingSelection = false
        isPendingOutsideLasso = false
        finishLasso(allowCrossPageForward: false)
        updateOutline()
    }

    func clearSelection(notify:Bool = true) {
        stopSelectionAutoScroll()
        invalidateSelectionDragCaches()
        forceClearShapePreviewLayer()
        guard selection != nil || !lassoPolygon.isEmpty || dragLayer.contents != nil else { return }
        selectionCommitState = .none
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            selection = nil
            isShapeVertexEditMode = false
            dragLayerBasePageArea = .null
            lassoPolygon = []
            orientedSelectionCorners = nil
            selectionCumulativeAngle = 0
            dragLayer.removeAllAnimations()
            dragLayer.isHidden = true
            dragLayer.contents = nil
            dragLayer.frame = .zero
            selectionFrame.path = nil
            knobs.path = nil
            outline.path = nil
            outline.removeAllAnimations()
            rotationIcon.isHidden = true
            for part in [outline, selectionFrame, knobs, rotationIcon, dragLayer] as [CALayer] {
                part.removeAllAnimations()
                part.setAffineTransform(.identity)
            }
            updateOutline()
            setCrossPageElevation(needsPersistentCrossPageElevation)
            if cacheExcludingSelection {
                cacheExcludingSelection = false
                invalidateCache()
            }
            CATransaction.commit()
        }
        onSelectionDragActiveChanged?(false)
        if notify { onSelectionChanged?(nil) }
    }

    /// Captures the currently rendered `staticInkLayer` as the excluded drag backdrop right before
    /// a freshly inserted object is appended to `content`, avoiding a redundant full-page prewarm render
    /// and allowing drag #1 to start on frame 1 with zero wait.
    @discardableResult
    func captureStaticBackdropIfReady(forFreshSelection sel: LassoSelection) -> Bool {
        guard !isInfiniteWhiteboard, !sel.isEmpty, window != nil,
              staticInkReady, !isErasing, replayFrame == nil, !directViewportDraw,
              pendingInk.isEmpty, gpuInk?.hasQueuedOrActiveStrokes != true,
              let rawContents = staticInkLayer.contents,
              CFGetTypeID(rawContents as CFTypeRef) == CGImage.typeID else {
            return false
        }
        let cgImg = rawContents as! CGImage
        let area = surface.bounds
        let scale = surface.contentScaleFactor
        guard !area.isEmpty, scale > 0.1,
              abs(staticInkLayer.frame.origin.x - area.origin.x) < 0.5,
              abs(staticInkLayer.frame.origin.y - area.origin.y) < 0.5,
              abs(staticInkLayer.frame.width - area.width) < 0.5,
              abs(staticInkLayer.frame.height - area.height) < 0.5,
              abs(staticInkLayer.contentsScale - scale) < 0.02 else {
            return false
        }
        if sel.imageIDs.contains(where: { id in content.images.contains(where: { $0.id == id }) })
            || sel.strokeIDs.contains(where: { id in content.strokes.contains(where: { $0.id == id }) })
            || sel.textIDs.contains(where: { id in content.texts.contains(where: { $0.id == id }) })
            || sel.tapeIDs.contains(where: { id in content.tapes.contains(where: { $0.id == id }) }) {
            return false
        }
        cachedExcludedBackdrop = CachedExcludedBackdrop(
            strokeIDs: sel.strokeIDs,
            textIDs: sel.textIDs,
            imageIDs: sel.imageIDs,
            tapeIDs: sel.tapeIDs,
            night: night,
            layers: layers,
            paperStyle: paperStyle,
            area: area,
            scale: scale,
            image: cgImg
        )
        keepExcludedBackdropOnNextContentSet = true
        return true
    }

    func adoptSelection(
        _ newSelection: LassoSelection?,
        enterShapeVertexEdit: Bool = true,
        preserveExcludedBackdrop: Bool = false,
        presentFreshPreview: Bool = false,
        skipInvalidate: Bool = false
    ) {
        selectionCommitState = .none
        forceClearShapePreviewLayer()
        invalidateSelectionDragCaches(keepExcludedBackdrop: preserveExcludedBackdrop)
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            selection = newSelection
            dragLayerBasePageArea = .null
            if let newSelection, enterShapeVertexEdit,
               newSelection.strokeIDs.count == 1,
               newSelection.textIDs.isEmpty, newSelection.imageIDs.isEmpty, newSelection.tapeIDs.isEmpty,
               let sid = newSelection.strokeIDs.first,
               let st = content.strokes.first(where: { $0.id == sid }) ?? textModel?.ink.content(for: pageIndex).strokes.first(where: { $0.id == sid }),
               (st.tool == .shape || st.shapeKind != nil), st.points.count >= 2 {
                isShapeVertexEditMode = true
            } else {
                isShapeVertexEditMode = false
            }
            dragLayer.removeAllAnimations()
            dragLayer.isHidden = true
            dragLayer.contents = nil
            for part in [outline, selectionFrame, knobs, rotationIcon, dragLayer] as [CALayer] {
                part.setAffineTransform(.identity)
            }
            if let newSelection {
                textModel?.selectionCanvas = self
                rectangleOutline = true
                let exact = rotatableSelectionCorners(newSelection) ?? controls(newSelection.bounds)
                lassoPolygon = exact
                orientedSelectionCorners = exact.count >= 4 ? Array(exact.prefix(4)) : controls(newSelection.bounds)
                if exact.count >= 2 {
                    selectionCumulativeAngle = atan2(exact[1].y - exact[0].y, exact[1].x - exact[0].x)
                } else {
                    selectionCumulativeAngle = 0
                }
                if presentFreshPreview, !isInfiniteWhiteboard, pdfAsyncRenderInFlight {
                    let area = newSelection.bounds.insetBy(dx: -18, dy: -18)
                    if area.width > 1, area.height > 1 {
                        let snapScale = selectionDragScale(for: area)
                        let scaleKey = Int((snapScale * 100).rounded())
                        let format = UIGraphicsImageRendererFormat()
                        format.scale = snapScale
                        format.preferredRange = .standard
                        let preview = UIGraphicsImageRenderer(size: area.size, format: format).image { renderer in
                            renderer.cgContext.translateBy(x: -area.minX, y: -area.minY)
                            drawSelectionContent(newSelection, context: renderer.cgContext, cullRect: area)
                        }
                        if let cg = preview.cgImage {
                            cachedDragSnapshot = CachedDragSnapshot(
                                strokeIDs: newSelection.strokeIDs,
                                textIDs: newSelection.textIDs,
                                imageIDs: newSelection.imageIDs,
                                tapeIDs: newSelection.tapeIDs,
                                night: night,
                                layers: layers,
                                scaleKey: scaleKey,
                                areaSize: area.size,
                                image: cg
                            )
                            dragLayerBasePageArea = area
                            dragLayer.frame = viewRect(fromPage: area)
                            dragLayer.contents = cg
                            dragLayer.magnificationFilter = .trilinear
                            dragLayer.minificationFilter = .trilinear
                            dragLayer.isHidden = false
                            selectionCommitState = .awaitingRender(pdfRenderGeneration)
                        }
                    }
                }
            } else {
                lassoPolygon = []
                orientedSelectionCorners = nil
                selectionCumulativeAngle = 0
            }
            updateOutline()
            if !skipInvalidate {
                invalidateCache()
            }
            CATransaction.commit()
        }
        if let newSelection, !newSelection.isEmpty {
            prewarmSelectionDragCaches(for: newSelection)
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // Never let canvas tap/hold gestures intercept touches on floating text box bar or handles.
        if inlineText != nil {
            let loc = gestureRecognizer.location(in: self)
            if let panel = textBackdrop, !panel.isHidden, panel.frame.insetBy(dx: -4, dy: -4).contains(loc) { return false }
            if editorControls.contains(where: { !$0.isHidden && $0.frame.insetBy(dx: -6, dy: -6).contains(loc) }) { return false }
        }
        // A tap on Paste must be delivered only to the button. Its action
        // replaces the selection before the enclosing canvas tap could run.
        if gestureRecognizer is UITapGestureRecognizer, let button = pasteButton,
           button.frame.contains(gestureRecognizer.location(in: self)) { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    private func handlePDFLinkTap(at pagePt: CGPoint, model: EditorViewModel) -> Bool {
        guard !isInfiniteWhiteboard, let pdfPage, let pdfPt = pdfCoord(fromPage: pagePt) else { return false }
        for ann in pdfPage.annotations.reversed() {
            let isLink = (ann.type == "Link")
                || (ann.action is PDFActionGoTo)
                || (ann.action is PDFActionURL)
                || (ann.action is PDFActionNamed)
                || (ann.destination != nil)
                || (ann.url != nil)
            guard isLink, ann.bounds.insetBy(dx: -3, dy: -3).contains(pdfPt) else { continue }
            if let dest = (ann.action as? PDFActionGoTo)?.destination ?? ann.destination,
               let targetPage = dest.page,
               let doc = pdfPage.document ?? model.document {
                let targetIdx = doc.index(for: targetPage)
                if targetIdx != NSNotFound, targetIdx >= 0, targetIdx < doc.pageCount {
                    alignHaptic.selectionChanged()
                    model.navigateToLinkTarget(.page(targetIdx), fromPage: pageIndex)
                    return true
                }
            }
            if let named = ann.action as? PDFActionNamed, let doc = pdfPage.document ?? model.document {
                var targetIdx: Int? = nil
                switch named.name {
                case .nextPage: targetIdx = min(doc.pageCount - 1, pageIndex + 1)
                case .previousPage: targetIdx = max(0, pageIndex - 1)
                case .firstPage: targetIdx = 0
                case .lastPage: targetIdx = max(0, doc.pageCount - 1)
                default: break
                }
                if let targetIdx {
                    alignHaptic.selectionChanged()
                    model.navigateToLinkTarget(.page(targetIdx), fromPage: pageIndex)
                    return true
                }
            }
            if let url = (ann.action as? PDFActionURL)?.url ?? ann.url {
                alignHaptic.selectionChanged()
                if let target = MarkableHyperlinkCodec.decode(url.absoluteString) {
                    model.navigateToLinkTarget(target, fromPage: pageIndex)
                } else {
                    UIApplication.shared.open(url)
                }
                return true
            }
        }
        return false
    }

    private func handleCustomLinkTap(at pagePt: CGPoint, model: EditorViewModel) -> Bool {
        // 1. Standalone / lasso-wrapped custom link annotations
        for link in content.links.reversed() {
            guard layers.first(where: { $0.id == link.layerID })?.visible != false else { continue }
            if link.rect.insetBy(dx: -6, dy: -6).contains(pagePt) {
                alignHaptic.selectionChanged()
                model.navigateToLinkTarget(link.target, fromPage: pageIndex)
                return true
            }
        }
        // 2. Embedded internal/external links inside non-editing TextAnnotations
        for txt in content.texts.reversed() {
            guard layers.first(where: { $0.id == txt.layerID })?.visible != false else { continue }
            guard let runs = txt.runs, runs.contains(where: { $0.link?.isEmpty == false }) else { continue }
            let rect = StrokeRenderer.actualTextRect(txt)
            guard rect.insetBy(dx: -4, dy: -4).contains(pagePt) else { continue }
            if let firstLink = runs.compactMap(\.link).first(where: { !$0.isEmpty }),
               let target = MarkableHyperlinkCodec.decode(firstLink) {
                alignHaptic.selectionChanged()
                model.navigateToLinkTarget(target, fromPage: pageIndex)
                return true
            }
        }
        return false
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard inlineText == nil, let model = textModel else { return }
        resolveTap(at: gesture.location(in: self), pencil: gesture === readingTap, model: model)
    }

    private func resolveTap(at anchor: CGPoint, pencil: Bool, model: EditorViewModel) {
        if let centerButton, !centerButton.isHidden, centerButton.frame.contains(anchor) { return }
        let point = pagePoint(from: anchor)
        // Notability Tap-to-Listen: tapping any stroke written during a recording jumps audio directly to that second!
        if let audio = replayAudio, audio.tapToListenEnabled,
           (replayFrame != nil || audio.playingURL != nil || (settingsProvider().selectedTool == .hand && !audio.recordings.isEmpty)) {
            let tolerance = Double(10 / max(0.01, scaleX * zoomRenderScale))
            for stroke in content.strokes.reversed() {
                guard let first = stroke.points.first,
                      layers.first(where: { $0.id == stroke.layerID })?.visible != false else { continue }
                let strokeDate = stroke.writtenAt ?? stroke.createdAt
                let hitRadius = stroke.baseWidth * 0.5 + tolerance
                let hit = Double(hypot(point.x - first.cgPoint.x, point.y - first.cgPoint.y)) <= hitRadius ||
                    zip(stroke.points, stroke.points.dropFirst()).contains { pair in
                        BrushMath.distance(from: point, toSegment: pair.0.cgPoint, pair.1.cgPoint) <= hitRadius
                    }
                if hit, audio.seekToStrokeTimestamp(strokeDate) {
                    alignHaptic.selectionChanged()
                    return
                }
            }
        }
        if let button = pasteButton {
            if !button.frame.contains(anchor) { dismissPaste() }
            return
        }
        if hitTestsActiveSelection(point) {
            model.revealSelectionToolbar()
            return
        }
        if (!pencil || settingsProvider().selectedTool == .lasso),
           let hit = tapeHit(at: point),
           isEditable(hit.tape.layerID) {
            if model.selection != nil || selection != nil {
                model.clearSelection()
            }
            toggleTapeDebounced(hit.tape.id, onPage: hit.page)
            return
        }
        if let text = content.texts.last(where: {
            isEditable($0.layerID) && StrokeRenderer.actualTextRect($0).insetBy(dx: -8, dy: -6).contains(point)
        }) {
            if text.locked != true, text.groupID == nil,
               !(pencil && settingsProvider().selectedTool == .lasso),
               let checkLoc = BoxTextDecorationDrawer.hitTestCheckbox(
                   at: point,
                   in: text,
                   hitSlop: max(8.0, 10.0 / max(scaleX * zoomRenderScale, 0.35))
               ) {
                if model.toggleTextCheckbox(page: pageIndex, textID: text.id, checkboxLocation: checkLoc) {
                    model.clearSelection()
                    content = model.ink.content(for: pageIndex)
                    invalidateCache()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    return
                }
            }
            if text.groupID != nil || (pencil && settingsProvider().selectedTool == .lasso) {
                model.selectionCanvas = self
                model.selectObjects(in: content, page: pageIndex, id: text.id, group: text.groupID)
                model.revealSelectionToolbar()
            } else {
                model.clearSelection()
                if !UserDefaults.standard.bool(forKey:"box.noTap") { beginText(at: point) }
            }
            return
        }
        if let image = content.images.last(where: {
            guard isEditable($0.layerID) else { return false }
            let local = CGPoint(x: point.x - $0.x, y: point.y - $0.y)
                .applying(CGAffineTransform(rotationAngle: -($0.rotation ?? 0)))
            return CGRect(x: 0, y: 0, width: $0.width, height: $0.height).contains(local)
        }) {
            model.selectionCanvas = self
            model.selectObjects(in: content, page: pageIndex, id: image.id, group: image.groupID)
            return
        }
        // Tap any shape (with finger or non-brush Apple Pencil) to enter Notability-style vertex editing!
        let shapeHitRadius = max(12.0 / Double(max(scaleX, 0.2)), 10.0)
        if let shape = content.strokes.last(where: {
            guard isEditable($0.layerID), ($0.tool == .shape || $0.shapeKind != nil) else { return false }
            return BrushMath.strokeHit($0, center: point, radius: shapeHitRadius)
        }) {
            model.selectionCanvas = self
            model.selectObjects(in: content, page: pageIndex, id: shape.id, group: shape.groupID)
            return
        }
        // Tap inside any color-filled region (single closed shape/loop or multi-stroke fill):
        // selects both the fill region AND its outer contour stroke(s).
        if let fillHit = filledRegionHit(at: point, in: content) {
            model.selectionCanvas = self
            if fillHit.strokeIDs.count > 1 {
                model.selectStrokes(ids: fillHit.strokeIDs, in: content, page: pageIndex)
            } else {
                model.selectObjects(in: content, page: pageIndex, id: fillHit.stroke.id, group: fillHit.stroke.groupID)
            }
            return
        }
        // Also allow tapping the protruding portion of a cross-page image, text box, or shape rendered on this page!
        for slice in crossPageOverflow {
            let np = CGPoint(x: point.x - slice.offset.x, y: point.y - slice.offset.y)
            let neighborContent = model.ink.content(for: slice.sourcePage)
            if let text = slice.texts.last(where: {
                isEditable($0.layerID) && StrokeRenderer.actualTextRect($0).insetBy(dx: -8, dy: -6).contains(np)
            }) {
                if text.locked != true, text.groupID == nil,
                   !(pencil && settingsProvider().selectedTool == .lasso),
                   let checkLoc = BoxTextDecorationDrawer.hitTestCheckbox(
                       at: np,
                       in: text,
                       hitSlop: max(8.0, 10.0 / max(scaleX * zoomRenderScale, 0.35))
                   ) {
                    if model.toggleTextCheckbox(page: slice.sourcePage, textID: text.id, checkboxLocation: checkLoc) {
                        model.clearSelection()
                        invalidateCache()
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        return
                    }
                }
                if text.groupID != nil || (pencil && settingsProvider().selectedTool == .lasso) {
                    model.selectObjects(in: neighborContent, page: slice.sourcePage, id: text.id, group: text.groupID)
                    model.revealSelectionToolbar()
                } else {
                    model.clearSelection()
                    if !UserDefaults.standard.bool(forKey: "box.noTap") {
                        onCrossPageTextTap?(slice.sourcePage, np, text.id)
                    }
                }
                return
            }
            if let image = slice.images.last(where: {
                guard isEditable($0.layerID) else { return false }
                let local = CGPoint(x: np.x - $0.x, y: np.y - $0.y)
                    .applying(CGAffineTransform(rotationAngle: -($0.rotation ?? 0)))
                return CGRect(x: 0, y: 0, width: $0.width, height: $0.height).contains(local)
            }) {
                model.selectObjects(in: neighborContent, page: slice.sourcePage, id: image.id, group: image.groupID)
                return
            }
            if let shape = slice.strokes.last(where: {
                guard isEditable($0.layerID), ($0.tool == .shape || $0.shapeKind != nil) else { return false }
                return BrushMath.strokeHit($0, center: np, radius: shapeHitRadius)
            }) {
                model.selectObjects(in: neighborContent, page: slice.sourcePage, id: shape.id, group: shape.groupID)
                return
            }
            if let fillHit = filledRegionHit(at: np, in: neighborContent) {
                if fillHit.strokeIDs.count > 1 {
                    model.selectStrokes(ids: fillHit.strokeIDs, in: neighborContent, page: slice.sourcePage)
                } else {
                    model.selectObjects(in: neighborContent, page: slice.sourcePage, id: fillHit.stroke.id, group: fillHit.stroke.groupID)
                }
                return
            }
        }
        if model.selection != nil || selection != nil {
            model.clearSelection()
            return
        }
        // Single tap (finger in any tool, or Apple Pencil in Text tool) on an existing native PDF text markup -> evoke color/style/delete bar!
        if (!pencil || settingsProvider().selectedTool == .text), let hitMarkup = content.pdfMarkups.last(where: { m in
            isEditable(m.layerID) && m.rects.contains(where: { $0.insetBy(dx: -3, dy: -3).contains(point) })
        }) {
            clearPDFSelectionOverlay()
            model.activePDFTextSelection = nil
            let tappedRect = hitMarkup.rects.first(where: { $0.insetBy(dx: -3, dy: -3).contains(point) }) ?? hitMarkup.unionBounds
            let tapAnchorRect = CGRect(x: point.x, y: tappedRect.minY, width: 0, height: tappedRect.height)
            model.selectedPDFMarkup = SelectedPDFMarkupState(
                pageIndex: pageIndex,
                markupID: hitMarkup.id,
                screenBounds: globalScreenRect(forPageRect: tapAnchorRect)
            )
            return
        }
        if model.selectedPDFMarkup != nil {
            model.selectedPDFMarkup = nil
            return
        }
        if !pdfSelectedLineRects.isEmpty || model.activePDFTextSelection != nil {
            clearPDFSelectionOverlay()
            model.activePDFTextSelection = nil
            return
        }
        // Handle custom page/cross-note/web links & native PDF hyperlinks on finger tap or Hand-tool Pencil tap.
        if (!pencil || settingsProvider().selectedTool == .hand) {
            if handleCustomLinkTap(at: point, model: model) {
                return
            }
            if handlePDFLinkTap(at: point, model: model) {
                return
            }
        }
        guard CACurrentMediaTime() - dismissedTextAt > 0.32 else { return }
        if settingsProvider().selectedTool == .text {
            // Both Finger and Apple Pencil tap on native PDF text in Text tool -> select PDF text & show teal grab handles + action bar!
            if let word = pdfWordAt(point) {
                pdfSelAnchorStart = word.startPt
                pdfSelAnchorEnd = word.endPt
                pdfSelectedString = word.text
                pdfSelectedLineRects = word.rects
                updatePDFSelectionOverlay()
                publishPDFTextSelection()
                return
            }
            if !UserDefaults.standard.bool(forKey:"box.noTap") { beginText(at: point) }
            return
        }
        guard !pencil || settingsProvider().selectedTool == .lasso else { return }
        if suppressNextPasteTap {
            suppressNextPasteTap = false
            if CACurrentMediaTime() < suppressPasteUntil { return }
        }
        let hasInk = UIPasteboard.general.contains(pasteboardTypes: ["com.lou.inkpage.selection"])
        guard hasInk || UIPasteboard.general.hasImages || UIPasteboard.general.hasStrings else { return }
        let button = UIButton(type: .system)
        var config: UIButton.Configuration
        if #available(iOS 26.0, *) { config = .glass() }
        else { config = .gray() }
        config.title = "粘贴"
        config.cornerStyle = .capsule
        config.baseForegroundColor = .label
        button.configuration = config
        button.bounds = CGRect(x: 0, y: 0, width: 86, height: 44)
        button.transform = CGAffineTransform(scaleX: 1/zoomRenderScale, y: 1/zoomRenderScale)
        let visible = window.map { convert($0.bounds, from: $0).intersection(bounds) } ?? bounds
        let x = min(visible.maxX-46/zoomRenderScale, max(visible.minX+46/zoomRenderScale, anchor.x))
        let y = anchor.y - 60/zoomRenderScale < visible.minY ? anchor.y + 36/zoomRenderScale : anchor.y - 36/zoomRenderScale
        button.center = CGPoint(x: x, y: y)
        button.addTarget(self, action: #selector(pasteFromMenu), for: .touchUpInside)
        pasteTargetPoint = point
        addSubview(button)
        Self.activePasteCanvas?.dismissPaste()
        pasteButton = button
        Self.activePasteCanvas = self
        installPasteDismissWatcher()
    }

    private final class PasteDismissWatcher: UIGestureRecognizer {
        weak var owner: InkCanvasView?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            guard let owner, let button = owner.pasteButton else {
                state = .failed
                return
            }
            let hitPaste = touches.contains { touch in
                let pt = touch.location(in: button)
                return button.bounds.insetBy(dx: -4, dy: -4).contains(pt)
            }
            if !hitPaste {
                owner.dismissPaste(suppressNextTap: true)
            }
            state = .failed
        }
    }

    private static weak var activePasteCanvas: InkCanvasView?
    private var pasteDismissWatcher: PasteDismissWatcher?
    private var suppressNextPasteTap = false
    private var suppressPasteUntil: TimeInterval = 0

    private func installPasteDismissWatcher() {
        removePasteDismissWatcher()
        guard let win = window else { return }
        let watcher = PasteDismissWatcher()
        watcher.owner = self
        watcher.cancelsTouchesInView = false
        watcher.delaysTouchesBegan = false
        watcher.delaysTouchesEnded = false
        win.addGestureRecognizer(watcher)
        pasteDismissWatcher = watcher
    }

    private func removePasteDismissWatcher() {
        if let watcher = pasteDismissWatcher {
            watcher.view?.removeGestureRecognizer(watcher)
            pasteDismissWatcher = nil
        }
    }

    func dismissPaste(suppressNextTap: Bool = false) {
        let hadButton = pasteButton != nil
        let button = pasteButton
        pasteButton = nil
        if Self.activePasteCanvas === self { Self.activePasteCanvas = nil }
        removePasteDismissWatcher()
        button?.removeFromSuperview()
        if suppressNextTap && hadButton {
            suppressNextPasteTap = true
            suppressPasteUntil = CACurrentMediaTime() + 0.45
        }
    }

    private weak var pasteButton: UIButton?
    private var pasteTargetPoint: CGPoint = .zero
    private var dismissedTextAt: TimeInterval = 0
    @objc private func pasteFromMenu() {
        dismissPaste()
        textModel?.pasteInk(at: pasteTargetPoint, page: pageIndex)
    }

    /// True if `viewPt` (in canvas coordinates) hits an active selection body, resize/rotate handle, or shape vertex handle.
    func hitsActiveSelectionChrome(atViewPoint viewPt: CGPoint) -> Bool {
        guard selection != nil else { return false }
        let pt = pagePoint(from: viewPt)
        return hitShapeVertexIndex(at: pt) != nil || hitTestsActiveSelection(pt)
    }

    /// Hit-tests editable filled strokes (single closed shapes/loops AND multi-stroke fill regions)
    /// by interior containment (`.evenOdd`, respecting holes), preferring the innermost filled region
    /// at `point`. For multi-stroke fill regions, returns both the fill AND its editable outer contour strokes.
    private func filledRegionHit(at point: CGPoint, in pageContent: PageContent) -> (stroke: InkStroke, strokeIDs: Set<UUID>)? {
        var bestMatch: (stroke: InkStroke, area: CGFloat, index: Int)? = nil
        for (idx, stroke) in pageContent.strokes.enumerated() {
            guard stroke.shapeFilled == true, isEditable(stroke.layerID) else { continue }
            let rough = InkGeometry.strokeBounds(stroke).insetBy(dx: -4, dy: -4)
            guard rough.contains(point) else { continue }
            let path = StrokeRenderer.closedFillPath(for: stroke)
            guard path.contains(point, using: .evenOdd) else { continue }
            let box = path.boundingBoxOfPath
            let area = max(1, box.width * box.height)
            if let current = bestMatch {
                if area < current.area * 0.98 || (abs(area - current.area) <= current.area * 0.02 && idx > current.index) {
                    bestMatch = (stroke, area, idx)
                }
            } else {
                bestMatch = (stroke, area, idx)
            }
        }
        guard let match = bestMatch else { return nil }
        let hit = match.stroke
        var ids: Set<UUID> = [hit.id]
        if hit.isFillOnlyRegion == true {
            let editableStrokeIDs = Set(pageContent.strokes.filter { isEditable($0.layerID) }.map(\.id))
            if let recorded = hit.fillContourStrokeIDs {
                for cid in recorded where editableStrokeIDs.contains(cid) {
                    ids.insert(cid)
                }
            }
            if ids.count == 1, hit.points.count >= 3 {
                let fillPts = hit.points.map(\.cgPoint)
                let fillBox = InkGeometry.bounds(of: fillPts).insetBy(dx: -18, dy: -18)
                for candidate in pageContent.strokes {
                    guard candidate.id != hit.id,
                          candidate.isFillOnlyRegion != true,
                          isEditable(candidate.layerID),
                          !candidate.points.isEmpty else { continue }
                    guard InkGeometry.strokeBounds(candidate).intersects(fillBox) else { continue }
                    let tol = CGFloat(max(12.0, candidate.baseWidth * 3.0))
                    let step = max(1, candidate.points.count / 24)
                    var nearCount = 0
                    var sampledCount = 0
                    var i = 0
                    while i < candidate.points.count {
                        let p = candidate.points[i].cgPoint
                        sampledCount += 1
                        var hitEdge = false
                        for j in 0..<fillPts.count {
                            let a = fillPts[j]
                            let b = fillPts[(j + 1) % fillPts.count]
                            if CGFloat(BrushMath.distance(from: p, toSegment: a, b)) <= tol {
                                hitEdge = true
                                break
                            }
                        }
                        if hitEdge { nearCount += 1 }
                        i += step
                    }
                    if nearCount >= 2 || (sampledCount > 0 && Double(nearCount) / Double(sampledCount) >= 0.25) {
                        ids.insert(candidate.id)
                    }
                }
            }
        }
        return (hit, ids)
    }

    /// True if `pagePt` lies inside the active lasso loop, its padded selection bounds, or along a selected shape/line.
    func hitTestsActiveSelection(_ pagePt: CGPoint) -> Bool {
        guard let sel = selection, !sel.isEmpty else { return false }
        if let shape = selectedSingleShape {
            if controlHit(pagePt) != nil { return true }
            let lineHitRadius = max(18.0 / Double(max(scaleX * zoomRenderScale, 0.25)), 12.0)
            if BrushMath.strokeHit(shape, center: pagePt, radius: lineHitRadius) { return true }
            if shape.shapeFilled == true && StrokeRenderer.closedFillPath(for: shape).contains(pagePt, using: .evenOdd) {
                return true
            }
            return InkGeometry.pointInPolygon(pagePt, polygon: lassoPolygon)
        }
        if rotatableSingleSelected { return controlHit(pagePt) != nil || InkGeometry.pointInPolygon(pagePt, polygon: lassoPolygon) }
        return controlHit(pagePt) != nil || sel.bounds.insetBy(dx: -14, dy: -14).contains(pagePt)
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

    private func clearNavigationLayer() {
        guard navigationLayer.contents != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        navigationLayer.contents = nil
        CATransaction.commit()
    }

    private let boardTiles: NSCache<NSString,UIImage> = {
        let cache = NSCache<NSString,UIImage>()
        cache.totalCostLimit = 128 * 1024 * 1024
        return cache
    }()
    private let boardTileLock = NSLock()
    private var boardTileLevels = Set<Int>()
    private let boardTileQueue = DispatchQueue(label: "com.lou.inkpage.boardTiles", qos: .userInitiated)
    private var asyncRefreshRevision = 0

    /// Surgical dirty-tile invalidation: evicts ONLY the 1–2 cached world tiles overlapping `worldRect`
    /// instead of wiping the entire tile cache on every single stroke commit!
    private func invalidateBoardTiles(in worldRect: CGRect) {
        guard isInfiniteWhiteboard, !worldRect.isNull, !worldRect.isEmpty else { return }
        boardTileLock.lock()
        let levels = boardTileLevels
        boardTileLock.unlock()
        for level in levels {
            let scale = CGFloat(pow(2.0, Double(level) / 2.0))
            let side = 512 / scale
            let gutter = 4 / scale
            let expanded = worldRect.insetBy(dx: -gutter, dy: -gutter)
            let minX = Int(floor(expanded.minX / side))
            let maxX = Int(ceil(expanded.maxX / side))
            let minY = Int(floor(expanded.minY / side))
            let maxY = Int(ceil(expanded.maxY / side))
            for y in minY..<max(minY + 1, maxY) {
                for x in minX..<max(minX + 1, maxX) {
                    boardTiles.removeObject(forKey: "\(level):\(x):\(y)" as NSString)
                }
            }
        }
    }

    /// Asynchronously rasterizes crisp tiles for the new pinch-end zoom level on a background queue,
    /// keeping the GPU navigationLayer visible until the crisp bitmap is ready to swap in atomically.
    private func scheduleAsyncBoardRefresh() {
        guard isInfiniteWhiteboard, window != nil, bounds.width > 1, bounds.height > 1 else { return }
        asyncRefreshRevision &+= 1
        let rev = asyncRefreshRevision
        let size = bounds.size
        let targetScale = computeTargetBackingScale()
        let ox = offsetX, oy = offsetY, sx = scaleX, sy = scaleY
        let area = visibleWorldRect
        let snapshotContent = content
        let snapshotTemplate = template
        let snapshotLayers = layers
        let snapshotNight = night
        boardTileQueue.async { [weak self] in
            guard let self else { return }
            let format = UIGraphicsImageRendererFormat()
            format.preferredRange = .standard
            format.scale = targetScale
            format.opaque = true
            let rendered = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
                let c = renderer.cgContext
                c.translateBy(x: ox, y: oy)
                c.scaleBy(x: sx, y: sy)
                self.drawBoardCells(c, visible: snapshotContent, area: area,
                                    templateOverride: snapshotTemplate,
                                    layersOverride: snapshotLayers,
                                    nightOverride: snapshotNight)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.asyncRefreshRevision == rev, !self.isNavigatingWhiteboard else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.cachedImage = rendered
                self.cachedBoundsSize = size
                self.cachedScale = targetScale
                self.pendingInk = []
                self.clearNavigationLayer()
                self.requestInkDisplay()
                self.surface.layer.displayIfNeeded()
                CATransaction.commit()
            }
        }
    }

    // Round density UP to a half octave (2 LOD steps per 2x zoom) for dramatically higher tile cache hit rates!
    private func drawBoardCells(_ ctx:CGContext, visible:PageContent, area:CGRect,
                                templateOverride: PageTemplate? = nil,
                                layersOverride: [InkLayer]? = nil,
                                nightOverride: Bool? = nil) {
        let density = hypot(ctx.ctm.a,ctx.ctm.b)
        guard density > 0, density.isFinite, !area.isEmpty else { return }
        let level = Int(ceil(log2(density) * 2.0))
        let scale = CGFloat(pow(2.0, Double(level) / 2.0))
        let side = 512 / scale
        let gutter = 2 / scale
        let activeTemplate = templateOverride ?? template
        let activeLayers = layersOverride ?? layers
        let activeNight = nightOverride ?? night
        let indexGrid = EraseGrid(visible.strokes)
        boardTileLock.lock()
        boardTileLevels.insert(level)
        boardTileLock.unlock()
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setShouldAntialias(false)
        for y in Int(floor(area.minY/side))..<Int(ceil(area.maxY/side)) {
            for x in Int(floor(area.minX/side))..<Int(ceil(area.maxX/side)) {
                let key = "\(level):\(x):\(y)" as NSString
                let cell = CGRect(x:CGFloat(x)*side,y:CGFloat(y)*side,width:side,height:side)
                let padded = cell.insetBy(dx:-gutter,dy:-gutter)
                let tile:UIImage
                if let hit = boardTiles.object(forKey:key) {
                    tile = hit
                } else {
                    var subset = visible
                    subset.strokes = indexGrid.visible(in: padded.insetBy(dx: -8, dy: -8))
                    let source = NightPaper.page(subset, activeNight)
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = scale
                    format.opaque = true
                    format.preferredRange = .standard
                    tile = UIGraphicsImageRenderer(size:padded.size,format:format).image { renderer in
                        let c = renderer.cgContext
                        c.translateBy(x:-padded.minX,y:-padded.minY)
                        c.setFillColor(gray:activeNight ? 0 : 1,alpha:1)
                        c.fill(padded)
                        StrokeRenderer.drawPage(template:activeTemplate,content:source,layers:activeLayers,
                            in:padded,cullRect:padded,context:c,infiniteBoard:true)
                    }
                    boardTiles.setObject(tile,forKey:key,cost:516*516*4)
                }
                ctx.saveGState()
                ctx.clip(to:cell)
                tile.draw(in:padded)
                ctx.restoreGState()
            }
        }
    }

    private func invalidateCache(keepCells: Bool = false) {
        if usesMetalWhiteboard {
            if !cacheExcludingSelection && hasDeferredSelectionCommit {
                let gen = bumpPDFRenderGeneration()
                selectionCommitState = .awaitingRender(gen)
                renderMetalWhiteboard { [weak self] in
                    guard let self else { return }
                    if case .awaitingRender(let targetGen) = self.selectionCommitState, gen >= targetGen {
                        self.clearDeferredDragPreview()
                    }
                }
            } else {
                renderMetalWhiteboard()
            }
            return
        }
        if !keepCells {
            boardTiles.removeAllObjects()
            boardTileLock.lock()
            boardTileLevels.removeAll()
            boardTileLock.unlock()
        }
        asyncRefreshRevision &+= 1
        previewRevision &+= 1
        lastBoardPreview = nil
        navigationImage = nil
        // Remove the old overlay in the same transaction as its replacement.
        if !isInfiniteWhiteboard { clearNavigationLayer() }
        cachedImage = nil
        if !isInfiniteWhiteboard && window != nil && !isErasing && replayFrame == nil && !directViewportDraw {
            // Retain unchanged strokes until the replacement bitmap actually includes them.
            if !pendingInk.isEmpty {
                let ids = Set(pendingInk.map { $0.0.id })
                let retained = content.strokes.filter { ids.contains($0.id) }
                pendingInk.removeAll { !retained.contains($0.0) }
            }
            scheduleAsyncPDFInkRender()
            return
        }
        clearDeferredDragPreview()
        pendingInk = []
        if !isInfiniteWhiteboard {
            staticInkLayer.isHidden = true
        }
        requestInkDisplay()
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

    private func paintInk(_ rect: CGRect) {
        let drawStart = CACurrentMediaTime()
        defer {
            InkDiagnostics.shared.rendered(since:drawStart)
            let elapsed = CACurrentMediaTime()-drawStart
            if elapsed > 0.008 && !hasActiveTouch {
                let pixels = surface.bounds.width*surface.bounds.height*surface.contentScaleFactor*surface.contentScaleFactor
                InkDiagnostics.shared.record("viewport page=\(pageIndex) board=\(isInfiniteWhiteboard) draw_us=\(Int(elapsed*1e6)) pixels=\(Int(pixels)) strokes=\(content.strokes.count) images=\(content.images.count) cached=\(cachedImage != nil) rebuilds=\(viewportRebuildCount) reused=\(pinchReuseCount)")
            }
            if lowLatencyBudget > 0 && CACurrentMediaTime()-drawStart > lowLatencyBudget {
                stopPencilUpdates()
            }
        }
        guard let context = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }

        let hasGPUQueued = gpuInk?.hasQueuedOrActiveStrokes == true
        let pdfStaticHandled = !isInfiniteWhiteboard && staticInkReady && !staticInkLayer.isHidden && (!isErasing || eraseBitmapContext != nil) && replayFrame == nil && !directViewportDraw
        let pdfPendingWhileAsync = !isInfiniteWhiteboard && (!staticInkReady || staticInkLayer.isHidden) && pdfAsyncRenderInFlight && !isErasing && replayFrame == nil && !directViewportDraw && (!pendingInk.isEmpty || hasGPUQueued)
        if usesMetalWhiteboard {
            // MetalWhiteboardView already renders template + all static ink/objects in 4x MSAA.
            // Surface only acts as a transparent overlay for transient CPU strokes (pencil dust/dashed/dotted/tape).
        } else if pdfStaticHandled || pdfPendingWhileAsync {
            // Static PDF ink is already composited (or actively baking in background);
            // Surface paints lightweight incremental pendingInk so finished strokes NEVER vanish between strokes!
            if pdfPendingWhileAsync, let cachedImage {
                cachedImage.draw(in: surface.bounds)
            }
            if !pendingInk.isEmpty {
                let gpuIDs = gpuInk?.queuedStrokeIDs ?? []
                context.saveGState()
                context.translateBy(x: offsetX, y: offsetY)
                context.scaleBy(x: scaleX, y: scaleY)
                for entry in pendingInk where rect.intersects(entry.1) && !gpuIDs.contains(entry.0.id) {
                    context.saveGState()
                    context.setAlpha(CGFloat(layers.first(where: { $0.id == entry.0.layerID })?.opacity ?? 1))
                    StrokeRenderer.draw(NightPaper.stroke(entry.0, night), context: context, preferSprites: true)
                    context.restoreGState()
                }
                context.restoreGState()
            }
        } else {
        if isInfiniteWhiteboard {
            if night {
                UIColor.black.setFill()
            } else if !paperStyle.isDefaultWhiteBackground {
                UIColor(hex: paperStyle.backgroundHex).setFill()
            } else {
                UIColor.white.setFill()
            }
            context.fill(bounds)
        }

        if isInfiniteWhiteboard && content.isEmpty && !hasActiveTouch && replayFrame == nil && searchHighlightRects.isEmpty && inlineText == nil {
            clearNavigationLayer()
            context.saveGState()
            context.translateBy(x:offsetX,y:offsetY)
            context.scaleBy(x:scaleX,y:scaleY)
            var effectiveStyle = paperStyle
            if effectiveStyle.template == .none && template != .none {
                effectiveStyle.template = template
            }
            StrokeRenderer.drawTemplate(effectiveStyle, in: context.boundingBoxOfClipPath, context: context, infiniteBoard: true, nightPaper: night)
            context.restoreGState()
            return
        }
        let targetScale = computeTargetBackingScale()
        if hasActiveTouch || (!isNavigatingWhiteboard && navigationLayer.contents == nil) { clearNavigationLayer() }
        if isInfiniteWhiteboard && isNavigatingWhiteboard && !hasActiveTouch && replayFrame == nil {
            if positionNavigationLayer() { return }
            if !isBoardPinching { prepareBoardPreview() }
        }
        // Keep post-pinch GPU preview visible until async tile rasterization completes.
        if isInfiniteWhiteboard && !isNavigatingWhiteboard && !hasActiveTouch && cachedImage == nil && navigationLayer.contents != nil {
            return
        }
        if replayFrame != nil || isErasing || directViewportDraw || (isInfiniteWhiteboard && isNavigatingWhiteboard) {
            directViewportDraw = false
            clearNavigationLayer()
            navigationImage = nil
            var visible = content
            if !isErasing && visible.strokes.count >= 24 {
                if viewportIndex == nil { viewportIndex = EraseGrid(visible.strokes) }
                let region = replayFrame == nil ? surface.bounds : rect
                let area = CGRect(origin:pagePoint(from:region.origin),
                                  size:CGSize(width:region.width/scaleX,height:region.height/scaleY))
                if let viewportIndex { visible.strokes = viewportIndex.visible(in:area.insetBy(dx:-80,dy:-80)) }
            }
            if inlineText != nil, let id = textModel?.editingText?.id {
                visible.texts.removeAll { $0.id == id }
            }
            if let excludedSel = currentExcludedSelection {
                visible.strokes.removeAll { excludedSel.strokeIDs.contains($0.id) }
                visible.texts.removeAll { excludedSel.textIDs.contains($0.id) }
                visible.images.removeAll { excludedSel.imageIDs.contains($0.id) }
                visible.tapes.removeAll { excludedSel.tapeIDs.contains($0.id) }
            }
            let worldRect = visibleWorldRect
            var cull = isInfiniteWhiteboard ? worldRect : CGRect(origin:pagePoint(from:surface.bounds.origin),size:CGSize(width:surface.bounds.width/scaleX,height:surface.bounds.height/scaleY))
            if isErasing || replayFrame != nil {
                let dirty = CGRect(origin: pagePoint(from: rect.origin),
                                   size: CGSize(width: rect.width / scaleX, height: rect.height / scaleY))
                    .insetBy(dx: -4, dy: -4)
                cull = dirty
                if let eraseGrid { visible.strokes = eraseGrid.visible(in: dirty) }
            }
            context.saveGState()
            context.translateBy(x: offsetX, y: offsetY)
            context.scaleBy(x: scaleX, y: scaleY)
            if isInfiniteWhiteboard && isNavigatingWhiteboard && !isBoardPinching && !isErasing && replayFrame == nil && !cacheExcludingSelection && inlineText == nil {
                drawBoardCells(context,visible:content,area:cull)
            } else {
                StrokeRenderer.drawPage(
                    template: paperStyle.template,
                    content: NightPaper.page(visible,night),
                    layers: layers,
                    in: worldRect,
                    cullRect: cull,
                    context: context,
                    includeGrain: true, infiniteBoard:isInfiniteWhiteboard, replay: replayFrame,
                    dimmedStrokeIDs: effectiveHoveredEraseStrokeIDs,
                    dimmedFillStrokeIDs: effectiveHoveredEraseFillIDs,
                    dimmedTapeIDs: effectiveHoveredEraseTapeIDs,
                    dimmedMarkupIDs: hoveredWholeEraseMarkupIDs,
                    paperStyle: paperStyle,
                    nightPaper: night,
                    preferSprites: true,
                    highlighterStacking: settingsProvider().highlighterStacking,
                    highlighterBlendMode: settingsProvider().highlighterBlendMode
                )
                if !isInfiniteWhiteboard && !crossPageOverflow.isEmpty {
                    drawCrossPageOverflow(crossPageOverflow, layers: layers, night: night, dimmedStrokeIDs: effectiveHoveredEraseStrokeIDs, dimmedFillStrokeIDs: effectiveHoveredEraseFillIDs, dimmedTapeIDs: effectiveHoveredEraseTapeIDs, highlighterStacking: settingsProvider().highlighterStacking, highlighterBlendMode: settingsProvider().highlighterBlendMode, context: context)
                }
            }
            context.restoreGState()
        } else {
            if cachedImage == nil || cachedBoundsSize != bounds.size || abs(cachedScale - targetScale) > 0.08 {
                pendingInk = []
                if isInfiniteWhiteboard && !cacheExcludingSelection && inlineText == nil && window != nil {
                    let format = UIGraphicsImageRendererFormat()
                    format.preferredRange = .standard
                    format.scale = targetScale
                    format.opaque = true
                    cachedImage = UIGraphicsImageRenderer(size:bounds.size,format:format).image { renderer in
                        let c = renderer.cgContext
                        c.translateBy(x:offsetX,y:offsetY)
                        c.scaleBy(x:scaleX,y:scaleY)
                        drawBoardCells(c,visible:content,area:visibleWorldRect)
                    }
                } else {
                    cachedImage = renderCache(scale: targetScale)
                }
                cachedBoundsSize = bounds.size
                cachedScale = targetScale
            }
            cachedImage?.draw(in: surface.bounds)
            if !pendingInk.isEmpty {
                context.saveGState()
                context.translateBy(x: offsetX, y: offsetY)
                context.scaleBy(x: scaleX, y: scaleY)
                for entry in pendingInk where rect.intersects(entry.1) {
                    StrokeRenderer.draw(NightPaper.stroke(entry.0,night), context: context, preferSprites: true)
                }
                context.restoreGState()
            }
        }
        }

        let settings = settingsProvider()
        let currentTool = lockedTool ?? settings.selectedTool

        context.saveGState()
        context.translateBy(x: offsetX, y: offsetY)
        context.scaleBy(x: scaleX, y: scaleY)

        if !usesMetalWhiteboard {
            for highlightRect in searchHighlightRects {
                let path = UIBezierPath(
                    roundedRect: highlightRect.insetBy(dx: -4, dy: -3), cornerRadius: 5)
                UIColor.systemRed.withAlphaComponent(0.20).setFill()
                path.fill()
                UIColor.systemRed.withAlphaComponent(0.85).setStroke()
                path.lineWidth = 1.6 / max(scaleX, 0.25)
                path.stroke()
            }
        }

        for spillover in spilloverStrokes where !spillover.points.isEmpty {
            StrokeRenderer.draw(NightPaper.stroke(spillover, night), context: context, cacheGeometry: false, preferSprites: true)
        }

        if let snapped = snapPreview, (!usesMetalWhiteboard || snapped.tool == .pencil) {
            let st = NightPaper.stroke(snapped, night)
            if st.tool == .pencil {
                StrokeRenderer.drawDust(st, context: context, opacity: CGFloat(layers.first(where: { $0.id == activeLayerID })?.opacity ?? 1), preferSprites: true)
            } else {
                StrokeRenderer.draw(st, context: context, cacheGeometry: false)
            }
        } else if snapPreview == nil, !usingGPU, livePoints.isEmpty, let handoff = handoffCPUStroke {
            let stroke = NightPaper.stroke(handoff, night)
            if stroke.tool == .pencil {
                StrokeRenderer.drawDust(stroke, context: context, opacity: CGFloat(layers.first(where: { $0.id == stroke.layerID })?.opacity ?? 1), preferSprites: true)
            } else {
                StrokeRenderer.draw(stroke, context: context, cacheGeometry: false)
            }
        } else if snapPreview == nil, !usingGPU, !livePoints.isEmpty, currentTool.isDrawingTool {
            let stroke = NightPaper.stroke(makeStroke(points: livePoints, tool: currentTool, settings: settings),night)
            let activeAlpha = CGFloat(layers.first(where: { $0.id == activeLayerID })?.opacity ?? 1)
            if currentTool == .pencil {
                StrokeRenderer.drawDust(stroke,context:context,opacity:activeAlpha,stream:dustStream)
            } else if stroke.lineStyle == .dashed || stroke.lineStyle == .dotted {
                context.saveGState()
                context.setAlpha(activeAlpha)
                StrokeRenderer.draw(stroke, context: context, cacheGeometry: false)
                context.restoreGState()
            } else if livePoints.count + predictions.count > 1 {
                let path = inkStream.path(stroke, predictions: predictions, finished: false,
                                          clip: context.boundingBoxOfClipPath.insetBy(dx: -2, dy: -2))
                context.setFillColor(inkStream.color(stroke))
                context.addPath(path)
                context.fillPath()
                StrokeRenderer.drawGraphite(stroke, outline: path, deposits: inkStream.deposits, context: context)
            } else {
                StrokeRenderer.draw(stroke, context: context, cacheGeometry: false)
            }
        }

        // Live shape preview is now rendered at 120fps on GPU `shapePreviewLayer` (zero CPU redraws!).

        // Draw any tapes still waiting for background staticInkLayer / Metal handoff FIRST
        // (independent of the live tape so starting Tape 2 NEVER causes Tape 1 to flicker out!).
        if (usesMetalWhiteboard || pdfStaticHandled) && !pendingTapes.isEmpty {
            StrokeRenderer.drawTapeGroup(pendingTapes, context: context)
        }
        if let spillTape = spilloverTape, spillTape.points.count > 1 {
            StrokeRenderer.drawTape(spillTape, context: context, isLivePreview: true)
        }
        if let snappedTape = tapeSnapPreview {
            StrokeRenderer.drawTape(snappedTape, context: context)
        } else if tapePoints.count > 1 {
            let tapeWidth = settings.width(for: .tape)
            let tapeColor = settings.colorHex(for: .tape)
            if liveTapeMaskCtx != nil && liveTapeFlushedCount == tapePoints.count && !liveTapeDirtyWorldRect.isNull {
                if liveTapeMaskNeedsImageRefresh || liveTapeMaskCachedImage == nil {
                    liveTapeMaskCachedImage = liveTapeMaskCtx?.makeImage()
                    liveTapeMaskNeedsImageRefresh = false
                }
                if let maskImg = liveTapeMaskCachedImage {
                    StrokeRenderer.drawTapeFromLiveMask(
                        maskImage: maskImg,
                        maskWorldRect: liveTapeMaskWorldRect,
                        dirtyWorldRect: liveTapeDirtyWorldRect,
                        stripeOrigin: tapePoints[0].cgPoint,
                        width: tapeWidth,
                        colorHex: tapeColor,
                        in: context
                    )
                }
            } else {
                let tape = TapeAnnotation(
                    id: liveTapeID,
                    points: tapePoints,
                    width: tapeWidth,
                    colorHex: tapeColor,
                    layerID: activeLayerID)
                StrokeRenderer.drawTape(tape, context: context, isLivePreview: true)
            }
        }

        context.restoreGState()
        updateOutline()


    }

    // MARK: - Laser pointer
    private final class Beam {
        let root = CALayer()
        let rim = CAShapeLayer()
        let core = CAShapeLayer()
        var samples = [InkPoint]()
        var outlines = (0..<2).map { _ in CGMutablePath() }
        var origin: CGPoint = .zero
        var localContentBox: CGRect = .null
        var layerBounds: CGRect = .null
        var stableCount = 0
        var stableWidth: Double?
        var isTrail = false
        var dotBuilt = false
        var usingMetal = false
        var metalPrepared = false
        var metalStableCount = 0
        var metalStableVerts = 0
        var metalStableWidth: Double?

        var parts: [CAShapeLayer] { [rim, core] }
    }
    private var beam: Beam?
    private var gpuLaser: MetalLaserView?
    private let trails = CALayer()
    private let trailsRimLayer = CALayer()
    private let trailsCoreLayer = CALayer()
    private var fadeGeneration = 0
    private var expires: CFTimeInterval = .greatestFiniteMagnitude
    private var isTrailFading = false

    private var trailTiers: [CALayer] {
        [trailsRimLayer, trailsCoreLayer]
    }

    private func syncTrails() {
        if let laser = gpuLaser, laser.hasActiveContent {
            let area = usesMetalWhiteboard ? bounds : (surface.bounds.isEmpty ? bounds : surface.bounds)
            let density = usesMetalWhiteboard ? (window?.screen.scale ?? UIScreen.main.scale) : surface.contentScaleFactor
            laser.syncTransform(area: area, density: density, origin: CGPoint(x: offsetX, y: offsetY), sx: scaleX, sy: scaleY)
        }
        guard trails.superlayer != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trails.setAffineTransform(CGAffineTransform(a:scaleX,b:0,c:0,d:scaleY,tx:offsetX,ty:offsetY))
        CATransaction.commit()
    }

    private func ensureMetalLaserView() -> MetalLaserView? {
        guard !cpuOnly, window != nil, MetalLaserView.isSupported else { return nil }
        if gpuLaser == nil {
            let view = MetalLaserView()
            view.isHidden = true
            view.isOpaque = false
            view.isUserInteractionEnabled = false
            view.onDidClear = { [weak self, weak view] in
                guard let self, let view, self.gpuLaser === view, self.beam == nil else { return }
                view.removeFromSuperview()
                self.gpuLaser = nil
            }
            addSubview(view)
            gpuLaser = view
        } else if gpuLaser?.superview === self {
            bringSubviewToFront(gpuLaser!)
        }
        return gpuLaser
    }

    private func beginTrail() {
        fadeGeneration &+= 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isTrailFading && CACurrentMediaTime() >= expires {
            for tier in trailTiers { tier.sublayers = nil }
        }
        isTrailFading = false
        expires = .greatestFiniteMagnitude
        trails.removeAnimation(forKey:"fade")
        trails.opacity = 1
        if trailsRimLayer.superlayer !== trails {
            trails.sublayers = nil
            for tier in trailTiers { trails.addSublayer(tier) }
        }
        if trails.superlayer == nil { layer.addSublayer(trails) }
        trails.masksToBounds = false
        for tier in trailTiers { tier.masksToBounds = false }
        syncTrails()
        CATransaction.commit()
    }

    private func laserDiameter(_ settings:ToolSettings) -> CGFloat {
        CGFloat(settings.width(for:.laserPointer)) / max(zoomRenderScale,0.5)
    }

    private func laserColor(_ settings:ToolSettings) -> UIColor {
        UIColor(hex:settings.colorHex(for:.laserPointer))
    }

    /// Ensures origin-pinned laser CAShapeLayers cover `neededBox` (in origin-relative local coordinates)
    /// without ever translating/copying the path or reallocating layer backing stores every frame.
    private func ensureLaserBounds(_ beam: Beam, covering neededBox: CGRect, margin: CGFloat) {
        guard !neededBox.isNull, neededBox.minX.isFinite, neededBox.minY.isFinite else { return }
        let required = neededBox.insetBy(dx: -margin, dy: -margin)
        if !beam.layerBounds.isNull, beam.layerBounds.contains(required) { return }
        let chunk = max(margin * 3.0, 140.0 / max(scaleX * zoomRenderScale, 0.25))
        let next = (beam.layerBounds.isNull ? required : beam.layerBounds.union(required))
            .insetBy(dx: -chunk, dy: -chunk)
        beam.layerBounds = next
        let pos = CGPoint(x: beam.origin.x + next.minX, y: beam.origin.y + next.minY)
        for part in beam.parts {
            part.bounds = next
            part.position = pos
        }
    }

    func appendExternalLaserSample(_ point: InkPoint, isPencil: Bool, settings: ToolSettings) {
        if beam == nil {
            beam = Beam()
        }
        guard let beam else { return }
        let isDot = settings.laserMode == .dot
        let minStepScreen: CGFloat = isDot ? 0.25 : 1.6
        if isDot {
            beam.samples.removeAll(keepingCapacity: true)
            beam.samples.append(point)
        } else {
            if let prev = beam.samples.last {
                let distView = hypot(point.x - prev.x, point.y - prev.y) * scaleX * zoomRenderScale
                if distView < minStepScreen { return }
                // Prevent laser sticking/teleport bridges between disconnected strokes or re-entries.
                if point.time + 0.05 < prev.time || distView > 180.0 {
                    endLaserTouch()
                    let fresh = Beam()
                    fresh.samples.append(point)
                    self.beam = fresh
                    renderCurrentBeam(isPencil: isPencil, settings: settings)
                    return
                }
                var next = point
                if next.time <= prev.time { next.time = prev.time + 0.001 }
                beam.samples.append(next)
            } else {
                beam.samples.append(point)
            }
        }
        renderCurrentBeam(isPencil: isPencil, settings: settings)
    }

    func holdExternalLaserFade() {
        gpuLaser?.holdFade()
        if trails.superlayer != nil {
            fadeGeneration &+= 1
            isTrailFading = false
            expires = .greatestFiniteMagnitude
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trails.removeAnimation(forKey: "fade")
            trails.opacity = 1
            CATransaction.commit()
        }
    }

    func endExternalLaser(fadeBeginTime: CFTimeInterval? = nil) {
        endLaserTouch(fadeBeginTime: fadeBeginTime)
    }

    private func drawBeam(_ touches:[UITouch], settings:ToolSettings) {
        guard let beam else { return }
        let isDot = settings.laserMode == .dot
        let minStepScreen: CGFloat = isDot ? 0.25 : 1.6
        let pencil = touches.first?.type == .pencil
        var appended = false
        for sample in touches {
            let loc = sample.location(in: self)
            if !isInfiniteWhiteboard, !bounds.contains(loc),
               let cross = onCrossPageLookup?(loc, self), cross.pageIndex != pageIndex {
                if isDot {
                    if beam.usingMetal {
                        gpuLaser?.endStroke(isTrail: false)
                        beam.metalPrepared = false
                        beam.usingMetal = false
                    } else {
                        beam.root.removeFromSuperlayer()
                    }
                    beam.samples.removeAll(keepingCapacity: true)
                    for (idx, other) in crossPageLaserCanvases where idx != cross.pageIndex {
                        other.endExternalLaser()
                    }
                    crossPageLaserCanvases = [cross.pageIndex: cross.canvas]
                } else {
                    if crossPageLaserCanvases[cross.pageIndex] == nil, let prev = beam.samples.last {
                        let prevInOther = convert(viewPoint(fromPage: prev.cgPoint), to: cross.canvas)
                        let seedPage = cross.canvas.pagePoint(from: prevInOther)
                        let seed = InkPoint(x: Double(seedPage.x), y: Double(seedPage.y),
                                            pressure: prev.pressure, altitude: prev.altitude,
                                            azimuth: prev.azimuth, time: prev.time)
                        cross.canvas.appendExternalLaserSample(seed, isPencil: pencil, settings: settings)
                    }
                    crossPageLaserCanvases[cross.pageIndex] = cross.canvas
                }
                let pressure: Double = sample.type == .pencil && sample.maximumPossibleForce > 0
                    ? BrushMath.clamp(Double(sample.force / sample.maximumPossibleForce), 0.03, 1)
                    : 0.5
                let extPt = InkPoint(
                    x: Double(cross.pagePoint.x),
                    y: Double(cross.pagePoint.y),
                    pressure: pressure,
                    altitude: Double(sample.altitudeAngle),
                    azimuth: Double(sample.azimuthAngle(in: self)),
                    time: max(0, sample.timestamp - strokeStartTime)
                )
                cross.canvas.appendExternalLaserSample(extPt, isPencil: pencil, settings: settings)
                if isDot { continue }
            } else if isDot, !crossPageLaserCanvases.isEmpty {
                for other in crossPageLaserCanvases.values { other.endExternalLaser() }
                crossPageLaserCanvases.removeAll()
            }
            if let prev = beam.samples.last, sample.timestamp-strokeStartTime <= prev.time { continue }
            guard let p = inkPoint(from:sample,settings:settings,filtered:true) else { continue }
            if let prev = beam.samples.last, hypot(p.x-prev.x,p.y-prev.y)*scaleX*zoomRenderScale < minStepScreen { continue }
            if isDot { beam.samples.removeAll(keepingCapacity:true) }
            beam.samples.append(p)
            appended = true
        }
        guard appended || (!beam.metalPrepared && beam.rim.superlayer == nil && !beam.samples.isEmpty) else { return }
        renderCurrentBeam(isPencil: pencil, settings: settings)
    }

    private func renderCurrentBeam(isPencil pencil: Bool, settings: ToolSettings) {
        guard let beam, let head = beam.samples.last else { return }
        let isDot = settings.laserMode == .dot
        let diameter = laserDiameter(settings) / scaleX

        // Scheme A: Single-pass Metal SDF analytic bloom (zero offscreen shadow blur, 120fps locked)
        if let laserView = ensureMetalLaserView() {
            let color = laserColor(settings)
            let area = usesMetalWhiteboard ? bounds : (surface.bounds.isEmpty ? bounds : surface.bounds)
            let density = usesMetalWhiteboard ? (window?.screen.scale ?? UIScreen.main.scale) : surface.contentScaleFactor
            let origin = CGPoint(x: offsetX, y: offsetY)
            if !beam.metalPrepared {
                beam.metalPrepared = true
                beam.usingMetal = true
                beam.isTrail = !isDot
                laserView.prepareForStroke(isTrail: !isDot, color: color)
            }
            let ok: Bool
            if isDot {
                let dotW = pencil ? FlowBezier.baseWidth(w0: Double(diameter), pressure: head.pressure, velocity: 0, flex: settings.aeroFlex) : Double(diameter)
                ok = laserView.updateDot(at: head, diameter: CGFloat(dotW), color: color,
                                         area: area, density: density, origin: origin, sx: scaleX, sy: scaleY)
            } else if beam.samples.count == 1 {
                let w = pencil ? FlowBezier.baseWidth(w0: Double(diameter), pressure: head.pressure, velocity: 0, flex: settings.aeroFlex) : Double(diameter)
                ok = laserView.updateTrail(points: [head], widths: [w], color: color,
                                           area: area, density: density, origin: origin, sx: scaleX, sy: scaleY)
            } else {
                let end = beam.samples.count - 1
                let start = beam.metalStableCount
                let slice = BrushMath.fairLocalSlice(real: beam.samples, start: start, end: end, baseWidth: Double(diameter))
                var rawPts = [InkPoint]()
                var rawWidths = [Double]()
                let count = end - start + 1
                rawPts.reserveCapacity(count)
                rawWidths.reserveCapacity(count)
                for i in start...end {
                    let pt = slice.points[i - slice.offset]
                    rawPts.append(pt)
                    let w = pencil ? FlowBezier.baseWidth(w0: Double(diameter), pressure: pt.pressure, velocity: 0, flex: settings.aeroFlex) : Double(diameter)
                    let prev = rawWidths.last ?? beam.metalStableWidth ?? w
                    rawWidths.append(i == start ? prev : prev * 0.42 + w * 0.58)
                }
                // Subdivide curves smoothly (quadratic midpoint smoothing) so fast laser sweeps have zero polygonal kinks or jaggies!
                var tailPts = [InkPoint]()
                var tailWidths = [Double]()
                let newStable = max(start, end - 6)
                let rawLockSegs = max(0, newStable - start)
                var subdividedLockSegs = 0
                tailPts.reserveCapacity(rawPts.count * 2)
                tailWidths.reserveCapacity(rawWidths.count * 2)
                if rawPts.count >= 3 {
                    tailPts.append(rawPts[0])
                    tailWidths.append(rawWidths[0])
                    for k in 1..<(rawPts.count - 1) {
                        let a = rawPts[k - 1], b = rawPts[k], c = rawPts[k + 1]
                        let wa = rawWidths[k - 1], wb = rawWidths[k], wc = rawWidths[k + 1]
                        let m1 = InkPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5, pressure: (a.pressure + b.pressure) * 0.5, altitude: b.altitude, azimuth: b.azimuth, time: (a.time + b.time) * 0.5)
                        let m2 = InkPoint(x: (b.x + c.x) * 0.5, y: (b.y + c.y) * 0.5, pressure: (b.pressure + c.pressure) * 0.5, altitude: b.altitude, azimuth: b.azimuth, time: (b.time + c.time) * 0.5)
                        let q = InkPoint(x: 0.25 * m1.x + 0.5 * b.x + 0.25 * m2.x, y: 0.25 * m1.y + 0.5 * b.y + 0.25 * m2.y, pressure: b.pressure, altitude: b.altitude, azimuth: b.azimuth, time: b.time)
                        tailPts.append(q)
                        tailWidths.append(0.25 * wa + 0.5 * wb + 0.25 * wc)
                        if k == rawLockSegs {
                            // Lock strictly at `rawPts[rawLockSegs]` (NOT `m2` past it) so the next
                            // incremental `start = newStable` joins continuously with zero stick/backtrack!
                            tailPts.append(b)
                            tailWidths.append(wb)
                            subdividedLockSegs = tailPts.count - 1
                        }
                        tailPts.append(m2)
                        tailWidths.append(0.5 * wb + 0.5 * wc)
                    }
                    tailPts.append(rawPts.last!)
                    tailWidths.append(rawWidths.last!)
                } else {
                    tailPts = rawPts
                    tailWidths = rawWidths
                    subdividedLockSegs = rawLockSegs
                }
                if let nextPrefixVerts = laserView.updateTrailTail(
                    prefixVertexCount: beam.metalStableVerts,
                    lockSegmentCount: subdividedLockSegs,
                    tailPoints: tailPts,
                    tailWidths: tailWidths,
                    color: color,
                    area: area, density: density, origin: origin, sx: scaleX, sy: scaleY
                ) {
                    if rawLockSegs > 0 {
                        beam.metalStableWidth = rawWidths[rawLockSegs]
                        beam.metalStableCount = newStable
                        beam.metalStableVerts = nextPrefixVerts
                    }
                    ok = true
                } else {
                    ok = false
                }
            }
            if ok { return }
            beam.usingMetal = false
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if beam.rim.superlayer == nil {
            let color = laserColor(settings)
            let cgColor = color.cgColor
            beam.origin = head.cgPoint
            beam.rim.fillColor = cgColor
            beam.core.fillColor = UIColor.white.cgColor

            let layerScale = min(window?.screen.scale ?? UIScreen.main.scale, 2.0)
            for part in beam.parts {
                part.strokeColor = nil
                part.shadowOpacity = 0
                part.anchorPoint = .zero
                part.contentsScale = layerScale
                part.masksToBounds = false
            }
            beam.rim.shadowColor = cgColor
            beam.rim.shadowOffset = .zero
            beam.rim.shadowRadius = diameter * 0.72
            beam.rim.shadowOpacity = 0.74
            if isDot {
                beam.isTrail = false
                beam.root.opacity = 1
                beam.root.masksToBounds = false
                layer.addSublayer(beam.root)
                beam.root.setAffineTransform(CGAffineTransform(a:scaleX,b:0,c:0,d:scaleY,tx:offsetX,ty:offsetY))
                for part in beam.parts { beam.root.addSublayer(part) }
            } else {
                beam.isTrail = true
                beginTrail()
                for (tier, part) in zip(trailTiers, beam.parts) {
                    tier.addSublayer(part)
                }
            }
        }

        let factors: [CGFloat] = [1.00, 0.42]
        let pad = max(8.0, diameter * 2.8)

        if !beam.isTrail {
            // Dot mode: build both circles ONCE, then move position at O(1) cost (~0.01ms)!
            if !beam.dotBuilt {
                beam.dotBuilt = true
                let box = CGRect(x: -pad, y: -pad, width: pad * 2, height: pad * 2)
                for (part, factor) in zip(beam.parts, factors) {
                    let r = diameter * factor * 0.5
                    part.bounds = box
                    part.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
                    if part === beam.rim { part.shadowPath = part.path }
                }
            }
            let pos = CGPoint(x: CGFloat(head.x) - pad, y: CGFloat(head.y) - pad)
            for part in beam.parts { part.position = pos }
            return
        }

        if beam.samples.count == 1 {
            let dotRect = CGRect(x: -pad, y: -pad, width: pad * 2, height: pad * 2)
            beam.localContentBox = dotRect
            ensureLaserBounds(beam, covering: dotRect, margin: pad)
            for (part, factor) in zip(beam.parts, factors) {
                let r = diameter * factor * 0.5
                part.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
                if part === beam.rim { part.shadowPath = part.path }
            }
            return
        }

        drawBeamTail(beam, settings: settings, diameter: diameter, pencil: pencil)
    }

    private func drawBeamTail(_ beam: Beam, settings: ToolSettings, diameter: CGFloat, pencil: Bool) {
        let factors: [CGFloat] = [1, 0.42]
        let pad = max(8.0, diameter * 2.8)
        let ox = beam.origin.x, oy = beam.origin.y
        let start = beam.stableCount
        let end = beam.samples.count - 1
        guard end > start else { return }
        let stable = max(start, end - 8)
        let slice = BrushMath.fairLocalSlice(real: beam.samples, start: start, end: end, baseWidth: Double(diameter))
        let points = slice.points
        var widths = [Double]()
        widths.reserveCapacity(end - start + 1)
        for i in start...end {
            let point = points[i - slice.offset]
            let w = pencil ? FlowBezier.baseWidth(w0: Double(diameter), pressure: point.pressure, velocity: 0, flex: settings.aeroFlex) : Double(diameter)
            let previous = widths.last ?? beam.stableWidth ?? w
            widths.append(i == start ? previous : previous * 0.42 + w * 0.58)
        }

        // Update local bounding box incrementally for the new segments only (O(k) where k <= 10)
        var newBox = beam.localContentBox
        for i in start...end {
            let pt = points[i - slice.offset]
            let rMax = CGFloat(widths[i - start]) * factors[0] * 0.5
            let segBox = CGRect(x: CGFloat(pt.x) - ox - rMax, y: CGFloat(pt.y) - oy - rMax, width: rMax * 2, height: rMax * 2)
            newBox = newBox.isNull ? segBox : newBox.union(segBox)
        }
        beam.localContentBox = newBox
        ensureLaserBounds(beam, covering: newBox, margin: pad)

        let parts = beam.parts
        for index in parts.indices {
            let factor = Double(factors[index])
            var path = beam.outlines[index]
            for i in 1...(end - start) {
                if start + i == stable + 1 { path = path.mutableCopy() ?? CGMutablePath() }
                let aPt = points[start + i - 1 - slice.offset]
                let bPt = points[start + i - slice.offset]
                let a = CGPoint(x: CGFloat(aPt.x) - ox, y: CGFloat(aPt.y) - oy)
                let b = CGPoint(x: CGFloat(bPt.x) - ox, y: CGFloat(bPt.y) - oy)
                let dx = b.x - a.x, dy = b.y - a.y
                let length = hypot(dx, dy)
                guard length > 0.0001 else { continue }
                let nx = -dy / length, ny = dx / length
                let r = CGFloat(widths[i - 1] * factor * 0.5)
                let t = CGFloat(widths[i] * factor * 0.5)
                path.move(to: CGPoint(x: a.x + nx * r, y: a.y + ny * r))
                path.addLine(to: CGPoint(x: b.x + nx * t, y: b.y + ny * t))
                path.addLine(to: CGPoint(x: b.x - nx * t, y: b.y - ny * t))
                path.addLine(to: CGPoint(x: a.x - nx * r, y: a.y - ny * r))
                path.closeSubpath()
                @inline(__always)
                func cap(_ p: CGPoint, _ radius: CGFloat) {
                    path.move(to: CGPoint(x: p.x + radius, y: p.y))
                    path.addArc(center: p, radius: radius, startAngle: 0, endAngle: -2 * .pi, clockwise: true)
                    path.closeSubpath()
                }
                if start + i == 1 { cap(a, r) }
                cap(b, t)
            }
            let part = parts[index]
            if stable - start > 0 && stable >= 48 {
                // Freeze only the committed prefix. The last eight samples stay editable.
                let frozen = CAShapeLayer()
                frozen.anchorPoint = .zero
                frozen.bounds = part.bounds
                frozen.position = part.position
                frozen.contentsScale = part.contentsScale
                frozen.fillColor = part.fillColor
                frozen.path = beam.outlines[index]
                if part === beam.rim {
                    frozen.shadowPath = frozen.path
                    frozen.shadowColor = part.shadowColor
                    frozen.shadowOffset = .zero
                    frozen.shadowRadius = part.shadowRadius
                    frozen.shadowOpacity = part.shadowOpacity
                }
                part.superlayer?.insertSublayer(frozen, below: part)
            }
            part.path = path
            if part === beam.rim { part.shadowPath = path }
        }
        beam.stableWidth = widths[stable - start]
        beam.stableCount = stable
        if stable >= 48 {
            beam.samples.removeFirst(stable)
            beam.stableCount = 0
            beam.outlines = [CGMutablePath(), CGMutablePath()]
            beam.localContentBox = .null
            beam.layerBounds = .null
            beam.origin = beam.samples[0].cgPoint
            // Drop the duplicated prefix before this transaction is displayed.
            for part in parts { part.path = nil; part.shadowPath = nil }
            drawBeamTail(beam, settings: settings, diameter: diameter, pencil: pencil)
        }
    }

    private func endLaserTouch(fadeBeginTime: CFTimeInterval? = nil) {
        let now = CACurrentMediaTime()
        let sharedBegin = max(now, fadeBeginTime ?? (now + 0.45))
        let isTrailBeam = beam?.isTrail ?? true
        if !crossPageLaserCanvases.isEmpty || !fadingCrossPageLaserCanvases.isEmpty {
            var allPeers = fadingCrossPageLaserCanvases
            for (k, v) in crossPageLaserCanvases { allPeers[k] = v }
            crossPageLaserCanvases.removeAll()
            if isTrailBeam {
                fadingCrossPageLaserCanvases = allPeers
            } else {
                fadingCrossPageLaserCanvases.removeAll()
            }
            for other in allPeers.values {
                other.endExternalLaser(fadeBeginTime: sharedBegin)
            }
        }
        guard let current = beam else {
            if let gpuLaser, gpuLaser.hasActiveContent {
                gpuLaser.endStroke(isTrail: true, fadeBeginTime: sharedBegin)
            }
            return
        }
        beam = nil
        if current.usingMetal {
            gpuLaser?.endStroke(isTrail: current.isTrail, fadeBeginTime: sharedBegin)
            return
        }
        if !current.isTrail {
            current.root.removeFromSuperlayer()
            return
        }
        fadeGeneration &+= 1
        let generation = fadeGeneration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trails.removeAnimation(forKey: "fade")
        trails.opacity = 1
        CATransaction.commit()

        let duration: CFTimeInterval = 1.10
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        isTrailFading = true
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.fadeGeneration == generation else { return }
            self.isTrailFading = false
            self.expires = .greatestFiniteMagnitude
            for tier in self.trailTiers { tier.sublayers = nil }
            self.trails.removeFromSuperlayer()
            self.fadingCrossPageLaserCanvases.removeAll()
        }
        let fade = CABasicAnimation(keyPath:"opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.beginTime = trails.convertTime(sharedBegin, from: nil)
        fade.fillMode = .backwards
        fade.duration = duration
        expires = sharedBegin + duration
        trails.opacity = 0
        trails.add(fade,forKey:"fade")
        CATransaction.commit()
    }

    var toolbarRect: CGRect? {
        guard !isNavigatingWhiteboard, window != nil, selection != nil, !isMovingSelection, !lassoPolygon.isEmpty else { return nil }
        if let shape = selectedSingleShape {
            let rect = StrokeRenderer.shapeCGPath(for:shape).boundingBoxOfPath
            guard !rect.isNull else { return nil }
            return convert(viewRect(fromPage:rect.insetBy(dx:-0.5,dy:-0.5)),to:nil)
        }
        return convert(selectionBox,to:nil)
    }

    private func updateOutline() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let visible = selection != nil && !isDrawingLasso && lassoPolygon.count > 1
        // Keep cross-page selection chrome (frame/knobs/rotation) elevated & unclipped whenever
        // any corner extends beyond this page's bounds; drop back to zPosition 0 once back inside.
        if !isInfiniteWhiteboard && !isDrawingLasso && !isMovingSelection && !cacheExcludingSelection {
            setCrossPageElevation(needsPersistentCrossPageElevation)
        } else if visible, !isInfiniteWhiteboard, needsPersistentCrossPageElevation {
            setCrossPageElevation(true)
        }
        let hasSelectedContent = !(selection?.isEmpty ?? true)
        let keepTranslatingFrame = visible && isMovingSelection && handle == nil
        let shouldShowBoxChrome = visible && (!isMovingSelection || keepTranslatingFrame)
        if !visible || selectedSingleShape != nil || rotatableSingleSelected {
            selectionFrame.isHidden = true
            selectionFrame.path = nil
        }
        knobs.isHidden = !visible
        rotationIcon.isHidden = !visible || !hasSelectedContent
        if shouldShowBoxChrome {
            let box = selectionBox
            let r = 5.5 / zoomRenderScale
            if let shape = selectedSingleShape {
                // Keep rotated OBB geometry for rotation handle, while displaying ONLY clean vertex dots (no connecting frame line).
                if lassoPolygon.count < 4 {
                    lassoPolygon = shapeCorners(shape)
                }
                outline.path = nil
                outline.removeAllAnimations()
                let dots = CGMutablePath()
                let handles = shapeHandlePoints(for: shape).map { viewPoint(fromPage: $0) }
                for p in handles {
                    dots.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                }
                knobs.path = dots
                knobs.strokeColor = UIColor.white.cgColor
                knobs.lineWidth = 1.4 / zoomRenderScale
                rotationIcon.bounds = CGRect(x: 0, y: 0, width: 6 * r, height: 6 * r)
                rotationIcon.position = rotationPoint(box)
                rotationIcon.setAffineTransform(CGAffineTransform(rotationAngle: imageAngle))
                return
            }
            if !rotatableSingleSelected {
                let framePath = CGMutablePath()
                framePath.addLines(between: frameCorners(box))
                framePath.closeSubpath()
                selectionFrame.isHidden = false
                selectionFrame.path = framePath
                selectionFrame.lineWidth = 0.8 / zoomRenderScale
            }
            let dots = CGMutablePath()
            for p in frameCorners(box) {
                dots.addEllipse(in: CGRect(x:p.x-r, y:p.y-r, width:2*r, height:2*r))
            }
            knobs.path = dots
            knobs.strokeColor = UIColor.white.cgColor
            knobs.lineWidth = 1.4 / zoomRenderScale
            rotationIcon.bounds = CGRect(x:0,y:0,width:6*r,height:6*r)
            rotationIcon.position = rotationPoint(box)
            rotationIcon.setAffineTransform(CGAffineTransform(rotationAngle: imageAngle))
        }
        guard lassoPolygon.count > 1 else {
            outline.path = nil
            outline.removeAllAnimations()
            return
        }
        let path = CGMutablePath()
        let first = viewPoint(fromPage: lassoPolygon[0])
        path.move(to: first)
        var previous = first
        for point in lassoPolygon.dropFirst() {
            let next = viewPoint(fromPage: point)
            if rectangleOutline {
                path.addLine(to: next)
            } else {
                path.addQuadCurve(to: CGPoint(x: (previous.x + next.x)/2, y: (previous.y + next.y)/2), control: previous)
            }
            previous = next
        }
        path.addLine(to: previous)
        if !isDrawingLasso { path.closeSubpath() }
        outline.path = path
        let dimOutline = !rectangleOutline && !isDrawingLasso && selection != nil
        outline.strokeColor = selectionTint.withAlphaComponent(dimOutline ? 0.5 : 1).cgColor
        outline.fillColor = nil
        let unit = 1 / zoomRenderScale
        outline.lineWidth = unit
        outline.lineDashPattern = [NSNumber(value: Double(5*unit)), NSNumber(value: Double(3*unit))]
        if outline.animation(forKey: "march") == nil {
            let animation = CABasicAnimation(keyPath: "lineDashPhase")
            animation.fromValue = 0
            animation.toValue = -8 * unit
            animation.duration = 0.48
            animation.repeatCount = .infinity
            outline.add(animation, forKey: "march")
        }
    }

    private func selectionDragScale(for area: CGRect) -> CGFloat {
        let maxEdge = max(max(area.width, area.height), 1)
        let screenScale = window?.screen.scale ?? UIScreen.main.scale
        let liveDensity = isInfiniteWhiteboard
            ? (screenScale * max(scaleX, 0.25))
            : max(surface.contentScaleFactor * scaleX, screenScale * scaleX * zoomRenderScale)
        return max(0.5, min(liveDensity, 4096.0 / maxEdge))
    }

    /// Background pre-warm of both the dragged selection snapshot and the PDF excluded backdrop
    /// right after lasso completion, so Drag #1 starts in <0.5ms with zero double-vision ghosting.
    private func prewarmSelectionDragCaches(for selected: LassoSelection) {
        guard !selected.isEmpty, window != nil, !bounds.isEmpty else { return }
        let area = selected.bounds.insetBy(dx: -18, dy: -18)
        guard area.width > 1, area.height > 1 else { return }
        let snapScale = selectionDragScale(for: area)
        let scaleKey = Int((snapScale * 100).rounded())
        let needSnapshot = !(cachedDragSnapshot?.matches(selected, night: night, layers: layers, scaleKey: scaleKey, areaSize: area.size) ?? false)

        let surfaceArea = surface.bounds
        let surfaceScale = surface.contentScaleFactor
        let canPrewarmBackdrop = !isInfiniteWhiteboard && !isErasing && replayFrame == nil && !directViewportDraw
            && !surfaceArea.isEmpty && surfaceScale > 0.1
        let needBackdrop = canPrewarmBackdrop
            && !(cachedExcludedBackdrop?.matches(selected, night: night, layers: layers, paperStyle: paperStyle, area: surfaceArea, scale: surfaceScale) ?? false)

        guard needSnapshot || needBackdrop else { return }
        selectionPrewarmToken &+= 1
        let token = selectionPrewarmToken

        let selectedContent = PageContent(
            strokes: content.strokes.filter { selected.strokeIDs.contains($0.id) },
            texts: content.texts.filter { selected.textIDs.contains($0.id) },
            images: content.images.filter { selected.imageIDs.contains($0.id) },
            tapes: content.tapes.filter { selected.tapeIDs.contains($0.id) }
        )
        let lyr = layers
        let isNight = night
        let worldRect = visibleWorldRect

        var excludedContent: PageContent?
        if needBackdrop {
            var vis = content
            if inlineText != nil, let id = textModel?.editingText?.id {
                vis.texts = vis.texts.filter { $0.id != id }
            }
            vis.strokes.removeAll { selected.strokeIDs.contains($0.id) }
            vis.texts.removeAll { selected.textIDs.contains($0.id) }
            vis.images.removeAll { selected.imageIDs.contains($0.id) }
            vis.tapes.removeAll { selected.tapeIDs.contains($0.id) }
            excludedContent = vis
        }
        let ox = offsetX, oy = offsetY, sx = scaleX, sy = scaleY
        let pStyle = paperStyle
        let pageRect = CGRect(origin: .zero, size: pageSize)
        let clip = CGRect(origin: pagePoint(from: surfaceArea.origin),
                          size: CGSize(width: surfaceArea.width / max(sx, 0.0001),
                                       height: surfaceArea.height / max(sy, 0.0001)))

        let overflowSlices = crossPageOverflow
        dragPrewarmQueue.async { [weak self] in
            guard let self else { return }
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }

            var builtSnapshot: CGImage?
            if needSnapshot {
                let pxW = max(1, min(4096, Int(ceil(area.width * snapScale))))
                let pxH = max(1, min(4096, Int(ceil(area.height * snapScale))))
                let effSX = CGFloat(pxW) / area.width
                let effSY = CGFloat(pxH) / area.height
                let hasPencil = selectedContent.strokes.contains { $0.tool == .pencil }
                if let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8,
                                       bytesPerRow: pxW * 4, space: space, bitmapInfo: bitmapInfo) {
                    ctx.setAllowsAntialiasing(true)
                    ctx.setShouldAntialias(true)
                    ctx.clear(CGRect(x: 0, y: 0, width: pxW, height: pxH))
                    ctx.translateBy(x: 0, y: CGFloat(pxH))
                    ctx.scaleBy(x: effSX, y: -effSY)
                    ctx.translateBy(x: -area.minX, y: -area.minY)
                    UIGraphicsPushContext(ctx)
                    StrokeRenderer.drawPage(
                        template: .none,
                        content: NightPaper.page(selectedContent, isNight),
                        layers: lyr,
                        in: worldRect,
                        cullRect: area,
                        context: ctx,
                        includeGrain: true,
                        infiniteBoard: true,
                        preferSprites: !hasPencil
                    )
                    UIGraphicsPopContext()
                    builtSnapshot = ctx.makeImage()
                }
                if let snap = builtSnapshot {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.selectionPrewarmToken == token else { return }
                        self.cachedDragSnapshot = CachedDragSnapshot(
                            strokeIDs: selected.strokeIDs,
                            textIDs: selected.textIDs,
                            imageIDs: selected.imageIDs,
                            tapeIDs: selected.tapeIDs,
                            night: isNight,
                            layers: lyr,
                            scaleKey: scaleKey,
                            areaSize: area.size,
                            image: snap
                        )
                    }
                }
            }

            var builtBackdrop: CGImage?
            if needBackdrop, let excludedContent {
                let pxW = max(1, min(4096, Int(ceil(surfaceArea.width * surfaceScale))))
                let pxH = max(1, min(4096, Int(ceil(surfaceArea.height * surfaceScale))))
                let effSX = CGFloat(pxW) / surfaceArea.width
                let effSY = CGFloat(pxH) / surfaceArea.height
                if let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8,
                                       bytesPerRow: pxW * 4, space: space, bitmapInfo: bitmapInfo) {
                    ctx.setAllowsAntialiasing(true)
                    ctx.setShouldAntialias(true)
                    ctx.clear(CGRect(x: 0, y: 0, width: pxW, height: pxH))
                    ctx.translateBy(x: 0, y: CGFloat(pxH))
                    ctx.scaleBy(x: effSX, y: -effSY)
                    ctx.translateBy(x: -surfaceArea.minX, y: -surfaceArea.minY)
                    ctx.translateBy(x: ox, y: oy)
                    ctx.scaleBy(x: sx, y: sy)
                    UIGraphicsPushContext(ctx)
                    StrokeRenderer.drawPage(
                        template: pStyle.template,
                        content: NightPaper.page(excludedContent, isNight),
                        layers: lyr,
                        in: pageRect,
                        cullRect: clip,
                        context: ctx,
                        includeGrain: true,
                        infiniteBoard: false,
                        paperStyle: pStyle,
                        nightPaper: isNight,
                        preferSprites: true
                    )
                    if !overflowSlices.isEmpty {
                        self.drawCrossPageOverflow(overflowSlices, layers: lyr, night: isNight, context: ctx)
                    }
                    UIGraphicsPopContext()
                    builtBackdrop = ctx.makeImage()
                }
            }

            if let builtBackdrop {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.selectionPrewarmToken == token else { return }
                    self.cachedExcludedBackdrop = CachedExcludedBackdrop(
                        strokeIDs: selected.strokeIDs,
                        textIDs: selected.textIDs,
                        imageIDs: selected.imageIDs,
                        tapeIDs: selected.tapeIDs,
                        night: isNight,
                        layers: lyr,
                        paperStyle: pStyle,
                        area: surfaceArea,
                        scale: surfaceScale,
                        image: builtBackdrop
                    )
                }
            }
        }
    }

    private func applyLocalSelectionTransform(_ sel: LassoSelection, by transform: CGAffineTransform, scale: Double, angle: Double) {
        var updated = content
        updated.transformAll(by: transform, scale: scale, angle: angle, selection: sel)
        content = updated
    }

    private func applyLocalSelectionTranslation(_ moved: LassoSelection, dx: Double, dy: Double) {
        applyingLocalSelectionTranslation = true
        defer { applyingLocalSelectionTranslation = false }
        var updated = content
        updated.strokes = updated.strokes.map { stroke in
            guard moved.strokeIDs.contains(stroke.id) else { return stroke }
            var copy = stroke
            copy.points = stroke.points.map {
                var pt = $0; pt.x += dx; pt.y += dy; return pt
            }
            if let spine = stroke.bakedSpine {
                copy.bakedSpine = spine.map { BakedInkNode(x: $0.x + dx, y: $0.y + dy, w: $0.w, a: $0.a) }
            }
            return copy
        }
        updated.texts = updated.texts.map { text in
            guard moved.textIDs.contains(text.id) else { return text }
            var copy = text; copy.x += dx; copy.y += dy; return copy
        }
        updated.images = updated.images.map { image in
            guard moved.imageIDs.contains(image.id) else { return image }
            var copy = image; copy.x += dx; copy.y += dy; return copy
        }
        updated.tapes = updated.tapes.map { tape in
            guard moved.tapeIDs.contains(tape.id) else { return tape }
            var copy = tape
            copy.points = tape.points.map {
                var pt = $0; pt.x += dx; pt.y += dy; return pt
            }
            return copy
        }
        content = updated
    }

    private var prewarmedAlignmentSignature: (strokeCount: Int, imageCount: Int, textCount: Int, tapeCount: Int, selIDsHash: Int)?

    private func prewarmAlignmentIfNeeded(for selected: LassoSelection) {
        var h = Hasher()
        h.combine(selected.strokeIDs)
        h.combine(selected.imageIDs)
        h.combine(selected.textIDs)
        h.combine(selected.tapeIDs)
        let sig = (content.strokes.count, content.images.count, content.texts.count, content.tapes.count, h.finalize())
        if let existing = prewarmedAlignmentSignature, existing == sig {
            return
        }
        prewarmedAlignmentSignature = sig
        alignmentCandidates = collectAlignmentCandidates(excludingSelection: selected)
    }

    @discardableResult
    private func beginDrag(_ selected: LassoSelection, deferRevealIfNoBackdrop: Bool = true) -> Bool {
        selectionCommitState = .none
        forceClearShapePreviewLayer()
        pendingDragReveal = false
        textModel?.isSelectionToolbarVisible = false
        prewarmAlignmentIfNeeded(for: selected)
        lastSnapKeyX = nil
        lastSnapKeyY = nil
        lastSnapAngleDeg = nil
        alignHaptic.prepare()
        let area = selected.bounds.insetBy(dx: -18, dy: -18)
        let snapScale = selectionDragScale(for: area)
        let scaleKey = Int((snapScale * 100).rounded())

        let dragStartTime = CACurrentMediaTime()
        let previewCGImage: CGImage?
        let snapHit: Bool
        if let cached = cachedDragSnapshot,
           cached.matches(selected, night: night, layers: layers, scaleKey: scaleKey, areaSize: area.size) {
            previewCGImage = cached.image
            snapHit = true
        } else {
            snapHit = false
            let format = UIGraphicsImageRendererFormat()
            format.scale = snapScale
            format.preferredRange = .standard
            let preview = UIGraphicsImageRenderer(size: area.size, format: format).image { renderer in
                renderer.cgContext.translateBy(x: -area.minX, y: -area.minY)
                drawSelectionContent(selected, context: renderer.cgContext, cullRect: area)
            }
            previewCGImage = preview.cgImage
            if let cg = previewCGImage {
                cachedDragSnapshot = CachedDragSnapshot(
                    strokeIDs: selected.strokeIDs,
                    textIDs: selected.textIDs,
                    imageIDs: selected.imageIDs,
                    tapeIDs: selected.tapeIDs,
                    night: night,
                    layers: layers,
                    scaleKey: scaleKey,
                    areaSize: area.size,
                    image: cg
                )
            }
        }

        if !selected.strokeIDs.isEmpty {
            gpuInk?.retireStrokes(selected.strokeIDs)
        }
        let matchedBackdrop: CachedExcludedBackdrop? = (!isInfiniteWhiteboard && window != nil && !isErasing
            && replayFrame == nil && !directViewportDraw && pendingInk.isEmpty && (gpuInk?.hasQueuedOrActiveStrokes != true)
            && cachedExcludedBackdrop?.matches(selected, night: night, layers: layers, paperStyle: paperStyle, area: surface.bounds, scale: surface.contentScaleFactor) == true)
            ? cachedExcludedBackdrop : nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let backdrop = matchedBackdrop {
            // Atomically swap in the excluded backdrop in the exact same transaction as dragLayer:
            // eliminates double-vision ghosting and cancels any stale in-flight post-drop render.
            bumpPDFRenderGeneration()
            pdfAsyncRenderInFlight = false
            awaitingAsyncPDFCommit = false
            staticInkLayer.contents = backdrop.image
            staticInkLayer.frame = backdrop.area
            staticInkLayer.contentsScale = backdrop.scale
            staticInkLayer.isHidden = isErasing || replayFrame != nil
            staticInkReady = true
            cachedImage = nil
        }
        setCrossPageElevation(true)
        let shouldDeferReveal = deferRevealIfNoBackdrop && matchedBackdrop == nil && usesMetalWhiteboard
        pendingDragReveal = shouldDeferReveal
        dragLayer.isHidden = shouldDeferReveal
        dragLayer.setAffineTransform(.identity)
        dragLayer.magnificationFilter = .trilinear
        dragLayer.minificationFilter = .trilinear
        dragLayerBasePageArea = area
        dragLayer.frame = viewRect(fromPage: area)
        dragLayer.contents = previewCGImage
        CATransaction.commit()
        let elapsedMS = (CACurrentMediaTime() - dragStartTime) * 1000
        let touchKind = activeTouch?.type == .pencil ? "pencil" : "finger"
        InkDiagnostics.shared.record("sel_drag_begin p\(pageIndex) by=\(touchKind) img=\(selected.imageIDs.count) shp=\(selected.strokeIDs.count) txt=\(selected.textIDs.count) snapHit=\(snapHit) bgHit=\(matchedBackdrop != nil) ms=\(String(format: "%.1f", elapsedMS)) box=(\(Int(selected.bounds.minX)),\(Int(selected.bounds.minY)),\(Int(selected.bounds.width))x\(Int(selected.bounds.height)))")
        return matchedBackdrop != nil
    }

    private func translateDrag(_ delta: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let transform = CGAffineTransform(translationX: delta.x * scaleX, y: delta.y * scaleY)
        let keepPreview = !isMovingSelection && hasDeferredSelectionCommit
        if !keepPreview {
            // Re-anchor `dragLayer` base geometry to the live camera viewport so whiteboard smart
            // auto-scroll moves `dragLayer` 1:1 with `outline`/`selectionFrame` (0.000px drift!).
            if isInfiniteWhiteboard && !dragLayerBasePageArea.isNull && dragLayer.contents != nil {
                let baseRect = viewRect(fromPage: dragLayerBasePageArea)
                dragLayer.bounds = CGRect(origin: .zero, size: baseRect.size)
                dragLayer.position = CGPoint(x: baseRect.midX, y: baseRect.midY)
            }
            dragLayer.setAffineTransform(transform)
        }
        for part in [outline, selectionFrame, knobs, rotationIcon] as [CALayer] {
            part.setAffineTransform(transform)
        }
        if !isMovingSelection && !keepPreview { dragLayer.contents = nil }
        CATransaction.commit()
    }

    private func drawSelectionContent(_ selection: LassoSelection, context: CGContext, cullRect: CGRect? = nil) {
        let selected = PageContent(
            strokes: content.strokes.filter { selection.strokeIDs.contains($0.id) },
            texts: content.texts.filter { selection.textIDs.contains($0.id) },
            images: content.images.filter { selection.imageIDs.contains($0.id) },
            tapes: content.tapes.filter { selection.tapeIDs.contains($0.id) })
        let hasPencil = selected.strokes.contains { $0.tool == .pencil }
        StrokeRenderer.drawPage(template: .none, content: NightPaper.page(selected,night), layers: layers,
                                in: visibleWorldRect,
                                cullRect: cullRect,
                                context: context, includeGrain: true,
                                infiniteBoard: true,
                                preferSprites: !hasPencil)
    }

    private var previewBusy = false
    private var previewRevision = 0

    // Never stretch a previous zoom level. While a padded pan buffer is
    // being prepared, draw the visible vector subset at full resolution.
    private func prepareBoardPreview() {
        guard !previewBusy, window != nil, !isBoardPinching else { return }
        let margin = ceil(min(240,max(bounds.width,bounds.height)*0.16))
        let density = surface.contentScaleFactor
        let world = visibleWorldRect.insetBy(dx:-margin/scaleX,dy:-margin/scaleY)
        let zoom = scaleX, revision = previewRevision
        guard let render = cacheJob(scale:density,margin:margin) else { return }
        previewBusy = true
        DispatchQueue.global(qos:.userInitiated).async { [weak self] in
            let image = render()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.previewBusy = false
                guard self.previewRevision == revision, self.isNavigatingWhiteboard,
                      !self.isBoardPinching, self.scaleX == zoom,
                      world.contains(self.visibleWorldRect) else { return }
                self.navigationImage = image
                self.navigationWorld = world
                self.navigationZoom = zoom
                _ = self.positionNavigationLayer()
            }
        }
    }

    private func renderCache(scale: CGFloat, margin: CGFloat = 0) -> UIImage? {
        cacheJob(scale:scale,margin:margin)?()
    }

    private func cacheJob(scale: CGFloat, margin: CGFloat) -> (() -> UIImage)? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.preferredRange = .standard
        format.scale = scale
        format.opaque = isInfiniteWhiteboard
        let area = surface.bounds.insetBy(dx: -margin, dy: -margin)
        guard !area.isEmpty else { return nil }
        let renderer = UIGraphicsImageRenderer(size: area.size, format: format)
        var visible = content
        if inlineText != nil, let id = textModel?.editingText?.id {
            visible.texts = visible.texts.filter { $0.id != id }
        }
        if let excludedSel = currentExcludedSelection {
            visible.strokes.removeAll { excludedSel.strokeIDs.contains($0.id) }
            visible.texts.removeAll { excludedSel.textIDs.contains($0.id) }
            visible.images.removeAll { excludedSel.imageIDs.contains($0.id) }
            visible.tapes.removeAll { excludedSel.tapeIDs.contains($0.id) }
        }
        let worldRect = visibleWorldRect.insetBy(dx: -margin / scaleX, dy: -margin / scaleY)
        let clip = isInfiniteWhiteboard ? worldRect : CGRect(origin:pagePoint(from:area.origin),
            size:CGSize(width:area.width/scaleX,height:area.height/scaleY))
        if (isInfiniteWhiteboard || visible.strokes.count >= 200), visible.strokes.count >= 24, !cacheExcludingSelection, !isErasing {
            if viewportIndex == nil { viewportIndex = EraseGrid(visible.strokes) }
            if let viewportIndex { visible.strokes = viewportIndex.visible(in:clip.insetBy(dx:-80,dy:-80)) }
        }
        let pStyle = paperStyle
        let overflowSlices = crossPageOverflow
        return { [weak self, offsetX,offsetY,scaleX,scaleY,pStyle,layers,isInfiniteWhiteboard,night,overflowSlices] in
            renderer.image { rendererContext in
                let context = rendererContext.cgContext
                context.translateBy(x: -area.minX, y: -area.minY)
                if isInfiniteWhiteboard {
                    let bgColor: UIColor = night ? .black : (pStyle.isDefaultWhiteBackground ? .white : UIColor(hex: pStyle.backgroundHex))
                    bgColor.setFill()
                    context.fill(area)
                }
                context.translateBy(x: offsetX, y: offsetY)
                context.scaleBy(x: scaleX, y: scaleY)
                StrokeRenderer.drawPage(
                    template: pStyle.template,
                    content: NightPaper.page(visible,night),
                    layers: layers,
                    in: worldRect,
                    cullRect: clip,
                    context: context, includeGrain: true, infiniteBoard:isInfiniteWhiteboard,
                    paperStyle: pStyle,
                    nightPaper: night
                )
                if !isInfiniteWhiteboard && !overflowSlices.isEmpty {
                    self?.drawCrossPageOverflow(overflowSlices, layers: layers, night: night, context: context)
                }
            }
        }
    }

    private var pendingInk: [(InkStroke, CGRect)] = []
    private var appendingInk = false
    private var inkDamage: CGRect = .null

    private func damage(_ points: ArraySlice<InkPoint>, width: Double) -> CGRect {
        let pad = lockedTool == .pencil ? 3 + width * scaleX * 1.5 : max(8, width * scaleX * 4.8)
        return points.reduce(CGRect.null) { area, point in
            area.union(CGRect(origin: viewPoint(fromPage: point.cgPoint), size: .zero))
        }.insetBy(dx: -pad, dy: -pad)
    }

    private struct StrokePathTrace {
        var tool: String = ""
        var captured: Bool = false
        var winInScreen: CGRect = .zero
        var screenBounds: CGRect = .zero
        var screenScale: CGFloat = 1
        var cvsInWin: CGRect = .zero
        var bounds: CGRect = .zero
        var zoom: CGFloat = 1
        var cam: CGPoint = .zero
        var raw0View: CGPoint = .zero
        var raw0World: CGPoint = .zero
        var filt0World: CGPoint?
        var moveCount: Int = 0
        var maxPredCount: Int = 0
        var liftAction: String = "none"
        var downGPUFrame: CGRect = .zero
        var downGPUDraw: CGSize = .zero
        var downGPUOpaque: Bool = false
        var downGPUSync: Bool = false
        var downGPUTx: SIMD4<Float> = .zero
        var lastMoveRawWorld: CGPoint?
        var lastMoveFiltWorld: CGPoint?
        var liftStartAt: CFTimeInterval = 0
    }
    private var activePathTrace: StrokePathTrace?

    private static func fmtRect(_ r: CGRect) -> String {
        String(format: "(%.2f,%.2f,%.2f,%.2f)", r.minX, r.minY, r.width, r.height)
    }
    private static func fmtSize(_ s: CGSize) -> String {
        String(format: "(%.0f,%.0f)", s.width, s.height)
    }
    private static func fmtPt(_ p: CGPoint) -> String {
        String(format: "(%.3f,%.3f)", p.x, p.y)
    }
    private static func fmtTx(_ t: SIMD4<Float>) -> String {
        String(format: "(%.6f,%.6f,%.6f,%.6f)", t.x, t.y, t.z, t.w)
    }

    private func commitStrokeLocally(_ stroke: InkStroke) {
        if let grid = viewportIndex {
            grid.append(stroke)
        }
        let sealedOnGPU: Bool = {
            guard usingGPU, let gpu = gpuInk else { return false }
            let area = usesMetalWhiteboard ? bounds : (surface.bounds.isEmpty ? bounds : surface.bounds)
            let density = usesMetalWhiteboard ? (window?.screen.scale ?? UIScreen.main.scale) : surface.contentScaleFactor
            let strokeOpacity = CGFloat(layers.first(where: { $0.id == (stroke.layerID ?? activeLayerID) })?.opacity ?? 1.0)
            return gpu.sealActiveStroke(
                id: stroke.id,
                finalStroke: NightPaper.stroke(stroke, night),
                area: area,
                density: density,
                origin: CGPoint(x: offsetX, y: offsetY),
                sx: scaleX,
                sy: scaleY,
                layerOpacity: strokeOpacity,
                syncWithTransaction: usesMetalWhiteboard
            )
        }()
        if sealedOnGPU {
            usingGPU = false
        }
        if usesMetalWhiteboard {
            var pathTrace = activePathTrace
            activePathTrace = nil
            if var tr = pathTrace {
                let sealSummary = gpuInk?.debugGeometrySummary()
                let firstPt = stroke.points.first?.cgPoint ?? .zero
                let lastPt = stroke.points.last?.cgPoint ?? .zero
                let rawLast = lastRawPoint?.cgPoint ?? lastPt
                let sp0 = stroke.bakedSpine?.first
                let spN = stroke.bakedSpine?.last
                let sp0Str = sp0.map { String(format: "(%.3f,%.3f,w=%.2f)", $0.x, $0.y, $0.w) } ?? "nil"
                let spNStr = spN.map { String(format: "(%.3f,%.3f,w=%.2f)", $0.x, $0.y, $0.w) } ?? "nil"
                let sealTx = sealSummary.map { Self.fmtTx($0.tx) } ?? "nil"
                let sealDraw = sealSummary.map { Self.fmtSize($0.drawable) } ?? "nil"
                InkDiagnostics.shared.record(
                    "wb_path_down tool=\(tr.tool) cap=\(tr.captured ? 1 : 0) win=\(Self.fmtRect(tr.winInScreen)) scr=\(Self.fmtSize(tr.screenBounds.size))@\(String(format: "%.1f", tr.screenScale)) cvsWin=\(Self.fmtRect(tr.cvsInWin)) b=\(Self.fmtSize(tr.bounds.size)) zoom=\(String(format: "%.3f", tr.zoom)) cam=\(Self.fmtPt(tr.cam)) raw0=\(Self.fmtPt(tr.raw0View))->\(Self.fmtPt(tr.raw0World)) filt0=\(tr.filt0World.map(Self.fmtPt) ?? "nil") gpuF=\(Self.fmtRect(tr.downGPUFrame)) gpuD=\(Self.fmtSize(tr.downGPUDraw)) op=\(tr.downGPUOpaque ? 1 : 0) sync=\(tr.downGPUSync ? 1 : 0) gpuTx=\(Self.fmtTx(tr.downGPUTx))"
                )
                InkDiagnostics.shared.record(
                    "wb_path_lift tool=\(tr.tool) moves=\(tr.moveCount) n=\(stroke.points.count) maxPred=\(tr.maxPredCount) lift=\(tr.liftAction) moveFiltLast=\(tr.lastMoveFiltWorld.map(Self.fmtPt) ?? "nil") rawLast=\(Self.fmtPt(rawLast)) pt0=\(Self.fmtPt(firstPt)) ptN=\(Self.fmtPt(lastPt)) spine0=\(sp0Str) spineN=\(spNStr) sealed=\(sealedOnGPU ? 1 : 0) sealD=\(sealDraw) sealTx=\(sealTx)"
                )
                tr.liftStartAt = CACurrentMediaTime()
                pathTrace = tr
            }
            appendingInk = true
            content.strokes.append(stroke)
            appendingInk = false
            livePoints = []
            let committedID = stroke.id
            if sealedOnGPU {
                awaitingMetalHandoff = true
                awaitingSurfaceHandoff = false
                handoffCPUStroke = nil
                let sealTxVec = gpuInk?.currentTransformVec ?? .zero
                let sealDrawSize = gpuInk?.debugGeometrySummary().drawable ?? .zero
                let sealFrame = gpuInk?.frame ?? .zero
                renderMetalWhiteboard { [weak self] in
                    guard let self else { return }
                    if let tr = pathTrace, let wb = self.metalBoard?.debugGeometrySummary() {
                        let dtMs = (CACurrentMediaTime() - tr.liftStartAt) * 1000.0
                        let txDiff = max(
                            max(abs(sealTxVec.x - wb.tx.x), abs(sealTxVec.y - wb.tx.y)),
                            max(abs(sealTxVec.z - wb.tx.z), abs(sealTxVec.w - wb.tx.w))
                        )
                        InkDiagnostics.shared.record(
                            "wb_path_handoff tool=\(tr.tool) dt_ms=\(String(format: "%.2f", dtMs)) wbF=\(Self.fmtRect(wb.frame)) wbD=\(Self.fmtSize(wb.drawable)) wbOp=\(wb.opaque ? 1 : 0) wbFB=\(wb.fbOnly ? 1 : 0) wbTx=\(Self.fmtTx(wb.tx)) txDiff=\(String(format: "%.6f", txDiff)) drawDelta=(\(Int(wb.drawable.width - sealDrawSize.width)),\(Int(wb.drawable.height - sealDrawSize.height))) frameDelta=(\(String(format: "%.2f", wb.frame.minX - sealFrame.minX)),\(String(format: "%.2f", wb.frame.minY - sealFrame.minY)))"
                        )
                    }
                    self.gpuInk?.retireStrokes([committedID], syncWithTransaction: true)
                    if self.gpuInk?.hasQueuedOrActiveStrokes != true {
                        self.awaitingMetalHandoff = false
                    }
                }
            } else {
                gpuHandoffToken &+= 1
                let token = gpuHandoffToken
                awaitingMetalHandoff = false
                awaitingSurfaceHandoff = true
                handoffCPUStroke = stroke
                renderMetalWhiteboard { [weak self] in
                    guard let self, self.gpuHandoffToken == token else { return }
                    self.awaitingSurfaceHandoff = false
                    self.handoffCPUStroke = nil
                    if self.livePoints.isEmpty && !self.surface.isHidden {
                        self.surface.isHidden = true
                        self.surface.layer.contents = nil
                    }
                }
            }
            return
        }
        // Scheme 1 (Persistent Per-Stroke GPU Queue) on PDF pages: keep GPU-sealed strokes live on `gpuInk`
        // while `staticInkLayer` bakes asynchronously off-main — zero `displayIfNeeded()` stall and zero <16ms flash!
        if sealedOnGPU && !isInfiniteWhiteboard && window != nil && !isErasing && replayFrame == nil && !directViewportDraw {
            previewRevision &+= 1
            lastBoardPreview = nil
            if pendingInk.isEmpty { inkDamage = .null }
            appendingInk = true
            content.strokes.append(stroke)
            appendingInk = false
            scheduleAsyncPDFInkRender()
            return
        }
        let topLayer = layers.last(where: { $0.visible }) ?? layers.first
        func overlapsForeground() -> Bool {
            if stroke.tool != .highlighter && content.images.isEmpty && content.texts.isEmpty && content.tapes.isEmpty { return false }
            let box = InkGeometry.strokeBounds(stroke).insetBy(dx: -4,dy: -4)
            if content.images.contains(where: { $0.aboveContent == true }) { return true }
            if content.texts.contains(where: { StrokeRenderer.actualTextRect($0).intersects(box) }) { return true }
            if content.tapes.contains(where: { tape in
                InkGeometry.bounds(of: tape.points.map(\.cgPoint)).insetBy(dx: -tape.width,dy: -tape.width).intersects(box)
            }) { return true }
            guard stroke.tool == .highlighter else { return false }
            return content.strokes.contains {
                $0.tool != .highlighter && InkGeometry.strokeBounds($0).intersects(box)
            }
        }
        let hasStaticBacking = (!isInfiniteWhiteboard && staticInkReady && !staticInkLayer.isHidden)
            || (cachedImage != nil && cachedBoundsSize == bounds.size)
        let canIncrementalComposite = hasStaticBacking
            && !content.ranked && pendingInk.count < 48
            && !overlapsForeground()
            && (topLayer == nil || (topLayer!.id == (stroke.layerID ?? layers.first?.id) && abs(topLayer!.opacity - 1.0) < 0.001))

        previewRevision &+= 1
        lastBoardPreview = nil
        // Evict ONLY the 1-2 board tiles intersecting this stroke instead of wiping all tiles (~104ms -> <2ms)!
        invalidateBoardTiles(in: InkGeometry.strokeBounds(stroke).insetBy(dx: -8, dy: -8))
        if canIncrementalComposite {
            let area = damage(stroke.points[...], width: stroke.baseWidth)
            pendingInk.append((stroke, area))
            appendingInk = true
            content.strokes.append(stroke)
            appendingInk = false
            requestInkDisplay(area.union(inkDamage))
            if !isInfiniteWhiteboard && pendingInk.count >= 24 {
                scheduleAsyncPDFInkRender()
            }
        } else {
            // ALWAYS retain the finished stroke in `pendingInk` on PDF pages (even while `staticInkLayer` is
            // rebuilding asynchronously) so rapid consecutive strokes NEVER clear `gpuInk` before `surface`
            // or `staticInkLayer` displays the preceding stroke!
            if !isInfiniteWhiteboard && replayFrame == nil && !directViewportDraw {
                let area = damage(stroke.points[...], width: stroke.baseWidth)
                pendingInk.append((stroke, area))
                requestInkDisplay(area.union(inkDamage))
            } else if !isInfiniteWhiteboard && usingGPU {
                awaitingAsyncPDFCommit = true
            }
            content.strokes.append(stroke)
        }
    }

    func isEditable(_ layerID: UUID?) -> Bool {
        guard let active = layers.first(where: { $0.id == activeLayerID }) ?? layers.last else {
            return true
        }
        guard active.visible && !active.locked else { return false }
        guard let resolved = layers.first(where: { $0.id == layerID }) ?? layers.first else {
            return false
        }
        return resolved.id == active.id
    }

    // MARK: Touch handling

    private func accepts(_ touch: UITouch, settings: ToolSettings) -> Bool {
        switch touch.type {
        case .pencil:
            return true
        case .direct:
            if settings.fingerDrawing || settings.selectedTool == .text { return true }
            // Allow finger drag on any active selection (shape vertex handles, rotation, move) regardless of tool!
            if selection != nil {
                let pt = pagePoint(from: touch.location(in: self))
                if hitShapeVertexIndex(at: pt) != nil || hitTestsActiveSelection(pt) { return true }
            }
            return false
        default:
            return false
        }
    }

    private func recordPencilStartIfNeeded(_ touch: UITouch) {
        if touch.type == .pencil {
            activeTouchIsPencil = true
            startPencilUpdates()
            Self.activePencils.add(touch)
            Self.lastPencilActivityUptime = ProcessInfo.processInfo.systemUptime
            onPencilActivity?()
        } else {
            activeTouchIsPencil = false
        }
    }

    private func recordPencilEndIfNeeded() {
        if activeTouchIsPencil {
            activeTouchIsPencil = false
            stopPencilUpdates()
            if let activeTouch { Self.activePencils.remove(activeTouch) }
            Self.lastPencilActivityUptime = ProcessInfo.processInfo.systemUptime
            onPencilActivity?()
        }
    }

    private var snapTimer: Timer?
    private var snapAnchor: CGPoint?
    private var snapOriginal: [InkPoint] = []
    private var snapPreview: InkStroke?

    private func armSnap(at point: CGPoint) {
        if let old = snapAnchor, hypot(old.x-point.x, old.y-point.y) * scaleX * zoomRenderScale < 3 { return }
        snapAnchor = point
        if let timer = snapTimer {
            timer.fireDate = Date(timeIntervalSinceNow: 0.45)
            return
        }
        let timer = Timer(timeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.snapTimer = nil
                guard self.activeTouch != nil, let tool = self.lockedTool, (tool.isDrawingTool || tool == .tape) else { return }
                if tool == .tape {
                    self.recognizeTapeHold()
                } else {
                    self.recognizeHold(tool: tool)
                }
            }
        }
        timer.fireDate = Date(timeIntervalSinceNow: 0.45)
        snapTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func recognizeTapeHold() {
        let settings = settingsProvider()
        guard tapePoints.count >= 3 else { return }
        guard let (kind, rawVertices) = InkGeometry.recognizedShape(from: tapePoints.map(\.cgPoint), roundedCorners: true),
              kind == .line ? !UserDefaults.standard.bool(forKey: "noStraight") : settings.shapeSnapEnabled else { return }

        var vertices = rawVertices
        if (kind == .line || kind == .arrow), let start = vertices.first, let end = vertices.last {
            alignHaptic.prepare()
            let aligned = AlignmentGuideEngine.snapDetectedLineEndpoint(from: start, to: end, lockedAxis: nil, initialHold: true)
            if aligned.lockedAxis != nil {
                vertices = [start, aligned.point]
                snapLineLockedAxis = aligned.lockedAxis
                renderAlignmentGuides(aligned.guide.map { [$0] } ?? [])
            } else {
                snapLineLockedAxis = nil
            }
        } else {
            snapLineLockedAxis = nil
        }

        let usedPencil = tapePoints.contains { $0.pressure > 0.75 || abs($0.azimuth) > 1e-4 }
        let avgAzimuth: Double = {
            guard usedPencil else { return 0 }
            let sx = tapePoints.reduce(0.0) { $0 + cos($1.azimuth) }
            let sy = tapePoints.reduce(0.0) { $0 + sin($1.azimuth) }
            return atan2(sy, sx)
        }()
        let avgAltitude = tapePoints.reduce(0.0) { $0 + $1.altitude } / Double(tapePoints.count)
        let isClosedShape = (kind != .line && kind != .arrow)
        let snappedPts = vertices.map {
            InkPoint(
                x: Double($0.x),
                y: Double($0.y),
                pressure: usedPencil ? 1.0 : 0.5,
                altitude: avgAltitude,
                azimuth: avgAzimuth,
                time: 0
            )
        }
        tapeSnapPreview = TapeAnnotation(
            points: snappedPts,
            width: settings.width(for: .tape),
            colorHex: settings.colorHex(for: .tape),
            layerID: activeLayerID,
            shapeKind: kind,
            isFilledShape: isClosedShape
        )
        pencilPulse(completed: true)
        if usesMetalWhiteboard && surface.isHidden {
            surface.isHidden = false
        }
        syncLiveCrossPageTapeSpillover(settings: settings)
        requestInkDisplay()
    }

    /// Synchronizes live drawing OR hold-snapped shape preview (`snapPreview`) onto ALL adjacent PDF pages
    /// so cross-page strokes and recognized shapes update simultaneously on both pages in real time!
    private func syncLiveCrossPageSpillover(settings: ToolSettings) {
        guard !isInfiniteWhiteboard else { return }
        let tool = lockedTool ?? settings.selectedTool
        // O(1) page-interior fast-exit: skip projecting all stroke points to neighbor PDF pages
        // whenever the stroke stays comfortably inside the current page's margins.
        if snapPreview == nil && crossPageCanvases.isEmpty && !liveWorldBounds.isNull {
            let margin = max(16.0, CGFloat(settings.width(for: tool)) + 12.0)
            let pageRect = CGRect(origin: .zero, size: pageSize)
            if pageRect.contains(liveWorldBounds.insetBy(dx: -margin, dy: -margin)) {
                return
            }
        }
        let activeStroke: InkStroke?
        if let snapped = snapPreview {
            activeStroke = snapped
        } else if !livePoints.isEmpty && tool.isDrawingTool {
            activeStroke = makeStroke(points: livePoints, tool: tool, settings: settings)
        } else {
            activeStroke = nil
        }
        guard let stroke = activeStroke, !stroke.points.isEmpty else { return }

        var candidates = crossPageCanvases
        if let neighbors = onCrossPageNeighbors?(self) {
            for nb in neighbors where nb.pageIndex != pageIndex {
                candidates[nb.pageIndex] = nb
            }
        }
        guard !candidates.isEmpty else { return }
        let pad = max(4.0, stroke.baseWidth)
        for (targetPage, targetCanvas) in candidates {
            let projected = projectedPoints(from: stroke.points, into: targetCanvas)
            let box = InkGeometry.bounds(of: projected.map(\.cgPoint)).insetBy(dx: -pad, dy: -pad)
            let targetRect = CGRect(origin: .zero, size: targetCanvas.pageSize)
            if box.intersects(targetRect) {
                crossPageCanvases[targetPage] = targetCanvas
                var spill = stroke
                spill.points = projected
                spill.bakedSpine = nil
                targetCanvas.setSpilloverStroke(spill)
            } else if crossPageCanvases[targetPage] != nil {
                crossPageCanvases.removeValue(forKey: targetPage)
                targetCanvas.clearSpilloverPreview()
            }
        }
    }

    private func syncLiveCrossPageTapeSpillover(settings: ToolSettings) {
        guard !isInfiniteWhiteboard else { return }
        let activeTape: TapeAnnotation? = tapeSnapPreview ?? (tapePoints.count > 1 ? TapeAnnotation(
            id: liveTapeID,
            points: tapePoints,
            width: settings.width(for: .tape),
            colorHex: settings.colorHex(for: .tape),
            layerID: activeLayerID
        ) : nil)
        guard let tape = activeTape, tape.points.count > 1 else { return }
        var candidates = crossPageTapeCanvases
        if let neighbors = onCrossPageNeighbors?(self) {
            for nb in neighbors where nb.pageIndex != pageIndex {
                candidates[nb.pageIndex] = nb
            }
        }
        guard !candidates.isEmpty else { return }
        let pad = max(8.0, tape.width * 0.85)
        for (targetPage, targetCanvas) in candidates {
            let projected = projectedPoints(from: tape.points, into: targetCanvas)
            let box = InkGeometry.bounds(of: projected.map(\.cgPoint)).insetBy(dx: -pad, dy: -pad)
            let targetRect = CGRect(origin: .zero, size: targetCanvas.pageSize)
            if box.intersects(targetRect) {
                crossPageTapeCanvases[targetPage] = targetCanvas
                var spill = tape
                spill.points = projected
                targetCanvas.setSpilloverTape(spill)
            } else if crossPageTapeCanvases[targetPage] != nil {
                crossPageTapeCanvases.removeValue(forKey: targetPage)
                targetCanvas.setSpilloverTape(nil)
            }
        }
    }

    private func recognizeHold(tool: ToolKind) {
        let settings = settingsProvider()
        guard let recognized = InkGeometry.recognizedShapeDetailed(from: livePoints.map(\.cgPoint)),
              recognized.kind == .line ? !UserDefaults.standard.bool(forKey:"noStraight") : settings.shapeSnapEnabled else { return }
        let kind = recognized.kind
        var vertices = recognized.points
        if (kind == .line || kind == .arrow), let start = vertices.first, let end = vertices.last {
            alignHaptic.prepare()
            let aligned = AlignmentGuideEngine.snapDetectedLineEndpoint(from: start, to: end, lockedAxis: nil, initialHold: true)
            if aligned.lockedAxis != nil {
                vertices = InkGeometry.shapePoints(kind: kind, from: start, to: aligned.point)
                snapLineLockedAxis = aligned.lockedAxis
            } else {
                snapLineLockedAxis = nil
            }
        } else {
            snapLineLockedAxis = nil
        }
        let pressure = livePoints.reduce(0.0) { $0 + $1.pressure } / Double(livePoints.count)
        let avgAltitude = livePoints.reduce(0.0) { $0 + $1.altitude } / Double(max(1, livePoints.count))
        snapOriginal = vertices.map { InkPoint(x: $0.x,y: $0.y,pressure: pressure,altitude: avgAltitude,azimuth: 0,time: 0) }
        var stroke = makeStroke(points: snapOriginal, tool: tool, settings: settings)
        stroke.shapeKind = kind
        stroke.shapeRoundedCorners = false
        stroke.curveConicWeight = recognized.conicWeight
        if let c1 = recognized.c1 {
            stroke.curveControl1 = InkPoint(x: c1.x, y: c1.y, pressure: pressure, altitude: avgAltitude, azimuth: 0, time: 0)
        }
        if let c2 = recognized.c2 {
            stroke.curveControl2 = InkPoint(x: c2.x, y: c2.y, pressure: pressure, altitude: avgAltitude, azimuth: 0, time: 0)
        }
        // Immediately clear raw Metal live ink AND pending estimated updates so the pre-snap stroke
        // vanishes on the EXACT same frame the recognized shape appears (never lingering until lift!).
        estimatedPointIndices.removeAll(keepingCapacity: true)
        gpuInk?.cancelActiveStroke()
        usingGPU = false
        if kind == .line, !isInfiniteWhiteboard, let start = vertices.first, let end = vertices.last {
            let inches = hypot(end.x-start.x,end.y-start.y)/72
            textModel?.showGestureToast(UserDefaults.standard.bool(forKey:"inchRuler") ?
                String(format:"%.2f 英寸",inches) : String(format:"%.2f 厘米",inches*2.54))
        }
        pencilPulse(completed:true)
        snapPreview = stroke
        predictions = []
        predictionBridgeCount = 0
        if usesMetalWhiteboard {
            if tool == .pencil {
                renderShapePreviewLayer(stroke: nil)
                if surface.isHidden { surface.isHidden = false }
                surface.setNeedsDisplay()
            } else {
                renderShapePreviewLayer(stroke: stroke)
            }
            return
        }
        inkDamage = inkDamage.union(damage(snapOriginal[...], width: stroke.baseWidth))
        syncLiveCrossPageSpillover(settings: settings)
        requestInkDisplay(inkDamage)
    }

    private func resizeSnap(to point: CGPoint) {
        guard let anchor = snapAnchor, var stroke = snapPreview, let start = snapOriginal.first?.cgPoint else { return }
        let delta = CGPoint(x: point.x-anchor.x,y: point.y-anchor.y)
        if hypot(delta.x,delta.y) * scaleX * zoomRenderScale < 3 { stroke.points = snapOriginal }
        else if let kind = stroke.shapeKind, kind == .line || kind == .arrow {
            let previousAxis = snapLineLockedAxis
            let aligned = AlignmentGuideEngine.snapDetectedLineEndpoint(from: start, to: point, lockedAxis: previousAxis)
            snapLineLockedAxis = aligned.lockedAxis
            if aligned.lockedAxis != nil && aligned.lockedAxis != previousAxis {
                if activeTouch?.type == .pencil {
                    pencilPulse(completed: false)
                } else {
                    alignHaptic.selectionChanged()
                }
            }
            let vertices = InkGeometry.shapePoints(kind: kind, from: start, to: aligned.point)
            stroke.points = zip(snapOriginal, vertices).map { sample, vertex in
                var result = sample
                result.x = vertex.x
                result.y = vertex.y
                return result
            }
        } else if stroke.shapeKind == .curve, let origEnd = snapOriginal.last?.cgPoint {
            // Smoothly stretch & rotate the detected curve (parabola / hyperbola conic / cubic S-curve) from `start` to `point`.
            let odx = origEnd.x - start.x, ody = origEnd.y - start.y
            let origLen = max(1, hypot(odx, ody))
            let ndx = point.x - start.x, ndy = point.y - start.y
            let newLen = max(1, hypot(ndx, ndy))
            let u0x = odx / origLen, u0y = ody / origLen
            let n0x = -u0y, n0y = u0x
            let u1x = ndx / newLen, u1y = ndy / newLen
            let n1x = -u1y, n1y = u1x
            func mapCurvePt(_ p: CGPoint) -> CGPoint {
                let rx = p.x - start.x, ry = p.y - start.y
                let along = (rx * u0x + ry * u0y) / origLen
                let across = (rx * n0x + ry * n0y) / origLen
                return CGPoint(x: start.x + u1x * (along * newLen) + n1x * (across * newLen),
                               y: start.y + u1y * (along * newLen) + n1y * (across * newLen))
            }
            let templateP = snapOriginal[0]
            let vertices: [CGPoint]
            if let oc1 = stroke.curveControl1?.cgPoint, let oc2 = stroke.curveControl2?.cgPoint {
                let nc1 = mapCurvePt(oc1), nc2 = mapCurvePt(oc2)
                vertices = InkGeometry.cubicCurvePoints(from: start, c1: nc1, c2: nc2, to: point, steps: max(10, snapOriginal.count - 1))
            } else {
                let origMid = snapOriginal[snapOriginal.count / 2].cgPoint
                let newMid = mapCurvePt(origMid)
                let w = CGFloat(stroke.curveConicWeight ?? 1.0)
                vertices = InkGeometry.rationalCurvePoints(from: start, through: newMid, to: point, weight: w, steps: max(10, snapOriginal.count - 1))
            }
            stroke.points = vertices.map { InkPoint(x: $0.x, y: $0.y, pressure: templateP.pressure, altitude: templateP.altitude, azimuth: 0, time: 0) }
        } else {
            let box = InkGeometry.bounds(of: snapOriginal.map(\.cgPoint))
            let center = CGPoint(x: box.midX,y: box.midY)
            let radius = max(1,hypot(anchor.x-center.x,anchor.y-center.y))
            let factor = min(12,max(0.08,hypot(point.x-center.x,point.y-center.y)/radius))
            stroke.points = snapOriginal.map { sample in
                var result = sample
                result.x = center.x + (sample.x-center.x)*factor
                result.y = center.y + (sample.y-center.y)*factor
                return result
            }
        }
        let previous = damage(snapPreview!.points[...], width: stroke.baseWidth)
        snapPreview = stroke
        if usesMetalWhiteboard {
            if stroke.tool == .pencil {
                renderShapePreviewLayer(stroke: nil)
                if surface.isHidden { surface.isHidden = false }
                surface.setNeedsDisplay()
            } else {
                renderShapePreviewLayer(stroke: stroke)
            }
            return
        }
        let area = previous.union(damage(stroke.points[...], width: stroke.baseWidth))
        inkDamage = inkDamage.union(area)
        syncLiveCrossPageSpillover(settings: settingsProvider())
        requestInkDisplay(area)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        onPaneActivated?()
        if let activeCanvas = Self.activePasteCanvas, let button = activeCanvas.pasteButton {
            let tappedPaste = (activeCanvas === self) && touches.contains { button.bounds.insetBy(dx: -4, dy: -4).contains($0.location(in: button)) }
            if !tappedPaste { activeCanvas.dismissPaste(suppressNextTap: true) }
        }
        if let editor = inlineText {
            if activeTextBoxMenuCount > 0 || CACurrentMediaTime() < suppressTextBarDismissUntil { return }
            if let loc = touches.first?.location(in: self) {
                if let panel = textBackdrop, !panel.isHidden, panel.frame.insetBy(dx: -4, dy: -4).contains(loc) { return }
                if editorControls.contains(where: { !$0.isHidden && $0.frame.insetBy(dx: -6, dy: -6).contains(loc) }) { return }
                if editor.frame.contains(loc) {
                    if textActionBarHidden {
                        textActionBarHidden = false
                        positionText(editor)
                        installTextBarDismissWatcher()
                    }
                    return
                }
            }
            let allTouchCount = event?.allTouches?.count ?? touches.count
            if let directTouch = touches.first(where: { $0.type == .direct }) {
                // Keep keyboard & drag handles open while scrolling/pinching; only hide action bar.
                // Defer resignation to touchesEnded ONLY if this turns out to be a genuine static tap.
                hideTextActionBar()
                if allTouchCount <= 1 && touches.count <= 1 {
                    pendingTextDismissTouch = directTouch
                    pendingTextDismissStartWin = directTouch.location(in: window)
                } else {
                    pendingTextDismissTouch = nil
                }
                return
            }
            pendingTextDismissTouch = nil
            dismissedTextAt = CACurrentMediaTime()
            editor.resignFirstResponder()
            return
        }
        let settings = settingsProvider()
        if let active = activeTouch {
            if active.phase == .ended || active.phase == .cancelled || active.window == nil {
                InkDiagnostics.shared.record("sel_drag_cancel p\(pageIndex) reason=stale_touch")
                touchesCancelled([active], with: nil)
            } else if active.type == .direct && lockedTool == .lasso && isMovingSelection && !cacheExcludingSelection
                        && touches.contains(where: { $0 !== active && $0.type == .direct }) {
                InkDiagnostics.shared.record("sel_drag_cancel p\(pageIndex) reason=multitouch_pinch")
                touchesCancelled([active], with: nil)
                return
            }
        }
        guard activeTouch == nil else { return }

        // Intercept finger or Apple Pencil (in Text tool) drag on active native PDF text selection grab handles!
        if let handleTouch = touches.first(where: { $0.type == .direct || (settings.selectedTool == .text && $0.type == .pencil) }),
           let handleIdx = hitPDFSelectionHandle(at: handleTouch.location(in: self)) {
            activeTouch = handleTouch
            lockedTool = .text
            activePDFTextDragMode = handleIdx
            if handleTouch.type == .pencil {
                recordPencilStartIfNeeded(handleTouch)
                onTouchActiveChanged?(true)
            }
            onSelectionDragActiveChanged?(true)
            return
        }

        // Intercept touches on an active selection's vertex handle / rotation handle / body
        // even when fingerDrawing is off or the current tool is a brush/.hand/.shape/.text!
        let selectionTouch = touches.first(where: { $0.type == .direct || $0.type == .pencil })
        if let touch = selectionTouch, selection != nil {
            let pt = pagePoint(from: touch.location(in: self))
            let allowQuickConnect = (touch.type == .pencil && settings.selectedTool == .shape && settings.shapeKind.isConnectorTool
                && !(selectedSingleShape?.shapeKind?.isConnectorTool == true))
            let isNonBrush = (touch.type == .direct || !settings.selectedTool.isDrawingTool) && !allowQuickConnect
            if isNonBrush {
                if let vIdx = hitShapeVertexIndex(at: pt), let shape = selectedSingleShape {
                    activeTouch = touch
                    lockedTool = .lasso
                    activeShapeVertexIndex = vIdx
                    editShapeLineLockedAxis = nil
                    editingShapeBase = shape
                    editingShapeUpdatedStroke = shape
                    editingShapePoints = shape.points
                    connectorTargetsCache = []
                    clearConnectorAnchorOverlay()
                    editingShapeInitialBounds = InkGeometry.bounds(of: shape.points.map(\.cgPoint))
                    deferShapePreviewClear = false
                    if let sel = selection {
                        let effective = effectiveSelection(for: sel)
                        activeDragEffectiveSelection = effective
                        let companions = (textModel?.shouldSuppressOverlaidCompanions(for: sel) == true) ? LassoSelection(pageIndex: pageIndex) : content.overlaidCompanions(for: sel, editableLayerIDs: editableLayerIDSet, defaultLayerID: layers.first?.id)
                        if !companions.isEmpty {
                            var compSel = companions
                            compSel.bounds = editingShapeInitialBounds
                            _ = beginDrag(compSel)
                        }
                    }
                    cacheExcludingSelection = true
                    onSelectionDragActiveChanged?(true)
                    if usesMetalWhiteboard {
                        // Atomic GPU handoff: hide the committed Metal shape and reveal `shapePreviewLayer`
                        // in the exact same CoreAnimation transaction so drag-begin has ZERO ghost/flicker!
                        pendingShapePreviewReveal = true
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        shapePreviewLayer.isHidden = true
                        CATransaction.commit()
                        renderShapePreviewLayer(stroke: shape)
                        renderMetalWhiteboard { [weak self] in
                            guard let self, self.activeShapeVertexIndex != nil else { return }
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            if self.pendingShapePreviewReveal {
                                self.pendingShapePreviewReveal = false
                                self.shapePreviewLayer.isHidden = false
                            }
                            if self.pendingDragReveal {
                                self.pendingDragReveal = false
                                self.dragLayer.isHidden = false
                            }
                            CATransaction.commit()
                        }
                    } else {
                        gpuInk?.retireStrokes([shape.id])
                        let matchedBackdrop: CachedExcludedBackdrop? = {
                            guard let eff = activeDragEffectiveSelection,
                                  !isInfiniteWhiteboard, window != nil, !isErasing,
                                  replayFrame == nil, !directViewportDraw, pendingInk.isEmpty,
                                  gpuInk?.hasQueuedOrActiveStrokes != true,
                                  cachedExcludedBackdrop?.matches(eff, night: night, layers: layers, paperStyle: paperStyle, area: surface.bounds, scale: surface.contentScaleFactor) == true
                            else { return nil }
                            return cachedExcludedBackdrop
                        }()
                        if let backdrop = matchedBackdrop {
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            bumpPDFRenderGeneration()
                            pdfAsyncRenderInFlight = false
                            awaitingAsyncPDFCommit = false
                            staticInkLayer.contents = backdrop.image
                            staticInkLayer.frame = backdrop.area
                            staticInkLayer.contentsScale = backdrop.scale
                            staticInkLayer.isHidden = isErasing || replayFrame != nil
                            staticInkReady = true
                            cachedImage = nil
                            pendingShapePreviewReveal = false
                            shapePreviewLayer.isHidden = false
                            CATransaction.commit()
                            renderShapePreviewLayer(stroke: shape)
                        } else {
                            let willAsync = window != nil && !isErasing && replayFrame == nil && !directViewportDraw
                            pendingShapePreviewReveal = willAsync
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            shapePreviewLayer.isHidden = willAsync
                            CATransaction.commit()
                            renderShapePreviewLayer(stroke: shape)
                            invalidateCache()
                        }
                    }
                    return
                }
                if settings.selectedTool != .lasso && hitTestsActiveSelection(pt) {
                    if let sel = selection, !sel.isEmpty {
                        var eff = effectiveSelection(for: sel)
                        eff.bounds = sel.bounds
                        activeDragEffectiveSelection = eff
                        prewarmSelectionDragCaches(for: eff)
                        prewarmAlignmentIfNeeded(for: eff)
                    }
                    activeTouch = touch
                    lockedTool = .lasso
                    InkDiagnostics.shared.start(screen: window?.screen ?? .main)
                    InkDiagnostics.shared.sampled(touch.timestamp)
                    recordPencilStartIfNeeded(touch)
                    onTouchActiveChanged?(true)
                    let viewLoc = touch.location(in: self)
                    lassoTouchStartView = viewLoc
                    lassoMaxViewTravel = 0
                    handle = controlHit(pt)
                    let box = InkGeometry.bounds(of: lassoPolygon)
                    transformCenter = CGPoint(x: box.midX, y: box.midY)
                    if handle == .resize {
                        transformCenter = oppositeCorner(pt, box: box)
                    }
                    isMovingSelection = true
                    isPendingOutsideLasso = false
                    isDrawingLasso = false
                    moveStart = pt
                    moveOffset = .zero
                    if handle == nil, let win = window {
                        beginSelectionAutoScrollTracking(windowPoint: touch.location(in: win), isTextBox: false)
                    }
                    InkDiagnostics.shared.record("sel_touch_began p\(pageIndex) tool=\(settings.selectedTool.rawValue) by=\(touch.type == .pencil ? "pencil" : "finger") handle=\(handle.map { "\($0)" } ?? "move") pt=(\(Int(pt.x)),\(Int(pt.y)))")
                    updateOutline()
                    return
                }
            }
        }

        if settings.selectedTool == .hand {
            onSelectionDragActiveChanged?(false)
            return
        }

        let touchCandidate = touches.first(where: { accepts($0, settings: settings) })
        guard let touch = touchCandidate else {
            onSelectionDragActiveChanged?(false)
            return
        }
        if !isInfiniteWhiteboard {
            textModel?.pageChanged(to: pageIndex)
        }
        cursor.removeAnimation(forKey: "hoverFadeOut")
        cursor.opacity = 0.0
        cursor.path = nil
        clearHoveredWholeErasePreview(redraw: settings.selectedTool != .eraser)
        refreshViewport()
        activeTouch = touch
        let currentTool = settings.selectedTool
        landingRatio = nil
        if touch.type == .pencil, settings.lineStyle(for: currentTool) == .variable,
           let hover = recentHover, hover.tool == currentTool, CACurrentMediaTime()-hover.time < 0.18 {
            let location = touch.preciseLocation(in: self)
            if hypot(location.x-hover.location.x,location.y-hover.location.y)*zoomRenderScale < 24 {
                landingRatio = hover.ratio
            }
        }
        recentHover = nil
        lockedTool = currentTool
        if currentTool != .hand && currentTool != .lasso && currentTool != .laserPointer && currentTool != .eraser {
            textModel?.markCanvasWritingStarted()
        }
        InkDiagnostics.shared.start(screen: window?.screen ?? .main)
        InkDiagnostics.shared.sampled(touch.timestamp)
        recordPencilStartIfNeeded(touch)
        onTouchActiveChanged?(true)

        dustStream = currentTool == .pencil ? StrokeRenderer.DustStream() : nil
        if currentTool == .pencil { graphiteSeed = .random(in:0...UInt32.max) }
        strokeStartTime = touch.timestamp
        lastMoveTime = touch.timestamp
        if usesMetalWhiteboard && awaitingMetalHandoff {
            metalBoard?.flushPendingHandoffIfNeeded()
        }
        gpuHandoffToken &+= 1
        awaitingMetalHandoff = false
        awaitingSurfaceHandoff = false
        handoffCPUStroke = nil
        // Never clear `pendingTapes` on touchdown: an earlier tape may still be baking into
        // `staticInkLayer` / `metalBoard` asynchronously; wiping it here caused the previous tape to flicker!
        awaitingAsyncPDFCommit = false
        if usesMetalWhiteboard && currentTool == .tape && pendingTapes.isEmpty {
            surface.layer.contents = nil
            surface.setNeedsDisplay()
        }
        if usingGPU {
            // Preserve any previously sealed strokes in `gpuInk.queuedStrokes` during rapid <16ms consecutive writing!
            gpuInk?.resetUnsealedActiveStroke()
            usingGPU = false
        }
        cpuOnly = false
        filterX.reset(); filterY.reset(); filterPressure.reset(); flowFilter.reset()
        tipPredictor.reset()
        behindTipSmoothedCount = 0
        estimatedPointIndices.removeAll(keepingCapacity: true)
        peakStrokeForce = 0.08
        liveWorldBounds = .null
        stabilizerX = nil; stabilizerY = nil; stabilizerTime = nil
        lastRawPoint = nil
        livePoints = []
        inkStream = InkStream()
        predictions = []
        predictionBridgeCount = 0
        previewDamage = .null
        previousEraserPoint = nil
        let point = pagePoint(from: touch.location(in: self))
        textModel?.trace.add(currentTool.rawValue, "begin", pageIndex, path: [point])

        if currentTool != .hand && currentTool != .laserPointer && currentTool != .eraser && currentTool != .lasso && !isEditable(activeLayerID) {
            textModel?.showGestureToast("当前图层已锁定或隐藏")
            finishTouchSession()
            return
        }

        switch currentTool {
        case .eraser:
            suppressedEmptyLayerErase = false
            if !hasErasableContentOnActiveLayer(settings: settings) {
                suppressedEmptyLayerErase = true
                isErasing = false
                textModel?.noticeMessage = "当前图层没有可擦除的内容"
                return
            }
            isErasing = true
            seamBridgeLayer.isHidden = true
            // Cancel any in-flight async PDF render so it cannot overwrite live erasures,
            // and flush pending surface ink so just-written strokes erase IMMEDIATELY without waiting for pen-up!
            if !isInfiniteWhiteboard {
                bumpPDFRenderGeneration()
                pdfAsyncRenderInFlight = false
                let hadPending = !pendingInk.isEmpty || !pendingTapes.isEmpty || (gpuInk?.hasQueuedOrActiveStrokes == true)
                pendingInk = []
                pendingTapes = []
                gpuInk?.clear()
                usingGPU = false
                if surface.layer.contents != nil {
                    surface.layer.contents = nil
                }
                if hadPending {
                    staticInkReady = false
                }
            } else {
                gpuInk?.clear()
                usingGPU = false
            }
            // Always construct fresh spatial index (<0.5ms) so moved/undone/new strokes are never missed.
            let grid = EraseGrid(strokes)
            viewportIndex = grid
            eraseGrid = grid
            updatePressureEraserScale(for: touch, settings: settings, reset: true)
            onEraseBegan?(pageIndex)
            applyEraser(at: point, settings: settings)
            return
        case .lasso:
            let viewLoc = touch.location(in: self)
            lassoTouchStartView = viewLoc
            lassoMaxViewTravel = 0
            if hitTestsActiveSelection(point) {
                if let sel = selection, !sel.isEmpty {
                    var eff = effectiveSelection(for: sel)
                    eff.bounds = sel.bounds
                    activeDragEffectiveSelection = eff
                    prewarmSelectionDragCaches(for: eff)
                    prewarmAlignmentIfNeeded(for: eff)
                }
                handle = controlHit(point)
                let box = InkGeometry.bounds(of: lassoPolygon)
                transformCenter = CGPoint(x: box.midX, y: box.midY)
                if handle == .resize {
                    transformCenter = oppositeCorner(point, box: box)
                }
                isMovingSelection = true
                isPendingOutsideLasso = false
                isDrawingLasso = false
                moveStart = point
                moveOffset = .zero
                if handle == nil, let win = window {
                    beginSelectionAutoScrollTracking(windowPoint: touch.location(in: win), isTextBox: false)
                }
                InkDiagnostics.shared.record("sel_touch_began p\(pageIndex) tool=lasso by=\(touch.type == .pencil ? "pencil" : "finger") handle=\(handle.map { "\($0)" } ?? "move") pt=(\(Int(point.x)),\(Int(point.y)))")

            } else if selection != nil {
                // Defer clearing until we know whether this outside touch is a tap-to-cancel or a new lasso drag.
                isPendingOutsideLasso = true
                isDrawingLasso = false
                isMovingSelection = false
            } else {
                isPendingOutsideLasso = false
                isDrawingLasso = true
                setCrossPageElevation(true)
                rectangleOutline = settings.rectangularLasso
                lassoPolygon = [point]
            }
            updateOutline()
            return
        case .text:
            if touch.type == .pencil && UserDefaults.standard.bool(forKey:"box.draw") { drawOrigin = point }
            return
        case .shape:
            var startPoint = point
            connectorStartBinding = nil
            connectorStartNormal = nil
            connectorEndBinding = nil
            connectorEndNormal = nil
            connectorCurveC1 = nil
            connectorCurveC2 = nil
            lastConnectorSnapKey = nil
            if settings.shapeKind.isConnectorTool {
                connectorTargetsCache = ObjectAnchorEngine.collectTargets(in: content, editableLayers: editableLayerIDSet, defaultLayerID: layers.first?.id)
                let snapRes = ObjectAnchorEngine.snapEndpoint(point, in: connectorTargetsCache, zoomScale: effectiveAlignZoomScale)
                startPoint = snapRes.point
                connectorStartBinding = snapRes.snapped?.binding
                connectorStartNormal = snapRes.snapped?.normal
                updateConnectorAnchorOverlay(nearbyTargets: snapRes.nearbyTargets, activeSnap: snapRes.snapped)
                fireConnectorSnapHapticIfNeeded(snapRes.snapped)
            } else {
                connectorTargetsCache = []
                clearConnectorAnchorOverlay()
            }
            shapeStart = startPoint
            shapeCurrent = startPoint
            armSmartFill(at: point, touch: touch, tool: .shape, settings: settings)
            let previewPts = InkGeometry.shapePoints(kind: settings.shapeKind, from: startPoint, to: startPoint, roundedCorners: settings.shapeRoundedCorners)
            renderShapePreviewLayer(stroke: makeShapeStroke(points: previewPts, kind: settings.shapeKind, rounded: settings.shapeRoundedCorners, settings: settings))
            return
        case .tape:
            resetLiveTapeMask()
            var tapeAngle: Double = 0.0
            if touch.type == .pencil {
                tapeAngle = Double(touch.azimuthAngle(in: self))
                if #available(iOS 17.5, *) {
                    tapeAngle += Double(touch.rollAngle)
                }
            }
            liveTapeID = UUID()
            tapePoints = [InkPoint(
                x: Double(point.x),
                y: Double(point.y),
                pressure: touch.type == .pencil ? 1.0 : 0.5,
                altitude: touch.type == .pencil ? Double(touch.altitudeAngle) : 1.0,
                azimuth: tapeAngle,
                time: 0
            )]
        case .laserPointer:
            // Finish any orphaned beam / peer laser before starting a brand-new stroke so strokes never stick together.
            if beam != nil {
                endLaserTouch()
            }
            if settings.laserMode != .dot && !fadingCrossPageLaserCanvases.isEmpty {
                for other in fadingCrossPageLaserCanvases.values {
                    other.holdExternalLaserFade()
                }
            }
            beam = Beam()
            drawBeam([touch],settings:settings)
            return
        default:
            textModel?.clearPDFTextOverlays()
            clearPDFSelectionOverlay()
            let viewLoc = touch.location(in: self)
            pressureEraserHoldStart = nil
            pressureEraserOriginView = viewLoc
            activeMeasuringSnapLock = MeasuringToolController.shared.matchSnap(windowPoint: touch.location(in: nil))
            let preciseViewLoc = touch.preciseLocation(in: self)
            let rawWorld0 = pagePoint(from: preciseViewLoc)
            if isInfiniteWhiteboard, let win = window {
                var tr = StrokePathTrace()
                tr.tool = currentTool.rawValue
                tr.captured = win.screen.isCaptured
                tr.winInScreen = win.convert(win.bounds, to: win.screen.coordinateSpace)
                tr.screenBounds = win.screen.bounds
                tr.screenScale = win.screen.scale
                tr.cvsInWin = convert(bounds, to: win)
                tr.bounds = bounds
                tr.zoom = scaleX
                tr.cam = CGPoint(x: offsetX, y: offsetY)
                tr.raw0View = preciseViewLoc
                tr.raw0World = rawWorld0
                activePathTrace = tr
            } else {
                activePathTrace = nil
            }
            if currentTool == .highlighter {
                armSmartHighlight(at: point, viewLoc: viewLoc)
            }
            armSmartFill(at: point, touch: touch, tool: currentTool, settings: settings)
            let start = max(0, livePoints.count - (currentTool == .pencil ? 1 : 20))
            append(touch: touch, event: event, settings: settings)
            if var tr = activePathTrace {
                tr.filt0World = livePoints.first?.cgPoint
                activePathTrace = tr
            }
            let previous = previewDamage
            let width = settings.width(for: currentTool)
            previewDamage = damage(predictions[...], width: width)
            let area = damage(livePoints[start...], width: width).union(previous).union(previewDamage)
            inkDamage = inkDamage.union(area)
            if !showLiveInk(currentTool,settings:settings), !area.isNull {
                if usesMetalWhiteboard && surface.isHidden { surface.isHidden = false }
                requestInkDisplay(area)
            } else if var tr = activePathTrace, let g = gpuInk?.debugGeometrySummary() {
                tr.downGPUFrame = g.frame
                tr.downGPUDraw = g.drawable
                tr.downGPUOpaque = g.opaque
                tr.downGPUSync = g.sync
                tr.downGPUTx = g.tx
                activePathTrace = tr
            }
            return
        }
        if usesMetalWhiteboard && tapePoints.count > 1 && surface.isHidden { surface.isHidden = false }
        requestInkDisplay()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let pending = pendingTextDismissTouch {
            let cur = pending.location(in: window)
            let allCount = event?.allTouches?.count ?? touches.count
            if allCount > 1 || isNavigatingWhiteboard
                || hypot(cur.x - pendingTextDismissStartWin.x, cur.y - pendingTextDismissStartWin.y) > 8 {
                pendingTextDismissTouch = nil
            }
        }
        guard let active = activeTouch, touches.contains(active) else { return }
        if active.type == .pencil {
            Self.lastPencilActivityUptime = ProcessInfo.processInfo.systemUptime
        }
        let settings = settingsProvider()
        let currentTool = lockedTool ?? settings.selectedTool
        lastMoveTime = active.timestamp
        InkDiagnostics.shared.sampled(active.timestamp)
        let point = pagePoint(from: active.location(in: self))

        if currentTool == .lasso && isDrawingLasso { pencilPulse(moving:true) }
        switch currentTool {
        case .eraser:
            if suppressedEmptyLayerErase { return }
            let coalesced = event?.coalescedTouches(for: active) ?? [active]
            var batchDamage = CGRect.null
            var batchModified = false
            var batchFullRedraw = false
            var lastLocalCenter: CGPoint?
            var crossedToOtherPage = false
            for touch in coalesced {
                let loc = touch.location(in: self)
                if !isInfiniteWhiteboard, !bounds.contains(loc),
                   let cross = onCrossPageLookup?(loc, self), cross.pageIndex != pageIndex {
                    crossedToOtherPage = true
                    lastLocalCenter = nil
                    let prevCrossPt = externalCrossErasePrevPoints[cross.pageIndex]
                    externalCrossErasePrevPoints[cross.pageIndex] = cross.pagePoint
                    onCrossPageErasePoint?(cross.pageIndex, prevCrossPt, cross.pagePoint, settings, true)
                } else {
                    if !externalCrossErasePrevPoints.isEmpty {
                        externalCrossErasePrevPoints.removeAll()
                        for neighbor in onCrossPageNeighbors?(self) ?? [] {
                            neighbor.clearEraserCursor()
                        }
                    }
                    let pt = pagePoint(from: loc)
                    lastLocalCenter = pt
                    updatePressureEraserScale(for: touch, settings: settings, reset: false)
                    let res = applyEraser(at: pt, settings: settings, deferDisplay: true)
                    if res.modified {
                        batchModified = true
                        batchDamage = batchDamage.isNull ? res.damage : batchDamage.union(res.damage)
                        if res.fullRedraw { batchFullRedraw = true }
                    }
                }
            }
            if batchModified {
                flushEraserDisplay(damage: batchDamage, fullRedraw: batchFullRedraw)
            }
            if let lastLocalCenter {
                updateEraserCursorLayer(center: lastLocalCenter, settings: settings)
            } else if crossedToOtherPage {
                clearEraserCursor()
            }
            return
        case .lasso:
            if let vIdx = activeShapeVertexIndex, let base = editingShapeBase {
                var nextStroke = updatedShapeStroke(base: editingShapeUpdatedStroke ?? base, vertexIndex: vIdx, to: point)
                nextStroke.shapeRotation = nil
                editingShapeUpdatedStroke = nextStroke
                let updated = nextStroke.points
                editingShapePoints = updated
                renderShapePreviewLayer(stroke: nextStroke)
                // Update vertex knobs, selection frame, rotation handle, and overlaid companions live at 120fps
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let r = 5.5 / zoomRenderScale
                let dots = CGMutablePath()
                for p in shapeHandlePoints(for: nextStroke).map({ viewPoint(fromPage: $0) }) {
                    dots.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                }
                knobs.path = dots
                let corners = shapeCorners(nextStroke)
                let viewCorners = corners.map { viewPoint(fromPage: $0) }
                selectionFrame.isHidden = true
                selectionFrame.path = nil
                if viewCorners.count >= 4 {
                    let gap = 74 / zoomRenderScale
                    let dx = viewCorners[2].x - viewCorners[1].x
                    let dy = viewCorners[2].y - viewCorners[1].y
                    let len = hypot(dx, dy)
                    if len > 0.001 {
                        let sc = gap / len
                        rotationIcon.position = CGPoint(
                            x: (viewCorners[2].x + viewCorners[3].x) * 0.5 + dx * sc,
                            y: (viewCorners[2].y + viewCorners[3].y) * 0.5 + dy * sc
                        )
                    } else {
                        let ex = viewCorners[1].x - viewCorners[0].x
                        let ey = viewCorners[1].y - viewCorners[0].y
                        let elen = max(0.001, hypot(ex, ey))
                        rotationIcon.position = CGPoint(
                            x: (viewCorners[0].x + viewCorners[1].x) * 0.5 - (ey / elen) * gap,
                            y: (viewCorners[0].y + viewCorners[1].y) * 0.5 + (ex / elen) * gap
                        )
                    }
                }
                if dragLayer.contents != nil {
                    let oldBox = editingShapeInitialBounds
                    let newBox = InkGeometry.bounds(of: updated.map(\.cgPoint))
                    if oldBox.width > 1, oldBox.height > 1, newBox.width > 1, newBox.height > 1 {
                        let sx = newBox.width / oldBox.width
                        let sy = newBox.height / oldBox.height
                        let oldCenterView = viewPoint(fromPage: CGPoint(x: oldBox.midX, y: oldBox.midY))
                        let newCenterView = viewPoint(fromPage: CGPoint(x: newBox.midX, y: newBox.midY))
                        let layerPos = dragLayer.position
                        let t = CGAffineTransform(translationX: newCenterView.x, y: newCenterView.y)
                            .scaledBy(x: sx, y: sy)
                            .translatedBy(x: -oldCenterView.x, y: -oldCenterView.y)
                        let q = layerPos.applying(t)
                        dragLayer.setAffineTransform(CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: q.x - layerPos.x, ty: q.y - layerPos.y))
                    }
                }
                CATransaction.commit()
                return
            }
            let viewLoc = active.location(in: self)
            let viewDist = hypot(viewLoc.x - lassoTouchStartView.x,
                                 viewLoc.y - lassoTouchStartView.y)
            lassoMaxViewTravel = max(lassoMaxViewTravel, viewDist)

            if isMovingSelection {
                guard lassoMaxViewTravel >= (handle == nil ? 4.5 : 2.01) else { return }
                if !cacheExcludingSelection, let selection {
                    let effective: LassoSelection = {
                        if let cached = activeDragEffectiveSelection, cached.bounds == selection.bounds {
                            return cached
                        }
                        var eff = effectiveSelection(for: selection)
                        eff.bounds = selection.bounds
                        activeDragEffectiveSelection = eff
                        return eff
                    }()
                    let appliedBackdrop = beginDrag(effective)
                    cacheExcludingSelection = true
                    onSelectionDragActiveChanged?(true)
                    if !appliedBackdrop {
                        if usesMetalWhiteboard {
                            renderMetalWhiteboard { [weak self] in
                                guard let self, self.pendingDragReveal, self.cacheExcludingSelection, self.isMovingSelection else { return }
                                self.pendingDragReveal = false
                                CATransaction.begin()
                                CATransaction.setDisableActions(true)
                                self.dragLayer.isHidden = false
                                CATransaction.commit()
                            }
                        } else {
                            invalidateCache()
                            if pendingDragReveal && !pdfAsyncRenderInFlight {
                                pendingDragReveal = false
                                CATransaction.begin()
                                CATransaction.setDisableActions(true)
                                dragLayer.isHidden = false
                                CATransaction.commit()
                            }
                        }
                    }
                }
                if handle != nil { previewTransform(at: point); return }
                let rawOffset = CGPoint(x: point.x - moveStart.x, y: point.y - moveStart.y)
                if let sel = selection, !sel.isEmpty {
                    let movingRect = alignmentMovingBounds(for: sel).offsetBy(dx: rawOffset.x, dy: rawOffset.y)
                    let snap = AlignmentGuideEngine.snapMove(
                        movingRect: movingRect,
                        candidates: alignmentCandidates,
                        pageBounds: alignmentPageBounds,
                        template: template,
                        zoomScale: effectiveAlignZoomScale,
                        paperStyle: paperStyle,
                        isInfiniteWhiteboard: isInfiniteWhiteboard
                    )
                    moveOffset = CGPoint(x: rawOffset.x + snap.delta.x, y: rawOffset.y + snap.delta.y)
                    renderAlignmentGuides(snap.guides)
                    fireSnapHapticIfNeeded(keyX: snap.snapKeyX, keyY: snap.snapKeyY)
                } else {
                    moveOffset = rawOffset
                    clearAlignmentGuides()
                }
                translateDrag(moveOffset)
                if let win = window {
                    updateSelectionAutoScrollTracking(windowPoint: active.location(in: win))
                }
                return
            } else if isPendingOutsideLasso {
                if lassoMaxViewTravel >= 8 {
                    // User dragged outside: replace old selection with a new lasso stroke.
                    isPendingOutsideLasso = false
                    selection = nil
                    onSelectionChanged?(nil)
                    isDrawingLasso = true
                    setCrossPageElevation(true)
                    rectangleOutline = settings.rectangularLasso
                    lassoPolygon = [pagePoint(from: lassoTouchStartView), point]
                }
            } else if isDrawingLasso {
                if settings.rectangularLasso {
                    updateRectangle(to: point)
                } else {
                    for sample in event?.coalescedTouches(for: active) ?? [active] {
                        let next = pagePoint(from: sample.preciseLocation(in: self))
                        if let last = lassoPolygon.last,
                           hypot(next.x - last.x, next.y - last.y) * scaleX < 0.45 { continue }
                        lassoPolygon.append(next)
                    }
                }
            }
            updateOutline()
            return
        case .shape:
            if didTriggerSmartFill { return }
            updateSmartFillMotion(for: active, event: event)
            var targetPoint = point
            if let start = shapeStart {
                connectorEndBinding = nil
                connectorEndNormal = nil
                connectorCurveC1 = nil
                connectorCurveC2 = nil
                if settings.shapeKind.isConnectorTool {
                    if connectorTargetsCache.isEmpty {
                        connectorTargetsCache = ObjectAnchorEngine.collectTargets(in: content, editableLayers: editableLayerIDSet, defaultLayerID: layers.first?.id)
                    }
                    let anchorSnap = ObjectAnchorEngine.snapEndpoint(point, in: connectorTargetsCache, zoomScale: effectiveAlignZoomScale, excludingTargetID: connectorStartBinding?.targetID)
                    updateConnectorAnchorOverlay(nearbyTargets: anchorSnap.nearbyTargets, activeSnap: anchorSnap.snapped)
                    fireConnectorSnapHapticIfNeeded(anchorSnap.snapped)
                    if let snapped = anchorSnap.snapped {
                        targetPoint = snapped.point
                        connectorEndBinding = snapped.binding
                        connectorEndNormal = snapped.normal
                        clearAlignmentGuides()
                    } else if settings.shapeKind == .line || settings.shapeKind == .arrow {
                        let snapped = AlignmentGuideEngine.snapLineEndpoint(from: start, to: point)
                        targetPoint = snapped.point
                        renderAlignmentGuides(snapped.guide.map { [$0] } ?? [])
                    } else {
                        clearAlignmentGuides()
                    }
                } else {
                    clearAlignmentGuides()
                }
                shapeCurrent = targetPoint
                let previewPts: [CGPoint]
                if settings.shapeKind == .curve {
                    let routed = InkGeometry.curvedConnectorPoints(from: start, startNormal: connectorStartNormal, to: targetPoint, endNormal: connectorEndNormal)
                    previewPts = routed.points
                    connectorCurveC1 = routed.c1
                    connectorCurveC2 = routed.c2
                } else {
                    previewPts = InkGeometry.shapePoints(
                        kind: settings.shapeKind,
                        from: start, to: targetPoint,
                        roundedCorners: settings.shapeRoundedCorners
                    )
                }
                let previewStroke = makeShapeStroke(points: previewPts, kind: settings.shapeKind, rounded: settings.shapeRoundedCorners, settings: settings)
                renderShapePreviewLayer(stroke: previewStroke)
            } else {
                shapeCurrent = point
            }
            return
        case .tape:
            if var snapped = tapeSnapPreview {
                if snapped.isFilledShape != true, let first = snapped.points.first {
                    let previousAxis = snapLineLockedAxis
                    let aligned = AlignmentGuideEngine.snapDetectedLineEndpoint(from: first.cgPoint, to: point, lockedAxis: previousAxis)
                    snapLineLockedAxis = aligned.lockedAxis
                    if aligned.lockedAxis != nil && aligned.lockedAxis != previousAxis {
                        if activeTouch?.type == .pencil {
                            pencilPulse(completed: false)
                        } else {
                            alignHaptic.selectionChanged()
                        }
                    }
                    renderAlignmentGuides(aligned.guide.map { [$0] } ?? [])
                    var endPt = snapped.points.last ?? first
                    endPt.x = Double(aligned.point.x)
                    endPt.y = Double(aligned.point.y)
                    snapped.points = [first, endPt]
                    tapeSnapPreview = snapped
                    syncLiveCrossPageTapeSpillover(settings: settings)
                    requestInkDisplay()
                }
                return
            }
            let coalesced = event?.coalescedTouches(for: active) ?? [active]
            var dirtyPoints: [CGPoint] = []
            if let prev = tapePoints.last {
                dirtyPoints.append(prev.cgPoint)
            }
            var touchedCrossTapePages = Set<Int>()
            for touchSample in coalesced {
                let loc = touchSample.location(in: self)
                let sampleAzimuth: Double = {
                    guard touchSample.type == .pencil else { return 0.0 }
                    var a = Double(touchSample.azimuthAngle(in: self))
                    if #available(iOS 17.5, *) { a += Double(touchSample.rollAngle) }
                    return a
                }()
                let samplePressure: Double = touchSample.type == .pencil ? 1.0 : 0.5
                let sampleAltitude: Double = touchSample.type == .pencil ? Double(touchSample.altitudeAngle) : 1.0
                let sampleTime = max(0, touchSample.timestamp - strokeStartTime)
                if !isInfiniteWhiteboard, !bounds.contains(loc),
                   let cross = onCrossPageLookup?(loc, self), cross.pageIndex != pageIndex {
                    crossPageTapeCanvases[cross.pageIndex] = cross.canvas
                    touchedCrossTapePages.insert(cross.pageIndex)
                }
                let samplePt = pagePoint(from: loc)
                guard let last = tapePoints.last,
                      hypot(samplePt.x - CGFloat(last.x), samplePt.y - CGFloat(last.y)) > 1.5 else { continue }
                let sample = InkPoint(
                    x: Double(samplePt.x),
                    y: Double(samplePt.y),
                    pressure: samplePressure,
                    altitude: sampleAltitude,
                    azimuth: sampleAzimuth,
                    time: sampleTime
                )
                tapePoints.append(sample)
                dirtyPoints.append(samplePt)
            }
            if tapePoints.count > 1 {
                flushLiveTapeToMask(tapeWidth: settings.width(for: .tape))
                syncLiveCrossPageTapeSpillover(settings: settings)
            }
            if dirtyPoints.count > 1 {
                if settings.shapeSnapEnabled || !UserDefaults.standard.bool(forKey: "noStraight") {
                    armSnap(at: point)
                }
                if usesMetalWhiteboard && surface.isHidden {
                    surface.isHidden = false
                    requestInkDisplay()
                } else {
                    let margin = settings.width(for: .tape) * 0.95 + 16
                    let rect = InkGeometry.bounds(of: dirtyPoints).insetBy(dx: -margin, dy: -margin)
                    requestInkDisplay(viewRect(fromPage: rect))
                }
            }
            return
        case .laserPointer:
            drawBeam(event?.coalescedTouches(for:active) ?? [active],settings:settings)
            return
        case .text:
            if let dragMode = activePDFTextDragMode {
                if dragMode == 0 {
                    pdfSelAnchorStart = point
                } else {
                    pdfSelAnchorEnd = point
                }
                if let res = pdfRange(from: pdfSelAnchorStart, to: pdfSelAnchorEnd) {
                    pdfSelectedString = res.text
                    pdfSelectedLineRects = res.rects
                    updatePDFSelectionOverlay()
                    publishPDFTextSelection()
                }
                return
            }
            if let origin = drawOrigin {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if boxGuide.superlayer == nil { layer.addSublayer(boxGuide) }
                boxGuide.path = CGPath(rect:viewRect(fromPage: InkGeometry.bounds(of:[origin,point])),transform:nil)
                boxGuide.strokeColor = selectionTint.cgColor
                boxGuide.fillColor = nil
                boxGuide.lineWidth = 1/zoomRenderScale
                CATransaction.commit()
            }
            return
        case .hand:
            break
        default:
            if didTriggerSmartFill { return }
            if tryActivatePressureEraserFromPen(touch: active, settings: settings) {
                return
            }
            updateSmartFillMotion(for: active, event: event)
            if isSmartHighlightingPDF {
                let viewLoc = active.location(in: self)
                if !isInfiniteWhiteboard, let onCrossPageSmartHighlightChanged {
                    onCrossPageSmartHighlightChanged(pageIndex, smartHighlightStartPoint, viewLoc, self)
                } else if let res = pdfRange(from: smartHighlightStartPoint, to: point) {
                    let prevLen = smartHighlightText.count
                    let prevSegs = smartHighlightRects.count
                    smartHighlightText = res.text
                    smartHighlightRects = res.rects
                    renderSmartHighlightPreview()
                    if res.rects.count > prevSegs {
                        smartHighlightStepHaptic(strong: true)
                    } else if res.text.count > prevLen {
                        smartHighlightStepHaptic(strong: false)
                    }
                }
                return
            }
            if smartHighlightTimer != nil {
                let viewLoc = active.location(in: self)
                if hypot(viewLoc.x - smartHighlightStartView.x, viewLoc.y - smartHighlightStartView.y) > 7 {
                    smartHighlightTimer?.invalidate()
                    smartHighlightTimer = nil
                }
            }
            let start = max(0, livePoints.count - (currentTool == .pencil ? 1 : 20))
            if snapPreview != nil {
                resizeSnap(to: point)
                return
            }
            append(touch: active, event: event, settings: settings)
            // Single-pass incremental behind-tip stabilization: each interior point is smoothed ONCE
            // before GPU prefix sealing (never mutating frozen vertices or shifting dashed/dotted gaps!).
            let stabLevel = BrushMath.clamp(settings.stabilization(for: currentTool), 0, 1)
            let activeLineStyle = settings.lineStyle(for: currentTool)
            let isDashedStyle = (activeLineStyle == .dashed || activeLineStyle == .dotted)
            if stabLevel >= 0.02 && !isDashedStyle && currentTool != .pencil && livePoints.count >= 4 {
                let lockedFloor = usingGPU ? (gpuInk?.unsealedPointFloor ?? 0) : 0
                let startIdx = max(1, max(behindTipSmoothedCount, lockedFloor))
                let endIdx = livePoints.count - 2
                let baseBlend = 0.22 + 0.56 * stabLevel
                if startIdx <= endIdx {
                    let snap = livePoints
                    for idx in startIdx...endIdx {
                        let prev = snap[idx - 1]
                        let cur = snap[idx]
                        let next = snap[idx + 1]
                        let v1x = cur.x - prev.x, v1y = cur.y - prev.y
                        let v2x = next.x - cur.x, v2y = next.y - cur.y
                        let m1 = hypot(v1x, v1y), m2 = hypot(v2x, v2y)
                        var cornerScale = 1.0
                        if m1 > 0.2, m2 > 0.2 {
                            let cosA = (v1x * v2x + v1y * v2y) / (m1 * m2)
                            if cosA < 0.25 { cornerScale = 0.10 }
                            else if cosA < 0.60 { cornerScale = 0.42 }
                        }
                        let blend = baseBlend * cornerScale
                        let midX = 0.25 * prev.x + 0.50 * cur.x + 0.25 * next.x
                        let midY = 0.25 * prev.y + 0.50 * cur.y + 0.25 * next.y
                        livePoints[idx].x = cur.x + (midX - cur.x) * blend
                        livePoints[idx].y = cur.y + (midY - cur.y) * blend
                    }
                    behindTipSmoothedCount = endIdx + 1
                }
            }
            // Seamless cross-page live projection: project the SINGLE unclipped `livePoints` polyline
            // (or snapped shape) onto every intersecting neighbor canvas in real time!
            if !isInfiniteWhiteboard, currentTool.isDrawingTool {
                let coalesced = event?.coalescedTouches(for: active) ?? [active]
                for sample in coalesced {
                    let loc = sample.preciseLocation(in: self)
                    if !bounds.contains(loc),
                       let cross = onCrossPageLookup?(loc, self),
                       cross.pageIndex != pageIndex {
                        crossPageCanvases[cross.pageIndex] = cross.canvas
                    }
                }
                syncLiveCrossPageSpillover(settings: settings)
            }
            if currentTool.isDrawingTool && activeMeasuringSnapLock == nil && (settings.shapeSnapEnabled || !UserDefaults.standard.bool(forKey:"noStraight")) { armSnap(at: point) }
            let previous = previewDamage
            let width = settings.width(for: currentTool)
            previewDamage = damage(predictions[...], width: width)
            let area = damage(livePoints[start...], width: width).union(previous).union(previewDamage)
            inkDamage = inkDamage.union(area)
            if !showLiveInk(currentTool,settings:settings), !area.isNull {
                if usesMetalWhiteboard && surface.isHidden { surface.isHidden = false }
                requestInkDisplay(area)
            }
            if var tr = activePathTrace {
                tr.moveCount += 1
                tr.maxPredCount = max(tr.maxPredCount, predictions.count)
                tr.lastMoveRawWorld = lastRawPoint?.cgPoint
                tr.lastMoveFiltWorld = livePoints.last?.cgPoint
                activePathTrace = tr
            }
            return
        }
        if usesMetalWhiteboard && tapePoints.count > 1 && surface.isHidden { surface.isHidden = false }
        requestInkDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let pending = pendingTextDismissTouch, touches.contains(pending) {
            pendingTextDismissTouch = nil
            let cur = pending.location(in: window)
            let scroll = enclosingPDFScrollView()
            let scrollBusy = (scroll?.isDragging == true) || (scroll?.isDecelerating == true) || (scroll?.isZooming == true)
            let moved = hypot(cur.x - pendingTextDismissStartWin.x, cur.y - pendingTextDismissStartWin.y)
            let allCount = event?.allTouches?.count ?? touches.count
            if !isNavigatingWhiteboard && !scrollBusy && allCount <= 1 && moved <= 8, let editor = inlineText {
                dismissedTextAt = CACurrentMediaTime()
                editor.resignFirstResponder()
            }
        }
        guard let active = activeTouch, touches.contains(active) else { return }
        let settings = settingsProvider()
        let currentTool = lockedTool ?? settings.selectedTool
        let point = pagePoint(from: active.location(in: self))

        switch currentTool {
        case .eraser:
            if suppressedEmptyLayerErase {
                suppressedEmptyLayerErase = false
                break
            }
            let coalesced = event?.coalescedTouches(for: active) ?? [active]
            var batchDamage = CGRect.null
            var batchModified = false
            var batchFullRedraw = false
            for touch in coalesced {
                let loc = touch.location(in: self)
                if !isInfiniteWhiteboard, !bounds.contains(loc),
                   let cross = onCrossPageLookup?(loc, self), cross.pageIndex != pageIndex {
                    let prevCrossPt = externalCrossErasePrevPoints[cross.pageIndex]
                    externalCrossErasePrevPoints[cross.pageIndex] = cross.pagePoint
                    onCrossPageErasePoint?(cross.pageIndex, prevCrossPt, cross.pagePoint, settings, true)
                } else {
                    externalCrossErasePrevPoints.removeAll()
                    let res = applyEraser(at: pagePoint(from: loc), settings: settings, deferDisplay: true)
                    if res.modified {
                        batchModified = true
                        batchDamage = batchDamage.isNull ? res.damage : batchDamage.union(res.damage)
                        if res.fullRedraw { batchFullRedraw = true }
                    }
                }
            }
            if batchModified {
                flushEraserDisplay(damage: batchDamage, fullRedraw: batchFullRedraw)
            }
            eraseBitmapContext = nil
            if let eraseGrid, eraseGrid.changed { content.strokes = eraseGrid.finalStrokes() }
            onEraseEnded?(pageIndex, content)
            onCrossPageEraseEnded?()
        case .lasso:
            if activeShapeVertexIndex != nil, let base = editingShapeBase {
                cacheExcludingSelection = false
                let canDefer = window != nil && replayFrame == nil
                if canDefer {
                    deferShapePreviewClear = true
                    selectionCommitState = .awaitingCurrentRender
                } else {
                    renderShapePreviewLayer(stroke: nil)
                }
                let oldBox = editingShapeInitialBounds
                let newBox = InkGeometry.bounds(of: editingShapePoints.map(\.cgPoint))
                let companions = selection.map { (textModel?.shouldSuppressOverlaidCompanions(for: $0) == true) ? LassoSelection(pageIndex: pageIndex) : content.overlaidCompanions(for: $0, editableLayerIDs: editableLayerIDSet, defaultLayerID: layers.first?.id) }
                var updatedContent = content
                let committedMeta = editingShapeUpdatedStroke
                if let idx = updatedContent.strokes.firstIndex(where: { $0.id == base.id }) {
                    updatedContent.strokes[idx].points = editingShapePoints
                    updatedContent.strokes[idx].shapeRotation = nil
                    if let meta = committedMeta {
                        updatedContent.strokes[idx].startBinding = meta.startBinding
                        updatedContent.strokes[idx].endBinding = meta.endBinding
                        updatedContent.strokes[idx].curveConicWeight = meta.curveConicWeight
                        updatedContent.strokes[idx].curveControl1 = meta.curveControl1
                        updatedContent.strokes[idx].curveControl2 = meta.curveControl2
                        updatedContent.strokes[idx].curveMidOffsetX = meta.curveMidOffsetX
                        updatedContent.strokes[idx].curveMidOffsetY = meta.curveMidOffsetY
                    }
                    if let companions, !companions.isEmpty, oldBox.width > 1, oldBox.height > 1, newBox.width > 1, newBox.height > 1 {
                        let sx = newBox.width / oldBox.width
                        let sy = newBox.height / oldBox.height
                        let affine = CGAffineTransform(translationX: newBox.minX, y: newBox.minY)
                            .scaledBy(x: sx, y: sy)
                            .translatedBy(x: -oldBox.minX, y: -oldBox.minY)
                        let avgScale = Double(sqrt(max(0.01, abs(sx * sy))))
                        updatedContent.transformAll(by: affine, scale: avgScale, angle: 0, selection: companions)
                    }
                    let corners = shapeCorners(updatedContent.strokes[idx])
                    lassoPolygon = corners
                    selection?.bounds = InkGeometry.bounds(of: corners)
                }
                // Apply updated shape points locally BEFORE notifying model/drag-end so the very next render
                // never flashes 1 frame of the stale pre-drag shape!
                activeShapeVertexIndex = nil
                editShapeLineLockedAxis = nil
                clearAlignmentGuides()
                editingShapeBase = nil
                editingShapeUpdatedStroke = nil
                let committedPoints = editingShapePoints
                editingShapePoints = []
                connectorTargetsCache = []
                clearConnectorAnchorOverlay()
                activeDragEffectiveSelection = nil
                keepExcludedBackdropOnNextContentSet = true
                let unchanged = (updatedContent == content)
                content = updatedContent
                if unchanged {
                    // Tapping a shape vertex handle without moving leaves `content` equal;
                    // still re-render to unhide the committed stroke and release `shapePreviewLayer`!
                    invalidateCache()
                }
                textModel?.updateShapePoints(page: pageIndex, strokeID: base.id, newPoints: committedPoints, updatedStroke: committedMeta)
                if let rev = textModel?.pageRevision(for: pageIndex) {
                    appliedContentRevision = rev
                }
                if let sel = selection, !sel.isEmpty {
                    var prewarmSel = effectiveSelection(for: sel)
                    prewarmSel.bounds = sel.bounds
                    prewarmSelectionDragCaches(for: prewarmSel)
                }
                onSelectionDragActiveChanged?(false)
                updateOutline()
                finishTouchSession()
                return
            }
            let viewLoc = active.location(in: self)
            lassoMaxViewTravel = max(
                lassoMaxViewTravel,
                hypot(viewLoc.x - lassoTouchStartView.x, viewLoc.y - lassoTouchStartView.y)
            )
            if isMovingSelection, var currentSelection = selection {
                cacheExcludingSelection = false
                let canDeferDragClear = window != nil && replayFrame == nil && dragLayer.contents != nil && !currentSelection.isEmpty
                if handle != nil && lassoMaxViewTravel > 2 {
                    previewTransform(at: point)
                    let t = geometryTransform
                    let isNoOpTransform = abs(t.a - 1) < 1e-6 && abs(t.b) < 1e-6
                        && abs(t.c) < 1e-6 && abs(t.d - 1) < 1e-6
                        && abs(t.tx) < 1e-4 && abs(t.ty) < 1e-4
                    let baseCorners = orientedSelectionCorners ?? controls(InkGeometry.bounds(of: lassoPolygon))
                    lassoPolygon = lassoPolygon.map { $0.applying(t) }
                    orientedSelectionCorners = baseCorners.map { $0.applying(t) }
                    if handle == .rotate {
                        selectionCumulativeAngle += dragAngle
                    }
                    currentSelection.bounds = InkGeometry.bounds(of: orientedSelectionCorners ?? lassoPolygon)
                    selection = currentSelection
                    if canDeferDragClear {
                        selectionCommitState = .awaitingCurrentRender
                    }
                    if !isNoOpTransform {
                        let effective = activeDragEffectiveSelection ?? effectiveSelection(for: currentSelection)
                        applyLocalSelectionTransform(effective, by: t, scale: dragScale, angle: dragAngle)
                        if let exactCorners = rotatableSelectionCorners(currentSelection) {
                            lassoPolygon = exactCorners
                            orientedSelectionCorners = Array(exactCorners.prefix(4))
                            if exactCorners.count >= 2 {
                                selectionCumulativeAngle = atan2(exactCorners[1].y - exactCorners[0].y, exactCorners[1].x - exactCorners[0].x)
                            }
                            currentSelection.bounds = InkGeometry.bounds(of: exactCorners)
                            selection = currentSelection
                        } else if currentSelection.count == 1, let tid = currentSelection.textIDs.first,
                                  let updatedText = content.texts.first(where: { $0.id == tid }) {
                            let exactRect = StrokeRenderer.actualTextRect(updatedText)
                            currentSelection.bounds = exactRect
                            lassoPolygon = controls(exactRect)
                            orientedSelectionCorners = lassoPolygon
                            selection = currentSelection
                        }
                        textModel?.transformSelection(currentSelection, by: t, scale: dragScale, angle: dragAngle)
                        if let rev = textModel?.pageRevision(for: pageIndex) {
                            appliedContentRevision = rev
                        }
                        var prewarmSel = effectiveSelection(for: currentSelection)
                        prewarmSel.bounds = currentSelection.bounds
                        prewarmSelectionDragCaches(for: prewarmSel)
                    } else {
                        invalidateCache()
                    }
                    onSelectionDragActiveChanged?(false)
                } else if lassoMaxViewTravel < 4.5 {
                    // Single tap INSIDE selection -> evoke the modification toolbar!
                    moveOffset = .zero
                    if canDeferDragClear {
                        selectionCommitState = .awaitingCurrentRender
                        invalidateCache()
                    }
                    onSelectionDragActiveChanged?(false)
                    onSelectionTappedInside?()
                } else {
                    var dx = Double(moveOffset.x)
                    var dy = Double(moveOffset.y)
                    if abs(dx) <= 0.5 && abs(dy) <= 0.5 {
                        // Fallback to direct lift displacement if a delayed final move didn't update `moveOffset`.
                        dx = Double(point.x - moveStart.x)
                        dy = Double(point.y - moveStart.y)
                    }
                    if abs(dx) > 0.5 || abs(dy) > 0.5 {
                        let movedBounds = currentSelection.bounds.offsetBy(dx: dx, dy: dy)
                        let movedCenterView = viewPoint(fromPage: CGPoint(x: movedBounds.midX, y: movedBounds.midY))
                        let movedTopCenterView = viewPoint(fromPage: CGPoint(x: movedBounds.midX, y: movedBounds.minY))
                        let movedBottomCenterView = viewPoint(fromPage: CGPoint(x: movedBounds.midX, y: movedBounds.maxY))
                        let dropCross: (pageIndex: Int, pagePoint: CGPoint, canvas: InkCanvasView)? = {
                            guard !isInfiniteWhiteboard, let lookup = onCrossPageLookup else { return nil }
                            if let hit = lookup(movedCenterView, self) { return hit }
                            if let hit = lookup(viewLoc, self) { return hit }
                            if movedCenterView.y < bounds.minY, let hit = lookup(movedTopCenterView, self) { return hit }
                            if movedCenterView.y > bounds.maxY, let hit = lookup(movedBottomCenterView, self) { return hit }
                            return nil
                        }()
                        if let cross = dropCross, cross.pageIndex != pageIndex, let onCrossPageSelectionMoved {
                            let targetOriginInOther = convert(viewPoint(fromPage: CGPoint(x: movedBounds.minX, y: movedBounds.minY)), to: cross.canvas)
                            let targetOriginPage = cross.canvas.pagePoint(from: targetOriginInOther)
                            let crossDX = Double(targetOriginPage.x - currentSelection.bounds.minX)
                            let crossDY = Double(targetOriginPage.y - currentSelection.bounds.minY)
                            let translatedPolygon: [CGPoint] = lassoPolygon.map { pt in
                                let movedView = viewPoint(fromPage: CGPoint(x: pt.x + dx, y: pt.y + dy))
                                let ptInOther = convert(movedView, to: cross.canvas)
                                return cross.canvas.pagePoint(from: ptInOther)
                            }
                            let wasRectangular = rectangleOutline
                            let handoffContents = dragLayer.contents
                            let movedSnapshotAreaView = viewRect(fromPage: movedBounds.insetBy(dx: -48, dy: -48))
                            let handoffFrame: CGRect? = handoffContents != nil ? convert(movedSnapshotAreaView, to: cross.canvas) : nil
                            InkDiagnostics.shared.record("sel_drag_end p\(pageIndex)->p\(cross.pageIndex) dx=\(Int(crossDX)) dy=\(Int(crossDY)) travel=\(Int(lassoMaxViewTravel)) img=\(currentSelection.imageIDs.count) shp=\(currentSelection.strokeIDs.count) txt=\(currentSelection.textIDs.count)")
                            onCrossPageSelectionMoved(pageIndex, cross.pageIndex, currentSelection, crossDX, crossDY, translatedPolygon, wasRectangular, handoffContents, handoffFrame)
                            setCrossPageElevation(needsPersistentCrossPageElevation)
                        } else {
                            lassoPolygon = lassoPolygon.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                            orientedSelectionCorners = orientedSelectionCorners?.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                            currentSelection.bounds = movedBounds
                            selection = currentSelection
                            if canDeferDragClear {
                                selectionCommitState = .awaitingCurrentRender
                            }
                            let effective = activeDragEffectiveSelection ?? effectiveSelection(for: currentSelection)
                            applyLocalSelectionTranslation(effective, dx: dx, dy: dy)
                            InkDiagnostics.shared.record("sel_drag_end p\(pageIndex) dx=\(Int(dx)) dy=\(Int(dy)) travel=\(Int(lassoMaxViewTravel)) box=(\(Int(movedBounds.minX)),\(Int(movedBounds.minY)),\(Int(movedBounds.width))x\(Int(movedBounds.height)))")
                            onSelectionMoved?(pageIndex, currentSelection, dx, dy)
                            if let rev = textModel?.pageRevision(for: pageIndex) {
                                appliedContentRevision = rev
                            }
                            onSelectionTappedInside?()
                        }
                    } else {
                        InkDiagnostics.shared.record("sel_drag_noop p\(pageIndex) travel=\(Int(lassoMaxViewTravel)) off=(\(Int(moveOffset.x)),\(Int(moveOffset.y))) raw=(\(Int(point.x - moveStart.x)),\(Int(point.y - moveStart.y)))")
                        onSelectionDragActiveChanged?(false)
                        if canDeferDragClear {
                            selectionCommitState = .awaitingCurrentRender
                        }
                        invalidateCache()
                    }
                }
                if !currentSelection.textIDs.isEmpty {
                    textModel?.revealSelectionToolbar()
                }
            } else if isPendingOutsideLasso {
                clearSelection()
                if lassoMaxViewTravel < 7,
                   let hit = tapeHit(at: pagePoint(from: lassoTouchStartView)),
                   isEditable(hit.tape.layerID) {
                    toggleTapeDebounced(hit.tape.id, onPage: hit.page)
                }
            } else if isDrawingLasso {
                if settings.rectangularLasso { updateRectangle(to: point) }
                if lassoMaxViewTravel * zoomRenderScale >= 6 { finishLasso() }
                else {
                    lassoPolygon = []
                    if let model = textModel {
                        resolveTap(at: lassoTouchStartView, pencil: active.type == .pencil, model: model)
                    }
                }
            }
        case .text:
            if let dragMode = activePDFTextDragMode {
                if dragMode == 0 {
                    pdfSelAnchorStart = point
                } else {
                    pdfSelAnchorEnd = point
                }
                if let res = pdfRange(from: pdfSelAnchorStart, to: pdfSelAnchorEnd) {
                    pdfSelectedString = res.text
                    pdfSelectedLineRects = res.rects
                    updatePDFSelectionOverlay()
                    publishPDFTextSelection()
                }
            } else if let origin = drawOrigin {
                let box = InkGeometry.bounds(of:[origin,point])
                if box.width*scaleX*zoomRenderScale > 20 && box.height*scaleX*zoomRenderScale > 8 {
                    beginText(at:box.origin,box:box)
                }
            }
        case .shape:
            smartFillTimer?.invalidate()
            smartFillTimer = nil
            renderShapePreviewLayer(stroke: nil)
            clearAlignmentGuides()
            clearConnectorAnchorOverlay()
            if didTriggerSmartFill { break }
            if let start = shapeStart {
                var targetPoint = point
                if settings.shapeKind.isConnectorTool {
                    if connectorTargetsCache.isEmpty {
                        connectorTargetsCache = ObjectAnchorEngine.collectTargets(in: content, editableLayers: editableLayerIDSet, defaultLayerID: layers.first?.id)
                    }
                    let anchorSnap = ObjectAnchorEngine.snapEndpoint(point, in: connectorTargetsCache, zoomScale: effectiveAlignZoomScale, excludingTargetID: connectorStartBinding?.targetID)
                    if let snapped = anchorSnap.snapped {
                        targetPoint = snapped.point
                        connectorEndBinding = snapped.binding
                        connectorEndNormal = snapped.normal
                    } else if settings.shapeKind == .line || settings.shapeKind == .arrow {
                        targetPoint = AlignmentGuideEngine.snapLineEndpoint(from: start, to: point).point
                        connectorEndBinding = nil
                        connectorEndNormal = nil
                    } else {
                        connectorEndBinding = nil
                        connectorEndNormal = nil
                    }
                }
                let points: [CGPoint]
                if settings.shapeKind == .curve {
                    let routed = InkGeometry.curvedConnectorPoints(from: start, startNormal: connectorStartNormal, to: targetPoint, endNormal: connectorEndNormal)
                    points = routed.points
                    connectorCurveC1 = routed.c1
                    connectorCurveC2 = routed.c2
                } else {
                    points = InkGeometry.shapePoints(
                        kind: settings.shapeKind,
                        from: start, to: targetPoint,
                        roundedCorners: settings.shapeRoundedCorners
                    )
                }
                if hypot(targetPoint.x - start.x, targetPoint.y - start.y) > 6 {
                    var stroke = makeShapeStroke(
                        points: points,
                        kind: settings.shapeKind,
                        rounded: settings.shapeRoundedCorners,
                        settings: settings
                    )
                    if settings.shapeKind.isConnectorTool {
                        stroke.startBinding = connectorStartBinding
                        stroke.endBinding = connectorEndBinding
                        if settings.shapeKind == .curve {
                            let alt = stroke.points.first?.altitude ?? 1
                            let p = stroke.points.first?.pressure ?? 0.6
                            if let c1 = connectorCurveC1 {
                                stroke.curveControl1 = InkPoint(x: c1.x, y: c1.y, pressure: p, altitude: alt, azimuth: 0, time: 0)
                            }
                            if let c2 = connectorCurveC2 {
                                stroke.curveControl2 = InkPoint(x: c2.x, y: c2.y, pressure: p, altitude: alt, azimuth: 0, time: 0)
                            }
                        }
                    }
                    commitStrokeLocally(stroke)
                    recordCommittedStrokeForSmartFillGuard(stroke, isExplicitShape: true)
                    onStrokeFinished?(pageIndex, stroke)
                }
            }
            connectorTargetsCache = []
            connectorStartBinding = nil
            connectorStartNormal = nil
            connectorEndBinding = nil
            connectorEndNormal = nil
            connectorCurveC1 = nil
            connectorCurveC2 = nil
        case .tape:
            if tapeSnapPreview == nil && tapePoints.count <= 1,
               let hit = tapeHit(at: point),
               isEditable(hit.tape.layerID) {
                toggleTapeDebounced(hit.tape.id, onPage: hit.page)
                break
            }
            let finalTape: TapeAnnotation? = tapeSnapPreview ?? (tapePoints.count > 1 ? TapeAnnotation(
                id: liveTapeID,
                points: tapePoints,
                width: settings.width(for: .tape),
                colorHex: settings.colorHex(for: .tape),
                layerID: activeLayerID
            ) : nil)
            if let tape = finalTape {
                pendingTapes.append(tape)
                tapeSnapPreview = nil
                if usesMetalWhiteboard {
                    appendingInk = true
                    content.tapes.append(tape)
                    appendingInk = false
                    tapePoints = []
                    resetLiveTapeMask()
                    gpuHandoffToken &+= 1
                    let token = gpuHandoffToken
                    let tapeID = tape.id
                    awaitingSurfaceHandoff = true
                    if surface.isHidden {
                        surface.isHidden = false
                        requestInkDisplay()
                    }
                    onTapeFinished?(pageIndex, tape)
                    renderMetalWhiteboard { [weak self] in
                        guard let self else { return }
                        self.pendingTapes.removeAll { $0.id == tapeID }
                        if self.gpuHandoffToken == token {
                            self.awaitingSurfaceHandoff = false
                        }
                        if self.livePoints.isEmpty && self.tapePoints.isEmpty && self.pendingTapes.isEmpty && !self.surface.isHidden {
                            self.surface.isHidden = true
                            self.surface.layer.contents = nil
                        }
                    }
                } else {
                    // Always store ONE unified TapeAnnotation on the starting page; adjacent pages render its
                    // exact overflow slice so tapping either side reveals/hides the whole tape together!
                    for (_, targetCanvas) in crossPageTapeCanvases {
                        targetCanvas.deferSpilloverClearUntilStaticRender()
                    }
                    crossPageTapeSamples.removeAll()
                    crossPageTapeCanvases.removeAll()
                    content.tapes.append(tape)
                    onTapeFinished?(pageIndex, tape)
                }
            }
        case .laserPointer:
            endLaserTouch()
        case .hand:
            break
        default:
            smartHighlightTimer?.invalidate()
            smartHighlightTimer = nil
            smartFillTimer?.invalidate()
            smartFillTimer = nil
            if didTriggerSmartFill { break }
            if isSmartHighlightingPDF {
                let viewLoc = active.location(in: self)
                if !isInfiniteWhiteboard, let onCrossPageSmartHighlightEnded {
                    // Keep preview visible until the async static page render commits the new PDFTextMarkup atomically!
                    isSmartHighlightingPDF = false
                    onCrossPageSmartHighlightEnded(pageIndex, smartHighlightStartPoint, viewLoc, self)
                } else {
                    if let res = pdfRange(from: smartHighlightStartPoint, to: point) {
                        smartHighlightText = res.text
                        smartHighlightRects = res.rects
                    }
                    if !smartHighlightRects.isEmpty {
                        renderSmartHighlightPreview()
                        isSmartHighlightingPDF = false
                        deferSmartHighlightPreviewClearUntilStaticRender()
                        textModel?.addPDFMarkup(
                            page: pageIndex,
                            kind: .highlight,
                            rects: smartHighlightRects,
                            text: smartHighlightText
                        )
                    } else {
                        isSmartHighlightingPDF = false
                        renderSmartHighlightPreview()
                    }
                }
                smartHighlightRects = []
                smartHighlightText = ""
                smartHighlightAnchorTokenRange = nil
                lastSmartHighlightRange = nil
                finishTouchSession()
                return
            }
            let preview = predictions.last?.cgPoint
            append(touch: active, event: event, settings: settings)
            if settings.scribbleToEraseEnabled,
               snapPreview == nil,
               activeMeasuringSnapLock == nil,
               currentTool.isDrawingTool,
               tryScribbleErase(with: livePoints, settings: settings) {
                finishTouchSession()
                return
            }
            if !livePoints.isEmpty {
                var stroke = makeStroke(points: livePoints, tool: currentTool, settings: settings)
                let heldFor = active.timestamp - lastMoveTime
                stroke.restedAtLift = active.timestamp - strokeStartTime - (livePoints.last?.time ?? 0) > 0.055 || heldFor > 0.055
                if let snapped = snapPreview { stroke = snapped }
                stroke.writtenAt = Date().addingTimeInterval(-max(0, active.timestamp - strokeStartTime))
                if let end = livePoints.last {
                    let shift = preview.map { hypot($0.x-end.x,$0.y-end.y) * scaleX * zoomRenderScale } ?? 0
                    let forces = livePoints.map(\.pressure)
                    let minF = forces.min() ?? 0
                    let maxF = forces.max() ?? 0
                    let avgF = forces.reduce(0, +) / Double(max(1, forces.count))
                    InkDiagnostics.shared.record("lift samples=\(livePoints.count) preview_delta_pt=\(String(format: "%.2f", shift)) held=\(stroke.restedAtLift == true) force=\(String(format: "%.2f/%.2f/%.2f", minF, avgF, maxF))")
                }
                if stroke.points.count > 1 && stroke.shapeKind == nil && stroke.tool != .shape {
                    if stroke.tool == .pencil {
                        // Grain positions depend on the original sample distances.
                        stroke.points = livePoints
                    } else {
                        // Freeze full stroke ribbon geometry into BOTH persisted `stroke.bakedSpine`
                        // and in-memory ribbon cache. Never pass `gpuInk.activeStream` here because
                        // `InkStream.mesh(...)` advances `cursor` without populating `prefix`, which caused
                        // `bake()` to drop all points `0..<cursor` on longer ballpoint/fountain/highlighter strokes!
                        let liveStream = usingGPU ? InkStream() : inkStream
                        StrokeRenderer.freeze(&stroke, stream: liveStream)
                    }
                }
                // Always commit ONE unified InkStroke on the starting page; adjacent pages render its
                // seamless overflow slice with 0.000px alignment, zero severing, and zero false connectors!
                if !crossPageCanvases.isEmpty {
                    for (_, targetCanvas) in crossPageCanvases {
                        targetCanvas.deferSpilloverClearUntilStaticRender()
                    }
                    crossPageSegments.removeAll()
                    crossPageCanvases.removeAll()
                    activeCrossPage = nil
                }
                commitStrokeLocally(stroke)
                recordCommittedStrokeForSmartFillGuard(stroke, isExplicitShape: snapPreview != nil)
                onStrokeFinished?(pageIndex, stroke)
            }
        }
        finishTouchSession()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let pending = pendingTextDismissTouch, touches.contains(pending) {
            // Scroll or pinch took over: keep keyboard & drag handles active!
            pendingTextDismissTouch = nil
        }
        guard let active = activeTouch, touches.contains(active) else { return }
        if lockedTool == .lasso && isMovingSelection {
            InkDiagnostics.shared.record("sel_drag_cancel p\(pageIndex) reason=touchesCancelled travel=\(Int(lassoMaxViewTravel))")
        }
        if isErasing {
            if let eraseGrid, eraseGrid.changed { content.strokes = eraseGrid.finalStrokes() }
            onEraseEnded?(pageIndex, content)
        }
        cacheExcludingSelection = false
        cancelActiveDragPreview()
        invalidateCache()
        finishTouchSession()
    }

    private func finishTouchSession() {
        if beam != nil { endLaserTouch() }
        InkDiagnostics.shared.finish(tool: lockedTool ?? .hand, count: livePoints.count,
                                     zoom: scaleX * zoomRenderScale, whiteboard: isInfiniteWhiteboard)
        textModel?.trace.add(lockedTool?.rawValue ?? "touch", activeTouch?.phase == .cancelled ? "cancelled" : "end",
                             pageIndex, path: activeTouch.map { [pagePoint(from: $0.location(in: self))] } ?? [])
        recordPencilEndIfNeeded()
        resetTouchState()
        onTouchActiveChanged?(false)
    }

    private func resetTouchState() {
        stopSelectionAutoScroll()
        if cacheExcludingSelection {
            cacheExcludingSelection = false
        }
        onSelectionDragActiveChanged?(false)
        suppressedEmptyLayerErase = false
        eraseBitmapContext = nil
        smartHighlightAnchorTokenRange = nil
        lastSmartHighlightRange = nil
        lastPulse = nil
        pressureEraserScale = 1.0
        pressureEraserHoldStart = nil
        if activeMeasuringSnapLock != nil {
            activeMeasuringSnapLock = nil
            MeasuringToolController.shared.endMeasureStroke()
        }
        drawOrigin = nil
        boxGuide.removeFromSuperlayer()
        snapTimer?.invalidate()
        snapTimer = nil
        smartHighlightTimer?.invalidate()
        smartHighlightTimer = nil
        smartFillTimer?.invalidate()
        smartFillTimer = nil
        didTriggerSmartFill = false
        if isSmartHighlightingPDF {
            isSmartHighlightingPDF = false
            renderSmartHighlightPreview()
            onCrossPageSmartHighlightCancelled?()
        }
        smartHighlightRects = []
        smartHighlightText = ""
        if activePDFTextDragMode != nil {
            activePDFTextDragMode = nil
            onSelectionDragActiveChanged?(false)
        }
        snapAnchor = nil
        snapPreview = nil
        snapOriginal = []
        landingRatio = nil
        let wasLasso = lockedTool == .lasso
        activeTouch = nil
        lockedTool = nil
        if usingGPU { gpuInk?.stopScheduling() }
        if let pending = pendingStaticInkCommit {
            pendingStaticInkCommit = nil
            if pending.gen == pdfRenderGeneration {
                pending.apply()
            }
        }
        let wasInk = !livePoints.isEmpty
        activePathTrace = nil
        lastRawPoint = nil
        livePoints = []
        inkStream = InkStream()
        predictions = []
        predictionBridgeCount = 0
        previewDamage = .null
        eraserCenter = nil
        previousEraserPoint = nil
        externalCrossErasePrevPoints.removeAll()
        updateEraserCursorLayer(center: nil, settings: nil)
        let wasErasing = isErasing
        if isErasing {
            eraseGrid = nil
            viewportIndex = nil
            isErasing = false
            invalidateCache()
        }
        if !crossPageCanvases.isEmpty || !crossPageSegments.isEmpty {
            for canvas in crossPageCanvases.values { canvas.clearSpilloverPreview() }
            crossPageCanvases.removeAll()
            crossPageSegments.removeAll()
            activeCrossPage = nil
        }
        if !crossPageTapeCanvases.isEmpty {
            for canvas in crossPageTapeCanvases.values { canvas.setSpilloverTape(nil) }
            crossPageTapeCanvases.removeAll()
            crossPageTapeSamples.removeAll()
        }
        if isDrawingLasso { setCrossPageElevation(false) }
        isErasing = false
        isDrawingLasso = false
        isPendingOutsideLasso = false
        isMovingSelection = false
        handle = nil
        dragScale = 1
        dragY = 1
        dragAngle = 0
        translateDrag(.zero)
        lassoMaxViewTravel = 0
        moveOffset = .zero
        shapeStart = nil
        shapeCurrent = nil
        if !deferShapePreviewClear {
            renderShapePreviewLayer(stroke: nil)
        }
        pendingDragReveal = false
        pendingShapePreviewReveal = false
        if shapePreviewLayer.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shapePreviewLayer.isHidden = false
            CATransaction.commit()
        }
        clearAlignmentGuides()
        clearConnectorAnchorOverlay()
        connectorTargetsCache = []
        connectorStartBinding = nil
        connectorStartNormal = nil
        connectorEndBinding = nil
        connectorEndNormal = nil
        connectorCurveC1 = nil
        connectorCurveC2 = nil
        alignmentCandidates = []
        prewarmedAlignmentSignature = nil
        activeShapeVertexIndex = nil
        editingShapeBase = nil
        editingShapeUpdatedStroke = nil
        editingShapePoints = []
        activeDragEffectiveSelection = nil
        tapePoints = []
        resetLiveTapeMask()
        tapeSnapPreview = nil
        snapLineLockedAxis = nil
        if usesMetalWhiteboard {
            if !awaitingSurfaceHandoff {
                surface.isHidden = true
                surface.layer.contents = nil
            }
            if usingGPU {
                gpuInk?.cancelActiveStroke()
                usingGPU = false
            }
            if wasLasso { updateOutline() }
            else if !awaitingMetalHandoff && !awaitingSurfaceHandoff { renderMetalWhiteboard() }
            inkDamage = .null
            return
        }
        if wasLasso {
            updateOutline()
        } else if !wasInk && pendingTapes.isEmpty {
            if !(wasErasing && !isInfiniteWhiteboard && pdfAsyncRenderInFlight) {
                requestInkDisplay()
            }
        }
        else if !inkDamage.isNull || !pendingInk.isEmpty {
            if !inkDamage.isNull { requestInkDisplay(inkDamage) }
            if usingGPU {
                gpuInk?.cancelActiveStroke()
                usingGPU = false
            }
        }
        inkDamage = .null
    }

    private func updateRectangle(to p: CGPoint) {
        guard let a = lassoPolygon.first else { return }
        lassoPolygon = [a, CGPoint(x: p.x, y: a.y), p, CGPoint(x: a.x, y: p.y), a]
    }
    // MARK: Lasso (auto-closing start & end, accurate text/stroke/shape hit-testing)

    fileprivate func collectLassoHits(for polygon: [CGPoint]) -> (selection: LassoSelection, boxes: [CGRect], hits: [DiagnosticHit]) {
        let loopBounds = InkGeometry.bounds(of: polygon)
        let excluded = settingsProvider().excludedKinds
        func includes(_ stroke: InkStroke) -> Bool {
            !excluded.contains(stroke.tool == .highlighter ? "荧光笔" : (stroke.tool == .shape || stroke.shapeKind != nil ? "形状" : "手写"))
        }
        var hits: [DiagnosticHit] = []
        var result = LassoSelection(pageIndex: pageIndex)
        var boxes: [CGRect] = []
        let candidateStrokes: [InkStroke]
        if content.strokes.count >= 64 {
            if viewportIndex == nil { viewportIndex = EraseGrid(content.strokes) }
            candidateStrokes = viewportIndex?.visible(in: loopBounds.insetBy(dx: -8, dy: -8)) ?? content.strokes
        } else {
            candidateStrokes = content.strokes
        }
        for stroke in candidateStrokes where includes(stroke) && isEditable(stroke.layerID) {
            guard InkGeometry.strokeBounds(stroke).intersects(loopBounds) else { continue }
            if let hit = InkGeometry.polygonSelectsPolyline(polygon, points: stroke.points.map(\.cgPoint)) {
                hits.append(DiagnosticHit(kind: "stroke", id: stroke.id, point: hit))
                result.strokeIDs.insert(stroke.id)
                boxes.append(InkGeometry.strokeBounds(stroke))
            }
        }
        for text in content.texts where !excluded.contains("文本框") && isEditable(text.layerID) && text.locked != true {
            let rect = StrokeRenderer.actualTextRect(text)
            if let hit = InkGeometry.polygonSelectsRect(polygon, rect: rect) {
                hits.append(DiagnosticHit(kind: "text", id: text.id, point: hit))
                result.textIDs.insert(text.id)
                boxes.append(rect)
            }
        }
        for image in content.images where !excluded.contains("图片") && isEditable(image.layerID) {
            let rect = StrokeRenderer.rotatedBounds(CGRect(x: image.x, y: image.y, width: image.width, height: image.height), image.rotation)
            let transform = CGAffineTransform(translationX: image.x, y: image.y).rotated(by: image.rotation ?? 0)
            let inverse = transform.inverted()
            let localRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            if let local = InkGeometry.polygonSelectsRect(polygon.map { $0.applying(inverse) }, rect: localRect) {
                let hit = local.applying(transform)
                hits.append(DiagnosticHit(kind: "image", id: image.id, point: hit))
                result.imageIDs.insert(image.id)
                boxes.append(rect)
            }
        }
        for tape in content.tapes where !excluded.contains("胶带") && isEditable(tape.layerID) {
            if let hit = InkGeometry.polygonSelectsPolyline(polygon, points: tape.points.map(\.cgPoint)) {
                hits.append(DiagnosticHit(kind: "tape", id: tape.id, point: hit))
                result.tapeIDs.insert(tape.id)
                boxes.append(InkGeometry.bounds(of: tape.points.map(\.cgPoint)))
            }
        }
        var groups = Set<UUID>()
        for item in content.strokes where result.strokeIDs.contains(item.id) {
            if let id = item.groupID { groups.insert(id) }
        }
        for item in content.images where result.imageIDs.contains(item.id) {
            if let id = item.groupID { groups.insert(id) }
        }
        for item in content.texts where result.textIDs.contains(item.id) {
            if let id = item.groupID { groups.insert(id) }
        }
        for item in content.tapes where result.tapeIDs.contains(item.id) {
            if let id = item.groupID { groups.insert(id) }
        }
        if !groups.isEmpty {
            for item in content.strokes where includes(item) && isEditable(item.layerID) && item.groupID.map({ groups.contains($0) }) == true {
                if result.strokeIDs.insert(item.id).inserted { boxes.append(InkGeometry.strokeBounds(item)) }
            }
            for item in content.images where !excluded.contains("图片") && isEditable(item.layerID) && item.groupID.map({ groups.contains($0) }) == true {
                if result.imageIDs.insert(item.id).inserted { boxes.append(StrokeRenderer.rotatedBounds(CGRect(x:item.x,y:item.y,width:item.width,height:item.height),item.rotation)) }
            }
            for item in content.texts where !excluded.contains("文本框") && isEditable(item.layerID) && item.groupID.map({ groups.contains($0) }) == true {
                if result.textIDs.insert(item.id).inserted { boxes.append(StrokeRenderer.actualTextRect(item)) }
            }
            for item in content.tapes where !excluded.contains("胶带") && isEditable(item.layerID) && item.groupID.map({ groups.contains($0) }) == true {
                if result.tapeIDs.insert(item.id).inserted { boxes.append(InkGeometry.bounds(of:item.points.map(\.cgPoint))) }
            }
        }
        if !boxes.isEmpty {
            result.bounds = boxes.reduce(CGRect.null) { $0.union($1) }
        }
        return (result, boxes, hits)
    }

    private func finishLasso(allowCrossPageForward: Bool = true) {
        guard lassoPolygon.count > 2 else {
            lassoPolygon = []
            return
        }
        // Automatically connect end point back to start point.
        lassoPolygon = InkGeometry.closedPolygon(lassoPolygon)

        let loopBounds = InkGeometry.bounds(of: lassoPolygon)
        // Measure across the longest direction as well, so diagonal slivers cancel too.
        let screenScale = max(0.001, scaleX * zoomRenderScale)
        let start = lassoPolygon[0]
        var axis = CGPoint.zero
        var length: CGFloat = 0
        for point in lassoPolygon {
            let dx = point.x-start.x, dy = point.y-start.y
            let d = hypot(dx,dy)
            if d > length { length = d; axis = CGPoint(x:dx/d,y:dy/d) }
        }
        var low: CGFloat = 0, high: CGFloat = 0
        for point in lassoPolygon {
            let offset = (point.y-start.y)*axis.x - (point.x-start.x)*axis.y
            low = min(low,offset)
            high = max(high,offset)
        }
        guard min(loopBounds.width,loopBounds.height,high-low)*screenScale >= 5,
              loopBounds.width*loopBounds.height*screenScale*screenScale >= 100 else {
            clearSelection()
            return
        }
        let localScan = collectLassoHits(for: lassoPolygon)
        var result = localScan.selection
        var boxes = localScan.boxes
        let hits = localScan.hits
        let hitBoxes = boxes
        let hadGroupedExpansion = result.strokeIDs.count + result.imageIDs.count + result.textIDs.count + result.tapeIDs.count > hits.count
        if hadGroupedExpansion && !boxes.isEmpty {
            let box = boxes.reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -3, dy: -3)
            lassoPolygon = InkGeometry.closedPolygon(controls(box))
        }
        textModel?.trace.add(rectangleOutline ? "rectangle" : "lasso", hits.isEmpty ? "miss" : "hit",
                             pageIndex, path: lassoPolygon, hits: hits, bounds: hitBoxes)

        // Check adjacent seamless PDF pages whenever the lasso loop extends across page boundaries!
        let crossesPageEdge = loopBounds.minY < 0 || loopBounds.maxY > pageSize.height
            || loopBounds.minX < 0 || loopBounds.maxX > pageSize.width
        if allowCrossPageForward, !isInfiniteWhiteboard, crossesPageEdge {
            let viewPoly = lassoPolygon.map { viewPoint(fromPage: $0) }
            let neighbors = onCrossPageNeighbors?(self) ?? []
            var neighborHits: [(canvas: InkCanvasView, convertedPoly: [CGPoint], selection: LassoSelection, dx: Double, dy: Double)] = []
            for nb in neighbors where nb !== self && nb.pageIndex != pageIndex {
                let nbPoly = viewPoly.map { vp in nb.pagePoint(from: convert(vp, to: nb)) }
                let nbBounds = InkGeometry.bounds(of: nbPoly)
                let nbPageRect = CGRect(origin: .zero, size: nb.pageSize).insetBy(dx: -24, dy: -24)
                guard nbBounds.intersects(nbPageRect) else { continue }
                let nbScan = nb.collectLassoHits(for: nbPoly)
                if !nbScan.selection.isEmpty {
                    let nbOriginInSelfView = convert(CGPoint.zero, from: nb)
                    let nbOriginInSelfPage = pagePoint(from: nbOriginInSelfView)
                    neighborHits.append((
                        canvas: nb,
                        convertedPoly: nbPoly,
                        selection: nbScan.selection,
                        dx: Double(nbOriginInSelfPage.x),
                        dy: Double(nbOriginInSelfPage.y)
                    ))
                }
            }
            if result.isEmpty && neighborHits.count == 1, let single = neighborHits.first {
                clearSelection(notify: false)
                single.canvas.adoptCrossPageLasso(single.convertedPoly, rectangular: rectangleOutline)
                return
            } else if !neighborHits.isEmpty, let consolidate = onConsolidateCrossPageLasso {
                let entries = neighborHits.map { (sourcePage: $0.canvas.pageIndex, selection: $0.selection, dx: $0.dx, dy: $0.dy) }
                result = consolidate(pageIndex, result, entries)
                boxes = result.bounds.isEmpty ? [] : [result.bounds]
            } else if result.isEmpty, let lookup = onCrossPageLookup {
                let centerView = viewPoint(fromPage: CGPoint(x: loopBounds.midX, y: loopBounds.midY))
                let crossTarget = lookup(centerView, self)
                    ?? viewPoly.compactMap { lookup($0, self) }.first
                if let cross = crossTarget, cross.canvas !== self {
                    let converted = viewPoly.map { vp in
                        cross.canvas.pagePoint(from: convert(vp, to: cross.canvas))
                    }
                    clearSelection(notify: false)
                    cross.canvas.adoptCrossPageLasso(converted, rectangular: rectangleOutline)
                    return
                }
            }
        }

        if result.isEmpty {
            // Empty region is still a selection: 拷贝 screenshots it.
            result.bounds = InkGeometry.bounds(of: lassoPolygon)
            isShapeVertexEditMode = false
            textModel?.selectionCanvas = self
            selection = result
            onSelectionChanged?(result)
            updateOutline()
        } else {
            if !boxes.isEmpty {
                result.bounds = boxes.reduce(CGRect.null) { $0.union($1) }
            }
            // Encircling a shape with the lasso ALWAYS keeps standard lasso selection (NOT tap-to-edit shape mode).
            isShapeVertexEditMode = false
            textModel?.newlyInsertedSelectionIDs.removeAll()
            if let corners = imageCorners(result) {
                rectangleOutline = true
                lassoPolygon = corners
                orientedSelectionCorners = Array(corners.prefix(4))
                selectionCumulativeAngle = corners.count >= 2 ? atan2(corners[1].y - corners[0].y, corners[1].x - corners[0].x) : 0
            } else {
                orientedSelectionCorners = controls(InkGeometry.bounds(of: lassoPolygon))
                selectionCumulativeAngle = 0
            }
            textModel?.selectionCanvas = self
            selection = result
            onSelectionChanged?(result)
            updateOutline()
            var prewarmEff = effectiveSelection(for: result)
            prewarmEff.bounds = result.bounds
            prewarmSelectionDragCaches(for: prewarmEff)
        }
    }

    private func matchesTape(_ tape: TapeAnnotation, at point: CGPoint) -> Bool {
        guard tape.points.count > 1 else { return false }
        if tape.isFilledShape == true {
            let poly = tape.points.map(\.cgPoint)
            if InkGeometry.pointInPolygon(point, polygon: poly) { return true }
        }
        for index in 0..<(tape.points.count - 1) {
            let distance = BrushMath.distance(
                from: point,
                toSegment: tape.points[index].cgPoint,
                tape.points[index + 1].cgPoint)
            if distance <= tape.width / 2 { return true }
        }
        return false
    }

    private func tape(at point: CGPoint) -> TapeAnnotation? {
        content.tapes.last { matchesTape($0, at: point) }
    }

    private func tapeHit(at point: CGPoint) -> (page: Int, tape: TapeAnnotation)? {
        if let local = tape(at: point) {
            return (pageIndex, local)
        }
        for slice in crossPageOverflow {
            let np = CGPoint(x: point.x - slice.offset.x, y: point.y - slice.offset.y)
            if let found = slice.tapes.last(where: { matchesTape($0, at: np) }) {
                return (slice.sourcePage, found)
            }
        }
        return nil
    }

    // MARK: Stroke sampling

    /// Asynchronously backfills true hardware Pencil `force / altitude / azimuth / roll` when iPadOS
    /// delivers estimated-property updates, strictly restricted to unsealed live tail vertices so
    /// already-frozen committed geometry NEVER shifts.
    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        guard snapPreview == nil, !didTriggerSmartFill, !estimatedPointIndices.isEmpty, !livePoints.isEmpty else { return }
        let lockedFloor = usingGPU ? (gpuInk?.unsealedPointFloor ?? 0) : 0
        var updated = false
        for sample in touches {
            guard let key = sample.estimationUpdateIndex,
                  let idx = estimatedPointIndices[key] else { continue }
            if sample.estimatedPropertiesExpectingUpdates.isEmpty {
                estimatedPointIndices.removeValue(forKey: key)
            }
            guard idx >= lockedFloor, idx < livePoints.count else { continue }
            if !sample.estimatedProperties.contains(.force), sample.type == .pencil, sample.maximumPossibleForce > 0 {
                livePoints[idx].pressure = BrushMath.clamp(Double(sample.force / sample.maximumPossibleForce), 0.03, 1.0)
                updated = true
            }
            if !sample.estimatedProperties.contains(.altitude) {
                livePoints[idx].altitude = Double(sample.altitudeAngle)
                updated = true
            }
            if !sample.estimatedProperties.contains(.azimuth) {
                var az = Double(sample.azimuthAngle(in: self))
                if #available(iOS 17.5, *), sample.type == .pencil, lockedTool == .pencil {
                    az += Double(sample.rollAngle)
                }
                livePoints[idx].azimuth = az
                updated = true
            }
        }
        if updated, let tool = lockedTool, tool.isDrawingTool {
            if tool == .pencil {
                gpuInk?.invalidatePencilLiveCache()
            }
            let settings = settingsProvider()
            _ = showLiveInk(tool, settings: settings)
        }
    }

    /// Computes the sustained pressed stroke-body tangent & speed over `4..14pt` of history prior to
    /// lift unloading, immune to penultimate airborne piezo-relaxation hooks.
    private func sustainedStrokeBodyVector(viewScale: Double) -> (dx: Double, dy: Double, len: Double, speedPt: Double)? {
        guard livePoints.count >= 2 else { return nil }
        let endIdx = livePoints.count - 1
        var anchorIdx = max(0, endIdx - 1)
        var bestIdx = anchorIdx
        var accPt = 0.0
        while anchorIdx > 0 && accPt < 14.0 {
            let a = livePoints[anchorIdx - 1], b = livePoints[anchorIdx]
            accPt += hypot(b.x - a.x, b.y - a.y) * viewScale
            anchorIdx -= 1
            if accPt >= 3.5 { bestIdx = anchorIdx }
        }
        let head = livePoints[endIdx]
        let tail = livePoints[bestIdx]
        let dx = head.x - tail.x
        let dy = head.y - tail.y
        let len = hypot(dx, dy)
        guard len > 1e-4 else { return nil }
        let dt = max(0.002, head.time - tail.time)
        return (dx, dy, len, (len * viewScale) / dt)
    }

    private func append(touch: UITouch, event: UIEvent?, settings: ToolSettings) {
        predictions.removeAll(keepingCapacity: true)
        predictionBridgeCount = 0
        let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
        let viewScale = Double(max(0.01, scaleX * zoomRenderScale))
        let isCal = (lockedTool == .calligraphyBrush)

        for sample in coalesced {
            if let last = livePoints.last, sample.timestamp - strokeStartTime <= last.time { continue }
            let sampleRawForce: Double = (sample.type == .pencil && sample.maximumPossibleForce > 0)
                ? BrushMath.clamp(Double(sample.force / sample.maximumPossibleForce), 0.0, 1.0)
                : 0.5
            if sample.phase != .ended && sample.phase != .cancelled {
                peakStrokeForce = max(peakStrokeForce, sampleRawForce)
            }

            // Piezo strain-gauge unload hook cutoff: on `touch.phase == .ended`, Apple Pencil often emits
            // 1-2 penultimate `.moved` coalesced samples with dropping force (< 0.065) while the hand is
            // already swinging sideways/backwards toward the next stroke (`diag_B45CECE7` 12-45pt hooks).
            if touch.type == .pencil, touch.phase == .ended, !livePoints.isEmpty,
               sample.phase != .ended, sample.phase != .cancelled,
               let prevRaw = lastRawPoint,
               (touch.timestamp - sample.timestamp) <= 0.020 {
                let isUnloading = sampleRawForce < 0.065 || (sampleRawForce < 0.11 && sampleRawForce < peakStrokeForce * 0.24)
                if isUnloading {
                    let p = pagePoint(from: sample.preciseLocation(in: self))
                    let dx = Double(p.x) - prevRaw.x
                    let dy = Double(p.y) - prevRaw.y
                    let stepLen = hypot(dx, dy)
                    let stepPt = stepLen * viewScale
                    let dt = max(0.0005, sample.timestamp - strokeStartTime - prevRaw.time)
                    let stepSpeedPt = stepPt / dt
                    if let body = sustainedStrokeBodyVector(viewScale: viewScale), stepLen > 1e-4 {
                        let cosBody = (dx * body.dx + dy * body.dy) / (stepLen * body.len)
                        if cosBody < 0.68 || stepPt > (isCal ? 5.5 : 3.5) || stepSpeedPt > max(body.speedPt * 1.45, 750.0) {
                            if var tr = activePathTrace {
                                tr.liftAction = String(format: "unload_hook_cut(%.2fpt)", stepPt)
                                activePathTrace = tr
                            }
                            InkDiagnostics.shared.record("lift unload_hook_cut pt=\(String(format: "%.2f", stepPt)) cos=\(String(format: "%.2f", cosBody)) force=\(String(format: "%.3f", sampleRawForce))")
                            break
                        }
                    }
                }
            }

            // Strict forward-only `.ended` / zero-force lift gate: eliminates 12-45pt airborne adhesion hooks
            // toward the next character on pen & calligraphy lifts while preserving clean forward tips.
            if touch.type == .pencil, !livePoints.isEmpty,
               sample.phase == .ended || sample.phase == .cancelled ||
               (touch.phase == .ended && (sample.timestamp >= touch.timestamp || sample.force <= 0)) {
                if sample.phase != .cancelled,
                   let last = livePoints.last,
                   let prevRaw = lastRawPoint {
                    let p = pagePoint(from: sample.preciseLocation(in: self))
                    let dt = sample.timestamp - strokeStartTime - prevRaw.time
                    let dx = Double(p.x) - prevRaw.x
                    let dy = Double(p.y) - prevRaw.y
                    let stepLen = hypot(dx, dy)
                    let stepPt = stepLen * viewScale
                    let liftSpeedPt = dt > 0.0005 ? (stepPt / dt) : Double.infinity
                    let maxLiftStepPt = isCal ? 4.2 : 2.6
                    let acceptLift: Bool
                    if let body = sustainedStrokeBodyVector(viewScale: viewScale), stepLen > 1e-4 {
                        let cosBody = (dx * body.dx + dy * body.dy) / (stepLen * body.len)
                        let minCos = isCal ? 0.76 : 0.82
                        let maxSpeed = max(body.speedPt * (isCal ? 1.45 : 1.25), isCal ? 780.0 : 560.0)
                        acceptLift = dt > 0.0005 && dt <= 0.016 && stepPt >= 0.25 && stepPt <= maxLiftStepPt
                            && cosBody >= minCos && liftSpeedPt <= maxSpeed
                    } else {
                        acceptLift = dt > 0.0005 && dt <= 0.014 && stepPt >= 0.25 && stepPt <= (isCal ? 3.2 : 2.0)
                            && liftSpeedPt <= (isCal ? 680.0 : 480.0)
                    }
                    if acceptLift {
                        var tipAz = Double(sample.azimuthAngle(in: self))
                        if #available(iOS 17.5, *), sample.type == .pencil, lockedTool == .pencil {
                            tipAz += Double(sample.rollAngle)
                        }
                        var tip = InkPoint(
                            x: Double(p.x),
                            y: Double(p.y),
                            pressure: isCal ? 0.03 : max(0.03, min(last.pressure, last.pressure * 0.65)),
                            altitude: Double(sample.altitudeAngle),
                            azimuth: tipAz,
                            time: sample.timestamp - strokeStartTime
                        )
                        lastRawPoint = tip
                        tip.time = max(tip.time, (livePoints.last?.time ?? 0) + 0.0005)
                        livePoints.append(tip)
                        liveWorldBounds = liveWorldBounds.isNull
                            ? CGRect(x: tip.x, y: tip.y, width: 0.01, height: 0.01)
                            : liveWorldBounds.union(CGRect(x: tip.x, y: tip.y, width: 0.01, height: 0.01))
                        if var tr = activePathTrace {
                            tr.liftAction = String(format: "coalesced_accept(%.2fpt)", stepPt)
                            activePathTrace = tr
                        }
                        continue
                    }
                    let gap = hypot(p.x - last.x, p.y - last.y) * scaleX * zoomRenderScale
                    if var tr = activePathTrace {
                        tr.liftAction = String(format: "coalesced_ignore(%.2fpt)", gap)
                        activePathTrace = tr
                    }
                    InkDiagnostics.shared.record("lift ignored_pt=\(gap) force=\(sample.force) dt_ms=\((sample.timestamp - strokeStartTime - last.time) * 1000)")
                } else if let last = livePoints.last {
                    let p = pagePoint(from: sample.preciseLocation(in: self))
                    let gap = hypot(p.x - last.x, p.y - last.y) * scaleX * zoomRenderScale
                    InkDiagnostics.shared.record("lift ignored_pt=\(gap) force=\(sample.force) dt_ms=\((sample.timestamp - strokeStartTime - last.time) * 1000)")
                }
                continue
            }
            if let point = inkPoint(from: sample, settings: settings, filtered: true) {
                let location = pagePoint(from: sample.preciseLocation(in: self))
                tipPredictor.ingestRaw(x: Double(location.x), y: Double(location.y), timestamp: sample.timestamp, rawForce: sampleRawForce)
                if let last = livePoints.last,
                   hypot(point.x - last.x, point.y - last.y) * scaleX * zoomRenderScale < 0.15 {
                    continue
                }
                var real = point
                if let last = livePoints.last {
                    let dt = max(0.001, point.time - last.time)
                    // Keep smooth upward rise while tracking fast Pencil release without tail lag.
                    let riseLimit = min(0.30, 0.035 + dt * 10)
                    let dropLimit = min(0.45, 0.065 + dt * 18)
                    real.pressure = BrushMath.clamp(point.pressure, last.pressure - dropLimit, last.pressure + riseLimit)
                }
                var raw = real
                raw.x = location.x
                raw.y = location.y
                lastRawPoint = raw
                let newIdx = livePoints.count
                livePoints.append(real)
                liveWorldBounds = liveWorldBounds.isNull
                    ? CGRect(x: real.x, y: real.y, width: 0.01, height: 0.01)
                    : liveWorldBounds.union(CGRect(x: real.x, y: real.y, width: 0.01, height: 0.01))
                if let estKey = sample.estimationUpdateIndex, !sample.estimatedPropertiesExpectingUpdates.isEmpty {
                    estimatedPointIndices[estKey] = newIdx
                }
            }
        }
        // On lift, only close tiny forward residual smoothing lag (<= 2.4pt) aligned with sustained body tangent.
        if touch.phase == .ended, lockedTool != .pencil,
           let raw = lastRawPoint, let filtered = livePoints.last, livePoints.count >= 2 {
            let dx = raw.x - filtered.x
            let dy = raw.y - filtered.y
            let dLen = hypot(dx, dy)
            let lagPt = dLen * viewScale
            let restGap = touch.timestamp - strokeStartTime - raw.time
            if lagPt >= 0.25 && lagPt <= 2.4 && restGap <= 0.022,
               let body = sustainedStrokeBodyVector(viewScale: viewScale), dLen > 1e-4 {
                let align = (dx * body.dx + dy * body.dy) / (dLen * body.len)
                if align >= 0.72 {
                    let endTime = max(filtered.time + 0.001, raw.time)
                    livePoints.append(InkPoint(
                        x: raw.x,
                        y: raw.y,
                        pressure: max(0.03, filtered.pressure * 0.55),
                        altitude: raw.altitude,
                        azimuth: raw.azimuth,
                        time: endTime
                    ))
                    if var tr = activePathTrace {
                        tr.liftAction = String(format: "residual_bridge(%.2fpt)", lagPt)
                        activePathTrace = tr
                    }
                }
            }
        }
        // Zero-Lag Ink v3 Universal Transient Predictor (ALL brushes: C1 Hermite filter-lag bridge +
        // VSync-targeted Curvature-Holt + UIKit predictedTouches hybrid; never mutates committed `livePoints`).
        guard touch.phase == .moved, livePoints.count >= 2,
              let tip = lastRawPoint else { return }
        let rawForce = (touch.type == .pencil && touch.maximumPossibleForce > 0)
            ? BrushMath.clamp(Double(touch.force / touch.maximumPossibleForce), 0.0, 1.0)
            : tip.pressure
        let screenHz = Double(max(60, window?.screen.maximumFramesPerSecond ?? 60))
        var osPredicted: [InkPoint] = []
        if touch.type == .pencil, let predicted = event?.predictedTouches(for: touch) {
            osPredicted.reserveCapacity(min(4, predicted.count))
            for sample in predicted.prefix(4) {
                if let pt = inkPoint(from: sample, settings: settings, filtered: false), pt.time > tip.time {
                    osPredicted.append(pt)
                }
            }
        }
        let predRes = tipPredictor.predict(
            tool: lockedTool ?? settings.selectedTool,
            filteredPoints: livePoints,
            rawTip: tip,
            instantaneousForce: rawForce,
            osPredicted: osPredicted,
            pixelScale: viewScale,
            screenHz: screenHz,
            lastTouchTimestamp: touch.timestamp,
            targetPresentationTimestamp: gpuInk?.nextTargetPresentationTimestamp
        )
        predictions = predRes.points
        predictionBridgeCount = predRes.bridgeCount
    }

    private func inkPoint(from touch: UITouch, settings: ToolSettings, filtered: Bool) -> InkPoint? {
        let location: CGPoint
        var bypassFilterForMeasuringTool = false
        if var lock = activeMeasuringSnapLock {
            let winPt = touch.preciseLocation(in: nil)
            let snappedWin = MeasuringToolController.shared.project(windowPoint: winPt, lock: &lock)
            activeMeasuringSnapLock = lock
            location = pagePoint(from: convert(snappedWin, from: nil))
            bypassFilterForMeasuringTool = true
        } else {
            location = pagePoint(from: touch.preciseLocation(in: self))
        }
        var pressure: Double
        if touch.type == .pencil, touch.maximumPossibleForce > 0 {
            pressure = BrushMath.clamp(Double(touch.force / touch.maximumPossibleForce), 0.03, 1)
        } else {
            let activeFallbackTool = lockedTool ?? settings.selectedTool
            pressure = activeFallbackTool == .aeroPen ? 0.12 : (activeFallbackTool == .calligraphyBrush ? 0.34 : 0.5)
        }
        var x = Double(location.x)
        var y = Double(location.y)
        if filtered && !bypassFilterForMeasuringTool {
            let activeTool = lockedTool ?? settings.selectedTool
            let strongLevel: Double
            if activeTool == .laserPointer || activeTool == .aeroPen || activeTool == .calligraphyBrush || activeTool == .inkFeather || activeTool == .fountainPen {
                let smoothStrength: Double
                let stability: Double
                switch activeTool {
                case .aeroPen:
                    smoothStrength = settings.aeroAutoSmooth
                    stability = settings.aeroStability
                case .calligraphyBrush:
                    smoothStrength = 0.0
                    stability = settings.calligraphyStability
                case .laserPointer:
                    smoothStrength = settings.aeroAutoSmooth
                    stability = settings.stabilization(for: .aeroPen)
                default:
                    let toolStab = settings.stabilization(for: activeTool)
                    smoothStrength = toolStab
                    stability = toolStab
                }
                let limitStrength = BrushMath.clamp(max(stability, smoothStrength), 0, 1)
                strongLevel = limitStrength
                let (fx, fy) = flowFilter.filter(x: x, y: y, timestamp: touch.timestamp, autoSmooth: smoothStrength, stability: stability)
                x = fx
                y = fy
            } else {
                let stabilization = BrushMath.clamp(settings.stabilization(for: activeTool), 0, 1)
                strongLevel = stabilization
                if stabilization >= 0.02 {
                    let params = OneEuroFilter.parameters(stabilization: stabilization, ballpoint: activeTool == .ballpoint)
                    x = filterX.filter(x, timestamp: touch.timestamp,
                                       minCutoff: params.minCutoff, beta: params.beta)
                    y = filterY.filter(y, timestamp: touch.timestamp,
                                       minCutoff: params.minCutoff, beta: params.beta)
                }
            }
            // Stabilization-proportional leash: 0% bypasses filtering completely; higher stabilization
            // gives FlowBezier / OneEuro genuine headroom (up to ~27.6pt at 100%) to smooth tremor.
            stabilizerX = x
            stabilizerY = y
            stabilizerTime = touch.timestamp
            if touch.type == .pencil && strongLevel >= 0.02 {
                let dx = x - location.x, dy = y - location.y
                let distance = hypot(dx, dy) * scaleX * zoomRenderScale
                let allowance = activeTool == .calligraphyBrush
                    ? (1.1 + 7.5 * pow(strongLevel, 1.25))
                    : (1.6 + 26.0 * pow(strongLevel, 1.35))
                if distance > allowance {
                    x = location.x + dx * allowance / distance
                    y = location.y + dy * allowance / distance
                    stabilizerX = x
                    stabilizerY = y
                    if activeTool == .laserPointer || activeTool == .aeroPen || activeTool == .calligraphyBrush || activeTool == .inkFeather || activeTool == .fountainPen {
                        flowFilter.clampTo(x: x, y: y)
                    } else {
                        filterX.clampValue(x)
                        filterY.clampValue(y)
                    }
                }
            }
            // Fast pressure response (<8ms lag) prevents peak corner force from bleeding into stroke tails.
            pressure = filterPressure.filter(pressure, timestamp: touch.timestamp,
                                             minCutoff: 16, beta: 0.45)
        }
        var azimuth = Double(touch.azimuthAngle(in: self))
        if #available(iOS 17.5, *), touch.type == .pencil,
           (lockedTool ?? settings.selectedTool) == .pencil {
            azimuth += Double(touch.rollAngle)
        }
        return InkPoint(
            x: x, y: y,
            pressure: BrushMath.clamp(pressure, 0, 1),
            altitude: Double(touch.altitudeAngle),
            azimuth: azimuth,
            time: touch.timestamp - strokeStartTime
        )
    }

    private func makeStroke(points: [InkPoint], tool: ToolKind, settings: ToolSettings) -> InkStroke {
        var stroke = InkStroke(
            tool: tool,
            colorHex: settings.colorHex(for: tool),
            baseWidth: settings.width(for: tool),
            pressureSensitivity: tool == .pencil ? settings.pencilPressureSensitivity : settings.pressureSensitivity,
            nibAngleDegrees: nil, followsPencil: settings.followsPencil,
            tipSharpness: settings.tipSharpness,
            velocityThinning: settings.velocityThinning,
            points: points,
            layerID: activeLayerID,
            tiltShading: settings.tiltShading,
            minWidthFactor: settings.minWidthFactor,
            lineStyle: settings.lineStyle(for: tool),
            highlighterOpacity: tool == .highlighter ? settings.highlighterOpacity : nil,
            inkVersion: tool == .pencil ? 11 : 2, landingWidthRatio: landingRatio
        )
        if tool == .pencil {
            stroke.graphiteSeed = graphiteSeed
            stroke.pencilOpacity = settings.pencilOpacity
        }
        if (tool == .aeroPen || tool == .highlighter) && stroke.lineStyle == .variable {
            stroke.calibratedPressure = true
        }
        if tool == .highlighter && stroke.lineStyle == .variable {
            stroke.inkVersion = 10
            stroke.nibAngleDegrees = 35.0
            stroke.flowFlex = settings.aeroFlex
            stroke.flowChisel = settings.aeroChisel
            stroke.flowTaper = 0.0 // Never pinch/shrink highlighter ends!
        }
        if tool == .fountainPen, stroke.lineStyle == .variable, let first = points.first {
            stroke.inkVersion = 5
            stroke.flowFlex = settings.pressureSensitivity
            stroke.flowTaper = settings.tipSharpness
            stroke.flowChisel = settings.followsPencil ? 0.28 : 0.12
            let actual = BrushMath.entryWidth(stroke, first) / stroke.baseWidth
            stroke.landingWidthRatio = min(landingRatio ?? actual, actual)
        } else if tool == .aeroPen {
            stroke.inkVersion = stroke.lineStyle == .variable ? 10 : 5
            stroke.nibAngleDegrees = 35.0
            stroke.flowFlex = settings.aeroFlex
            stroke.flowTaper = settings.aeroTaper
            stroke.flowChisel = settings.aeroChisel
            if stroke.inkVersion == 10 {
                stroke.landingWidthRatio = nil
                if let first = points.first {
                    let ratio = BrushMath.entryWidth(stroke, first) / stroke.baseWidth
                    stroke.landingWidthRatio = ratio
                }
            } else if let first = points.first {
                let actual = BrushMath.entryWidth(stroke, first) / stroke.baseWidth
                stroke.landingWidthRatio = min(landingRatio ?? actual, actual)
            }
        } else if tool == .calligraphyBrush {
            stroke.inkVersion = 10
            stroke.calibratedPressure = true
            stroke.nibAngleDegrees = 45.0
            stroke.flowFlex = settings.calligraphyFlex
            stroke.flowTaper = settings.calligraphyTaper
            stroke.flowChisel = settings.calligraphyChisel
            stroke.flowEntry = settings.calligraphyEntry
            stroke.landingWidthRatio = nil
            if let first = points.first {
                let ratio = BrushMath.entryWidth(stroke, first) / stroke.baseWidth
                stroke.landingWidthRatio = ratio
            }
        } else if tool == .inkFeather {
            stroke.inkVersion = 6
            stroke.flowFlex = settings.featherFlex
            stroke.flowTaper = 0.42
            stroke.flowInkDensity = settings.featherInkDensity
            stroke.flowTiltShade = settings.featherTiltShade
            stroke.flowFeatherGrain = settings.featherGrain
            if let first = points.first {
                let actual = BrushMath.entryWidth(stroke, first) / stroke.baseWidth
                stroke.landingWidthRatio = min(landingRatio ?? actual, actual)
            }
        }
        return stroke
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

    private func tapeIntersectsEraser(_ tape: TapeAnnotation, from start: CGPoint, to end: CGPoint, radius: Double) -> Bool {
        let reach = radius + tape.width / 2
        let pts = tape.points.map(\.cgPoint)
        if tape.isFilledShape == true && (InkGeometry.pointInPolygon(end, polygon: pts) || InkGeometry.pointInPolygon(start, polygon: pts)) {
            return true
        }
        if pts.contains(where: { BrushMath.distance(from: $0, toSegment: start, end) <= reach }) { return true }
        return zip(pts, pts.dropFirst()).contains { a, b in
            InkGeometry.segmentsIntersect(start, end, a, b)
            || BrushMath.distance(from: end, toSegment: a, b) <= reach
            || BrushMath.distance(from: start, toSegment: a, b) <= reach
        }
    }

    // MARK: - Pressure-Sensitive Eraser & Scribble-to-Erase (GoodNotes / Freenotes)

    private func updatePressureEraserScale(for touch: UITouch, settings: ToolSettings, reset: Bool) {
        guard settings.pressureEraserEnabled,
              touch.type == .pencil,
              touch.maximumPossibleForce > 0 else {
            pressureEraserScale = 1.0
            return
        }
        let normForce = BrushMath.clamp(Double(touch.force / touch.maximumPossibleForce), 0.0, 1.0)
        let sens = BrushMath.clamp(settings.pressureEraserSensitivity, 0.0, 1.0)
        // Light press narrows to ~0.48x for surgical erasing; firm press expands up to ~2.35x scaled by sensitivity
        let target = CGFloat(BrushMath.clamp(0.55 + (normForce - 0.25) * (0.75 + sens * 1.45), 0.45, 2.35))
        if reset {
            pressureEraserScale = target
        } else {
            pressureEraserScale = pressureEraserScale * 0.65 + target * 0.35
        }
    }

    /// While using a writing tool with Apple Pencil + Pressure Eraser enabled,
    /// a firm press-and-hold near touchdown seamlessly morphs the active touch into `.eraser`
    /// and automatically restores the pen on lift.
    private func tryActivatePressureEraserFromPen(touch: UITouch, settings: ToolSettings) -> Bool {
        guard settings.pressureEraserEnabled,
              touch.type == .pencil,
              touch.maximumPossibleForce > 0,
              activeMeasuringSnapLock == nil,
              snapPreview == nil,
              !isSmartHighlightingPDF else { return false }

        let elapsed = touch.timestamp - strokeStartTime
        guard elapsed <= 0.65 else {
            pressureEraserHoldStart = nil
            return false
        }
        let viewLoc = touch.location(in: self)
        let travel = hypot(viewLoc.x - pressureEraserOriginView.x, viewLoc.y - pressureEraserOriginView.y)
        guard travel <= 20 else {
            pressureEraserHoldStart = nil
            return false
        }

        let normForce = BrushMath.clamp(Double(touch.force / touch.maximumPossibleForce), 0.0, 1.0)
        let sens = BrushMath.clamp(settings.pressureEraserSensitivity, 0.0, 1.0)
        // Higher sensitivity lowers the required trigger force (0% -> 0.90, 55% -> 0.67, 100% -> 0.48)
        let triggerForce = 0.90 - sens * 0.42
        guard normForce >= triggerForce else {
            pressureEraserHoldStart = nil
            return false
        }

        if let holdStart = pressureEraserHoldStart {
            guard touch.timestamp - holdStart >= 0.14 else { return false }
        } else {
            pressureEraserHoldStart = touch.timestamp
            return false
        }

        // Morph this touch seamlessly into Eraser mode!
        pressureEraserHoldStart = nil
        smartFillTimer?.invalidate(); smartFillTimer = nil
        smartHighlightTimer?.invalidate(); smartHighlightTimer = nil
        snapTimer?.invalidate(); snapTimer = nil
        livePoints = []
        predictions = []
        gpuInk?.resetUnsealedActiveStroke()
        usingGPU = false
        if !crossPageCanvases.isEmpty {
            for (_, c) in crossPageCanvases { c.clearSpilloverPreview() }
            crossPageCanvases.removeAll()
            crossPageSegments.removeAll()
        }
        if !isInfiniteWhiteboard {
            surface.layer.contents = nil
            surface.setNeedsDisplay()
        } else if surface.layer.contents != nil {
            surface.layer.contents = nil
            surface.isHidden = true
        }

        lockedTool = .eraser
        suppressedEmptyLayerErase = false
        isErasing = true
        seamBridgeLayer.isHidden = true
        let grid = EraseGrid(strokes)
        viewportIndex = grid
        eraseGrid = grid
        updatePressureEraserScale(for: touch, settings: settings, reset: true)
        onEraseBegan?(pageIndex)
        let pt = pagePoint(from: viewLoc)
        applyEraser(at: pt, settings: settings)
        updateEraserCursorLayer(center: pt, settings: settings)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        textModel?.showGestureToast(L10n("压感橡皮已触发"))
        return true
    }

    /// GoodNotes / Freenotes style Scribble-to-Erase: detects rapid back-and-forth zigzag scribbling
    /// that overlaps existing editable strokes, erases those strokes cleanly in one undo step,
    /// and discards the scribble itself. Zero false triggers on blank paper or normal cursive writing.
    private func tryScribbleErase(with points: [InkPoint], settings: ToolSettings) -> Bool {
        guard isScribbleEraseGesture(points) else { return false }

        // Build scribble bounding box & test against existing editable strokes/markups/tapes
        let cgPts = points.map(\.cgPoint)
        let box = InkGeometry.bounds(of: cgPts).insetBy(dx: -10, dy: -10)
        let hitTol = max(7.0, Double(10.0 / max(0.01, scaleX * zoomRenderScale)))

        let grid = EraseGrid(content.strokes)
        var hitStrokeIDs = Set<UUID>()
        for idx in grid.candidates(in: box) {
            let st = grid.original[idx]
            guard isEditable(st.layerID) else { continue }
            var hit = false
            // Subsample scribble segments to keep check O(K) < 0.5ms
            let strideStep = max(1, cgPts.count / 40)
            var i = 0
            while i < cgPts.count {
                let p = cgPts[i]
                if BrushMath.strokeHit(st, center: p, radius: hitTol) {
                    hit = true
                    break
                }
                i += strideStep
            }
            if hit {
                hitStrokeIDs.insert(st.id)
            }
        }

        // Also allow scribble-erasing PDF text markups & tapes if intersected
        var hitMarkupIDs = Set<UUID>()
        for m in content.pdfMarkups where isEditable(m.layerID) {
            if m.unionBounds.intersects(box) {
                if cgPts.contains(where: { pt in m.rects.contains { $0.insetBy(dx: -4, dy: -4).contains(pt) } }) {
                    hitMarkupIDs.insert(m.id)
                }
            }
        }
        var hitTapeIDs = Set<UUID>()
        for t in content.tapes where isEditable(t.layerID) {
            let tBox = InkGeometry.bounds(of: t.points.map(\.cgPoint)).insetBy(dx: -t.width, dy: -t.width)
            if tBox.intersects(box) {
                if cgPts.contains(where: { tapeIntersectsEraser(t, from: $0, to: $0, radius: hitTol) }) {
                    hitTapeIDs.insert(t.id)
                }
            }
        }

        // CRITICAL: Never discard user's stroke if it did not actually scribble over existing content!
        guard !hitStrokeIDs.isEmpty || !hitMarkupIDs.isEmpty || !hitTapeIDs.isEmpty else {
            return false
        }

        // Clear live scribble ink immediately
        livePoints = []
        predictions = []
        gpuInk?.resetUnsealedActiveStroke()
        usingGPU = false
        if !crossPageCanvases.isEmpty {
            for (_, c) in crossPageCanvases { c.clearSpilloverPreview() }
            crossPageCanvases.removeAll()
            crossPageSegments.removeAll()
        }
        if !isInfiniteWhiteboard {
            surface.layer.contents = nil
            surface.setNeedsDisplay()
        } else {
            surface.layer.contents = nil
            surface.isHidden = true
        }

        onEraseBegan?(pageIndex)
        if !hitStrokeIDs.isEmpty {
            content.strokes.removeAll { hitStrokeIDs.contains($0.id) }
        }
        if !hitMarkupIDs.isEmpty {
            content.pdfMarkups.removeAll { hitMarkupIDs.contains($0.id) }
        }
        if !hitTapeIDs.isEmpty {
            content.tapes.removeAll { hitTapeIDs.contains($0.id) }
        }
        invalidateCache()
        onEraseEnded?(pageIndex, content)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        return true
    }

    private func isScribbleEraseGesture(_ points: [InkPoint]) -> Bool {
        guard points.count >= 10 else { return false }
        let duration = (points.last?.time ?? 0) - (points.first?.time ?? 0)
        guard duration >= 0.08 && duration <= 2.4 else { return false }

        let viewScale = max(0.01, scaleX * zoomRenderScale)
        let screenPts = points.map { CGPoint(x: CGFloat($0.x) * viewScale, y: CGFloat($0.y) * viewScale) }
        let bbox = InkGeometry.bounds(of: screenPts)
        let diag = hypot(bbox.width, bbox.height)
        guard diag >= 16 else { return false }

        // Simplify into >= 5pt view-space segments
        var simp: [CGPoint] = [screenPts[0]]
        var totalLen: CGFloat = 0
        for p in screenPts.dropFirst() {
            let d = hypot(p.x - simp.last!.x, p.y - simp.last!.y)
            if d >= 5.0 {
                simp.append(p)
                totalLen += d
            }
        }
        guard simp.count >= 6 else { return false }
        // Dense back-and-forth scrubbing has high path-length to diagonal ratio
        guard totalLen / max(1, diag) >= 2.25 else { return false }

        // Detect sharp direction reversals (> 121°) and group into sweep passes
        struct SweepPass {
            var minX: CGFloat
            var maxX: CGFloat
            var minY: CGFloat
            var maxY: CGFloat
            var length: CGFloat
        }
        var passes: [SweepPass] = []
        var passStart = simp[0]
        var curPass = SweepPass(minX: passStart.x, maxX: passStart.x, minY: passStart.y, maxY: passStart.y, length: 0)
        var lastDir: CGPoint? = nil

        for i in 1..<simp.count {
            let prev = simp[i - 1]
            let cur = simp[i]
            let dx = cur.x - prev.x
            let dy = cur.y - prev.y
            let segLen = hypot(dx, dy)
            guard segLen >= 1 else { continue }
            let dir = CGPoint(x: dx / segLen, y: dy / segLen)

            if let prevDir = lastDir {
                let dot = prevDir.x * dir.x + prevDir.y * dir.y
                if dot < -0.52 && curPass.length >= 6.0 {
                    passes.append(curPass)
                    passStart = prev
                    curPass = SweepPass(minX: min(prev.x, cur.x), maxX: max(prev.x, cur.x),
                                        minY: min(prev.y, cur.y), maxY: max(prev.y, cur.y),
                                        length: segLen)
                    lastDir = dir
                    continue
                }
            }
            curPass.minX = min(curPass.minX, cur.x)
            curPass.maxX = max(curPass.maxX, cur.x)
            curPass.minY = min(curPass.minY, cur.y)
            curPass.maxY = max(curPass.maxY, cur.y)
            curPass.length += segLen
            if lastDir == nil || hypot(cur.x - passStart.x, cur.y - passStart.y) >= 6.0 {
                lastDir = dir
            }
        }
        if curPass.length >= 6.0 {
            passes.append(curPass)
        }

        // Need at least 4 passes (>= 3 sharp reversals)
        guard passes.count >= 4 else { return false }

        // Require at least 2 consecutive pass pairs to overlap significantly in X or Y
        // (distinguishes in-place scrubbing from advancing cursive letters like "mmm" / "www")
        var overlappingPairs = 0
        for i in 0..<(passes.count - 1) {
            let a = passes[i], b = passes[i + 1]
            let ovX = max(0, min(a.maxX, b.maxX) - max(a.minX, b.minX))
            let ovY = max(0, min(a.maxY, b.maxY) - max(a.minY, b.minY))
            let minSpanX = max(1, min(a.maxX - a.minX, b.maxX - b.minX))
            let minSpanY = max(1, min(a.maxY - a.minY, b.maxY - b.minY))
            if (ovX / minSpanX >= 0.45) || (ovY / minSpanY >= 0.45) {
                overlappingPairs += 1
            }
        }
        return overlappingPairs >= 2
    }

    @discardableResult
    private func applyEraser(at center: CGPoint, settings: ToolSettings, deferDisplay: Bool = false, allowCrossPageForward: Bool = true, showCursor: Bool = true) -> (modified: Bool, damage: CGRect, fullRedraw: Bool) {
        let prev = previousEraserPoint
        previousEraserPoint = center
        if showCursor {
            eraserCenter = center
        }
        let radius = (settings.width(for: .eraser) / 2) * Double(pressureEraserScale)

        // Forward eraser touches onto ANY neighbor-owned cross-page stroke or tape protruding onto this page!
        // Uses the exact same swept segment + `radius + tape.width / 2` geometry as local erasing.
        // `allowCrossPageForward == false` when invoked from `applyExternalEraser` prevents mutual ping-pong recursion!
        if allowCrossPageForward, !crossPageOverflow.isEmpty, let onCrossPageErasePoint {
            let sweepStart = prev ?? center
            let sweepMid = CGPoint(x: (sweepStart.x + center.x) * 0.5, y: (sweepStart.y + center.y) * 0.5)
            for slice in crossPageOverflow {
                let np = CGPoint(x: center.x - slice.offset.x, y: center.y - slice.offset.y)
                let prevNP = CGPoint(x: sweepStart.x - slice.offset.x, y: sweepStart.y - slice.offset.y)
                let midNP = CGPoint(x: sweepMid.x - slice.offset.x, y: sweepMid.y - slice.offset.y)
                let hitsStroke = slice.strokes.contains { s in
                    guard isEditable(s.layerID) && (!settings.eraserHighlighterOnly || s.tool == .highlighter || (s.shapeFilled == true && s.effectiveFillTool == .highlighter)) else { return false }
                    if BrushMath.strokeHit(s, center: np, radius: radius + 2)
                        || BrushMath.strokeHit(s, center: prevNP, radius: radius + 2)
                        || !EraserEngine.erasePath(strokes: [s], from: prevNP, to: np, radius: radius, mode: settings.eraserMode, highlighterOnly: settings.eraserHighlighterOnly).elementsEqual([s], by: { $0.id == $1.id }) {
                        return true
                    }
                    if s.shapeFilled == true {
                        let fp = StrokeRenderer.closedFillPath(for: s)
                        if fp.contains(np, using: .evenOdd) || fp.contains(prevNP, using: .evenOdd) || fp.contains(midNP, using: .evenOdd) { return true }
                    }
                    return false
                }
                let hitsTape = !settings.eraserHighlighterOnly && slice.tapes.contains { t in
                    isEditable(t.layerID) && tapeIntersectsEraser(t, from: prevNP, to: np, radius: radius)
                }
                if hitsStroke || hitsTape {
                    onCrossPageErasePoint(slice.sourcePage, prevNP, np, settings, false)
                }
            }
        }

        let sweep = CGRect(origin: prev ?? center, size: .zero)
            .union(CGRect(origin: center, size: .zero))
            .insetBy(dx: -radius - 4, dy: -radius - 4)
        var damage = sweep
        var strokeModified = false
        if let eraseGrid {
            for index in eraseGrid.candidates(in: sweep) {
                let source = eraseGrid.original[index]
                let fillIsHighlighter = source.shapeFilled == true && source.effectiveFillTool == .highlighter
                guard isEditable(source.layerID),
                      !settings.eraserHighlighterOnly || source.tool == .highlighter || fillIsHighlighter else { continue }
                let before = eraseGrid.pieces(index)
                let afterOutline = EraserEngine.erasePath(strokes: before, from: prev, to: center,
                                                          radius: radius, mode: settings.eraserMode,
                                                          highlighterOnly: settings.eraserHighlighterOnly)
                let outlineChanged = before.count != afterOutline.count || !zip(before, afterOutline).allSatisfy({ $0.0.id == $0.1.id })
                if outlineChanged {
                    eraseGrid.replace(index, with: afterOutline)
                    damage = damage.union(eraseGrid.boxes[index])
                    strokeModified = true
                } else {
                    // Eraser touched interior color fill without hitting the outer stroke:
                    // independently erase ONLY the color fill while preserving the contour!
                    var fillStripped = false
                    var updatedPieces = before
                    let checkStart = prev ?? center
                    let checkMid = CGPoint(x: (checkStart.x + center.x) * 0.5, y: (checkStart.y + center.y) * 0.5)
                    for pi in updatedPieces.indices.reversed() {
                        let st = updatedPieces[pi]
                        guard st.shapeFilled == true else { continue }
                        if settings.eraserHighlighterOnly && st.effectiveFillTool != .highlighter { continue }
                        let fillPath = StrokeRenderer.closedFillPath(for: st)
                        if fillPath.contains(center, using: .evenOdd)
                            || fillPath.contains(checkStart, using: .evenOdd)
                            || fillPath.contains(checkMid, using: .evenOdd) {
                            if st.isFillOnlyRegion == true {
                                // Remove multi-stroke fill-only regions completely so their perimeter polygon
                                // never remains behind as an extra zombie outline after erasing the fill!
                                updatedPieces.remove(at: pi)
                            } else {
                                updatedPieces[pi].shapeFilled = false
                                updatedPieces[pi].shapeFillColorHex = nil
                                updatedPieces[pi].shapeFillTool = nil
                                updatedPieces[pi].shapeFillOpacity = nil
                            }
                            fillStripped = true
                        }
                    }
                    if fillStripped {
                        eraseGrid.replace(index, with: updatedPieces)
                        damage = damage.union(eraseGrid.boxes[index])
                        strokeModified = true
                    }
                }
            }
        }
        var next = content
        if !settings.eraserHighlighterOnly && !next.tapes.isEmpty {
            let start = prev ?? center
            next.tapes.removeAll { tape in
                guard isEditable(tape.layerID) else { return false }
                return tapeIntersectsEraser(tape, from: start, to: center, radius: radius)
            }
        }
        let tapeRemoved = next.tapes.count != content.tapes.count
        var markupRemoved = false
        if !next.pdfMarkups.isEmpty {
            let start = prev ?? center
            func rectHitsEraser(_ r: CGRect) -> Bool {
                let expanded = r.insetBy(dx: -radius, dy: -radius)
                if expanded.contains(center) || expanded.contains(start) { return true }
                let corners = [
                    CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                    CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)
                ]
                for i in 0..<4 {
                    let a = corners[i], b = corners[(i + 1) % 4]
                    if InkGeometry.segmentsIntersect(start, center, a, b)
                        || BrushMath.distance(from: center, toSegment: a, b) <= radius {
                        return true
                    }
                }
                return false
            }
            // Erase only the touched continuous segment (individual line band), NEVER wiping out
            // all other lines drawn in the same multi-line highlight gesture!
            for idx in next.pdfMarkups.indices {
                guard isEditable(next.pdfMarkups[idx].layerID) else { continue }
                if settings.eraserHighlighterOnly && !next.pdfMarkups[idx].hasHighlight { continue }
                let beforeRects = next.pdfMarkups[idx].rects.count
                next.pdfMarkups[idx].rects.removeAll { rectHitsEraser($0) }
                if next.pdfMarkups[idx].rects.count != beforeRects {
                    markupRemoved = true
                }
            }
            if markupRemoved {
                next.pdfMarkups.removeAll { $0.rects.isEmpty }
            }
        }
        guard strokeModified || tapeRemoved || markupRemoved else {
            if !deferDisplay && showCursor {
                updateEraserCursorLayer(center: center, settings: settings)
            }
            return (false, .null, false)
        }
        if tapeRemoved || markupRemoved {
            content = next
        }
        let needsFull = tapeRemoved || markupRemoved
        if allowCrossPageForward {
            onLocalEraseModified?(pageIndex)
        }
        if !deferDisplay {
            flushEraserDisplay(damage: damage, fullRedraw: needsFull)
            if showCursor {
                updateEraserCursorLayer(center: center, settings: settings)
            }
        }
        return (true, damage, needsFull)
    }

    private func ensurePDFEraseBitmapContext() -> CGContext? {
        if let existing = eraseBitmapContext { return existing }
        let area = (staticInkReady && !staticInkLayer.frame.isEmpty) ? staticInkLayer.frame : (surface.frame.isEmpty ? bounds : surface.frame)
        guard area.width > 1, area.height > 1 else { return nil }
        // Preserve EXACT native staticInkLayer resolution (1:1 pixel match up to 4096px) so erasing NEVER blurs
        // or changes thickness/shape of surrounding strokes!
        let existingCG: CGImage? = (staticInkReady && staticInkLayer.contents != nil && CFGetTypeID(staticInkLayer.contents as CFTypeRef) == CGImage.typeID)
            ? (staticInkLayer.contents as! CGImage)
            : nil
        let pxW: Int
        let pxH: Int
        if let cg = existingCG {
            pxW = max(1, min(4096, cg.width))
            pxH = max(1, min(4096, cg.height))
        } else {
            let desiredScale = max(1.0, computeTargetBackingScale())
            pxW = max(1, min(4096, Int(ceil(area.width * desiredScale))))
            pxH = max(1, min(4096, Int(ceil(area.height * desiredScale))))
        }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8,
                                  bytesPerRow: pxW * 4, space: space, bitmapInfo: bitmapInfo) else {
            return nil
        }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.clear(CGRect(x: 0, y: 0, width: pxW, height: pxH))
        if let cgImg = existingCG {
            ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
        } else {
            // Seed once at full native resolution when staticInkLayer wasn't ready (e.g. just committed pending ink).
            let effSX = CGFloat(pxW) / area.width
            let effSY = CGFloat(pxH) / area.height
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(pxH))
            ctx.scaleBy(x: effSX, y: -effSY)
            ctx.translateBy(x: -area.minX, y: -area.minY)
            ctx.translateBy(x: offsetX, y: offsetY)
            ctx.scaleBy(x: scaleX, y: scaleY)
            UIGraphicsPushContext(ctx)
            let worldRect = CGRect(origin: .zero, size: pageSize)
            StrokeRenderer.drawPage(
                template: paperStyle.template,
                content: NightPaper.page(content, night),
                layers: layers,
                in: worldRect,
                cullRect: worldRect,
                context: ctx,
                includeGrain: true,
                infiniteBoard: false,
                dimmedMarkupIDs: hoveredWholeEraseMarkupIDs,
                paperStyle: paperStyle,
                nightPaper: night,
                preferSprites: true
            )
            if !crossPageOverflow.isEmpty {
                drawCrossPageOverflow(crossPageOverflow, layers: layers, night: night, context: ctx)
            }
            UIGraphicsPopContext()
            ctx.restoreGState()
        }
        eraseBitmapContext = ctx
        eraseBitmapArea = area
        eraseBitmapPxW = pxW
        eraseBitmapPxH = pxH
        return ctx
    }

    private func patchPDFEraseBitmap(damagePageRect: CGRect, fullRedraw: Bool) -> Bool {
        if eraseBitmapContext != nil && !fullRedraw {
            let damageView = viewRect(fromPage: damagePageRect)
            if !eraseBitmapArea.intersects(damageView) {
                eraseBitmapContext = nil
                staticInkReady = false
            }
        }
        guard let ctx = ensurePDFEraseBitmapContext(), eraseBitmapArea.width > 0, eraseBitmapArea.height > 0 else {
            return false
        }
        let area = eraseBitmapArea
        let effSX = CGFloat(eraseBitmapPxW) / area.width
        let effSY = CGFloat(eraseBitmapPxH) / area.height
        let worldRect = CGRect(origin: .zero, size: pageSize)
        let dirtyPage: CGRect = fullRedraw
            ? CGRect(origin: pagePoint(from: area.origin),
                     size: CGSize(width: area.width / max(scaleX, 0.0001),
                                  height: area.height / max(scaleY, 0.0001)))
            : damagePageRect.insetBy(dx: -18, dy: -18).intersection(worldRect)
        guard !dirtyPage.isNull, !dirtyPage.isEmpty else { return true }

        var visible = content
        if let eraseGrid {
            visible.strokes = eraseGrid.visible(in: dirtyPage.insetBy(dx: -24, dy: -24))
        }
        if inlineText != nil, let id = textModel?.editingText?.id {
            visible.texts.removeAll { $0.id == id }
        }
        if let excludedSel = currentExcludedSelection {
            visible.strokes.removeAll { excludedSel.strokeIDs.contains($0.id) }
            visible.texts.removeAll { excludedSel.textIDs.contains($0.id) }
            visible.images.removeAll { excludedSel.imageIDs.contains($0.id) }
            visible.tapes.removeAll { excludedSel.tapeIDs.contains($0.id) }
        }

        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(eraseBitmapPxH))
        ctx.scaleBy(x: effSX, y: -effSY)
        ctx.translateBy(x: -area.minX, y: -area.minY)
        ctx.translateBy(x: offsetX, y: offsetY)
        ctx.scaleBy(x: scaleX, y: scaleY)
        ctx.clip(to: dirtyPage)
        ctx.clear(dirtyPage)
        UIGraphicsPushContext(ctx)
        StrokeRenderer.drawPage(
            template: paperStyle.template,
            content: NightPaper.page(visible, night),
            layers: layers,
            in: worldRect,
            cullRect: dirtyPage,
            context: ctx,
            includeGrain: true,
            infiniteBoard: false,
            dimmedMarkupIDs: hoveredWholeEraseMarkupIDs,
            paperStyle: paperStyle,
            nightPaper: night,
            preferSprites: true
        )
        if !crossPageOverflow.isEmpty {
            drawCrossPageOverflow(crossPageOverflow, layers: layers, night: night, context: ctx)
        }
        UIGraphicsPopContext()
        ctx.restoreGState()

        if let img = ctx.makeImage() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            staticInkLayer.contents = img
            staticInkLayer.frame = area
            staticInkLayer.contentsScale = CGFloat(eraseBitmapPxW) / area.width
            staticInkLayer.isHidden = false
            staticInkReady = true
            CATransaction.commit()
        }
        return true
    }

    private func flushEraserDisplay(damage: CGRect, fullRedraw: Bool) {
        if usesMetalWhiteboard {
            renderMetalWhiteboard()
            return
        }
        if !isInfiniteWhiteboard, patchPDFEraseBitmap(damagePageRect: damage, fullRedraw: fullRedraw) {
            return
        }
        if !isInfiniteWhiteboard && !staticInkLayer.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            staticInkLayer.isHidden = true
            requestInkDisplay()
            surface.layer.displayIfNeeded()
            CATransaction.commit()
            return
        }
        if fullRedraw {
            requestInkDisplay()
        } else {
            requestInkDisplay(viewRect(fromPage: damage).insetBy(dx: -4, dy: -4))
        }
    }
}

#if targetEnvironment(simulator)
extension InkCanvasView {
    /// Exercised only by the CI simulator launch. Uses production geometry and ink rendering.
    func previewSelection() {
        guard let model = textModel, window != nil, pageIndex == 0 else { return }
        model.settings.selectedTool = .lasso
        rectangleOutline = false
        lassoPolygon = (0..<96).map { i in
            let t = 2.0 * Double.pi * Double(i) / 96
            return CGPoint(x: 190 + 100*cos(t), y: 355 + 48*sin(t))
        }
        finishLasso()
        updateOutline()
    }

    private static func verifyZoomAndTools(_ editor: EditorViewModel, line: InkStroke, output: URL,
                                           check: (Bool,String) -> Void) {
        check(scrollDrag(100) > scrollDrag(1200) && scrollDrag(1200) > scrollDrag(3000),
              "velocity dependent glide")
        let sheet = CGRect(x:0,y:0,width:595,height:842)
        check(renderWindow(page: sheet,visible: CGRect(x:0,y:0,width:595,height:80),magnification:1.3) == sheet,
              "normal page pan reuses surface")
        var tools = ToolSettings()
        tools.selectWidthSlot(0,for: .fountainPen)
        let oldDot = tools.dotDiameter(for: .fountainPen,slot: 0)
        tools.setWidth(7.8,for: .fountainPen)
        tools.selectWidthSlot(2,for: .pencil)
        tools.setWidth(1.2,for: .pencil)
        tools.lineStyles[ToolKind.ballpoint.rawValue] = .variable
        let saved = try? JSONEncoder().encode(tools)
        let restored = saved.flatMap { try? JSONDecoder().decode(ToolSettings.self, from: $0) }
        check(restored?.presetsFor(.fountainPen)[0] == 7.8 && restored?.presetsFor(.pencil)[2] == 1.2 &&
              tools.dotDiameter(for: .fountainPen,slot: 0) > oldDot &&
              tools.dotDiameter(for: .pencil,slot: 2) < tools.dotDiameter(for: .pencil,slot: 1),
              "dynamic dots and independent persisted pen slots")
        check(ToolSettings.availableStyles(for: .ballpoint) == [.uniform,.dashed,.dotted] &&
              restored?.lineStyle(for: .ballpoint) == .uniform && tools.lineStyle(for: .fountainPen) == .variable,
              "only ballpoint variable style removed")

        let pdf = PDFView(frame: CGRect(x:0,y:0,width:480,height:640))
        pdf.document = editor.document
        pdf.layoutDocumentView()
        let coordinator = PDFCanvasView.Coordinator(viewModel: editor,onActivate: nil)
        let old = editor.settings.selectedTool
        editor.settings.selectedTool = .hand
        coordinator.configureGestures(pdf)
        let scroll = PDFCanvasView.Coordinator.findScrollView(in: pdf)
        let stylus = NSNumber(value: UITouch.TouchType.pencil.rawValue)
        let canPan = scroll?.panGestureRecognizer.allowedTouchTypes.contains(stylus) == true
        editor.settings.selectedTool = .fountainPen
        coordinator.configureGestures(pdf)
        check(canPan && scroll?.panGestureRecognizer.allowedTouchTypes.contains(stylus) == false,
              "PDF Pencil pan enabled only in reading mode")
        editor.settings.selectedTool = old

        let zoomed = InkCanvasView(frame: CGRect(x: 0,y: 0,width: 640,height: 840))
        zoomed.pageSize = zoomed.bounds.size
        var stroke = line
        stroke.id = UUID()
        stroke.landingWidthRatio = 0.74
        let path = InkStream().path(stroke,predictions: [],finished: true,clip: .infinite)
        let r = CGFloat(stroke.baseWidth*0.74/2)
        check(abs(path.boundingBoxOfPath.minX - (80-r)) < 0.01,"hover diameter matches first cap")
        zoomed.content = PageContent(strokes: [stroke])
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.windows.first }).first else {
            check(false,"simulator window"); return
        }
        zoomed.transform = CGAffineTransform(scaleX: 6,y: 6)
        zoomed.center = CGPoint(x: (320-72)*6, y: (420-126)*6)
        window.addSubview(zoomed)
        defer { zoomed.removeFromSuperview() }
        zoomed.refreshViewport(duringPinch:true)
        check(abs(zoomed.surface.contentScaleFactor-6*window.screen.scale)<0.01,"pinch immediately tracks display scale")
        let first = zoomed.surface.bounds
        let scale = zoomed.surface.contentScaleFactor
        check(abs(scale-6*window.screen.scale) < 0.01 && first.width < zoomed.bounds.width &&
              first.contains(CGPoint(x: 80,y: 150)), "6x Retina viewport without page-size bitmap")
        let input = UITextView()
        input.text = "中文 Ink"
        zoomed.textOrigin = CGPoint(x: 80,y: 145)
        zoomed.addSubview(input)
        zoomed.positionText(input)
        let frameBefore = input.frame
        input.text += "Page"
        zoomed.positionText(input)
        check(input.frame.origin == frameBefore.origin && abs(input.frame.width-320) < 0.01 &&
              (input.font?.pointSize ?? 0) > 80, "6x inline text density and stable origin")
        input.removeFromSuperview()
        zoomed.surface.layer.displayIfNeeded()
        let crop = CGRect(x: 72, y: 132, width: 84, height: 36)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let image = UIGraphicsImageRenderer(size: crop.size, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero,size: crop.size))
            ctx.cgContext.translateBy(x: -crop.minX,y: -crop.minY)
            zoomed.layer.render(in: ctx.cgContext)
        }
        try? image.pngData()?.write(to: output.appendingPathComponent("zoom-check.png"))
        zoomed.center.x -= 6*260
        zoomed.refreshViewport()
        check(zoomed.surface.bounds.minX > first.minX && zoomed.surface.bounds.contains(CGPoint(x:350,y:150)),
              "pan replaces viewport at maximum zoom")
    }

    private static func renderedDensity(_ page: PageContent) -> Int {
        var pixels = [UInt8](repeating: 255, count: 512 * 16 * 4)
        pixels.withUnsafeMutableBytes { bytes in
            guard let cg = CGContext(data: bytes.baseAddress, width: 512, height: 16,
                bitsPerComponent: 8, bytesPerRow: 2048, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            cg.translateBy(x: -64, y: -142)
            StrokeRenderer.drawPage(template: .none, content: page,
                                    in: CGRect(x: 64,y: 142,width: 512,height: 16), context: cg)
        }
        return pixels.reduce(0) { $0 + 255 - Int($1) }
    }

    private static func verifyGraphiteAndCamera(_ canvas: InkCanvasView, line: InkStroke, settings: ToolSettings,
                                                check: (Bool, String) -> Void) {
        var pencil = canvas.makeStroke(points: line.points, tool: .pencil, settings: settings)
        pencil.baseWidth = 8
        pencil.colorHex = "#000000"
        func pencilDensity(_ pressure: Double) -> Int {
            pencil.points = pencil.points.map { var point = $0; point.pressure = pressure; return point }
            return renderedDensity(PageContent(strokes: [pencil]))
        }
        pencil.lineStyle = .uniform
        let lightGraphite = pencilDensity(0.025)
        let deepGraphite = pencilDensity(0.52)
        check(lightGraphite > 0 && deepGraphite > lightGraphite, "graphite pressure increases rendered density")
        let board = InkCanvasView(frame: canvas.bounds)
        board.isInfiniteWhiteboard = true
        board.refreshViewport()
        board.isNavigatingWhiteboard = true
        _ = UIGraphicsImageRenderer(size: board.bounds.size).image { _ in
            board.navigationImage = board.renderCache(scale:board.surface.contentScaleFactor,margin:32)
            board.navigationWorld = board.visibleWorldRect.insetBy(dx:-32,dy:-32)
            board.navigationZoom = board.scaleX
            board.paintInk(board.bounds)
            let before = board.navigationImage
            board.cameraOffset = CGPoint(x: 10, y: 8)
            check(board.navigationLayer.contents != nil && board.navigationLayer.frame.contains(board.bounds),
                  "navigation uses compositor layer")
            board.paintInk(board.bounds)
            check(before != nil && before === board.navigationImage, "pan reuses composite at native scale")
            board.whiteboardZoom = 1.05
            board.paintInk(board.bounds)
            check(board.navigationImage == nil && board.navigationLayer.contents == nil,"zoom refreshes native scale")
        }
        board.isNavigatingWhiteboard = false
        check(board.navigationImage == nil, "navigation returns to vector rendering")
    }

    private static func verifySearch(_ editor: EditorViewModel, dir: URL, check: (Bool, String) -> Void) async {
        check(editor.document != nil, "search document loaded")
        let preview = await editor.searchPreview(page: 0)

        check((preview?.cgImage?.width ?? 0) > 100, "search page thumbnail rendered")
        let matches = editor.searchText("Markable")
        let hit = matches.first ?? EditorViewModel.SearchHit(page: 0, snippet: "", source: "")
        check(!hit.rects.isEmpty, "demo query returns text bounds")
        editor.showSearchHit(hit)
        let area = CGRect(origin: .zero, size: editor.pageSize(0))
        let result = SearchPageImage(image: preview, area: area, rects: hit.rects, selected: true).snapshot()
        try? result?.pngData()?.write(to: dir.appendingPathComponent("search-check.png"))
        check(result != nil, "SwiftUI search result with hit overlay")
        let didHighlight = editor.searchHighlights[0] == hit.rects
        editor.clearSearchHighlights()
        check(didHighlight && editor.searchHighlights.isEmpty, "search highlight and clear")
    }

    private static func verifyObjectActions(_ editor: EditorViewModel, canvas: InkCanvasView,
                                            marker: InkStroke, check: (Bool, String) -> Void) {
        let objectCanvas = InkCanvasView(frame: canvas.bounds)
        objectCanvas.pageSize = canvas.bounds.size
        objectCanvas.settingsProvider = { editor.settings }
        objectCanvas.syncTextEditor(editor)
        let oldStraight = UserDefaults.standard.object(forKey:"noStraight")
        UserDefaults.standard.set(false,forKey:"noStraight")
        let oldSnap = editor.settings.shapeSnapEnabled
        editor.settings.shapeSnapEnabled = true
        for tool in [ToolKind.fountainPen, .ballpoint, .pencil, .highlighter] {
            objectCanvas.livePoints = (0...10).map { i in
                InkPoint(x: Double(i)*10,y: Double(i%2),pressure: 0.6,altitude: 1,azimuth: 0,time: Double(i)*0.01)
            }
            objectCanvas.snapAnchor = CGPoint(x: 100,y: 0)
            objectCanvas.recognizeHold(tool: tool)
            objectCanvas.resizeSnap(to: CGPoint(x: 150,y: 0))
            check(objectCanvas.snapPreview?.tool == tool && objectCanvas.snapPreview?.shapeKind == .line &&
                  objectCanvas.snapPreview?.points.last?.x == 150, "hold and resize " + tool.rawValue)
            objectCanvas.snapPreview = nil
        }
        editor.settings.shapeSnapEnabled = false
        objectCanvas.recognizeHold(tool: .pencil)
        check(objectCanvas.snapPreview?.shapeKind == .line, "independent straight lines")
        objectCanvas.snapPreview = nil
        UserDefaults.standard.set(true,forKey:"noStraight")
        objectCanvas.recognizeHold(tool:.pencil)
        check(objectCanvas.snapPreview == nil, "disabled straight lines")
        UserDefaults.standard.set(oldStraight,forKey:"noStraight")
        objectCanvas.resetTouchState()
        editor.settings.shapeSnapEnabled = oldSnap
        for kind in ShapeKind.allCases where kind != .line {
            let path = InkGeometry.shapePoints(kind: kind, from: .zero, to: CGPoint(x: 120,y: 120))
            check(InkGeometry.recognizedShape(from: path)?.0 == kind, "recognize " + kind.rawValue)
        }
        editor.settings.selectedTool = .lasso
        objectCanvas.adoptSelection(LassoSelection(pageIndex: 0, bounds: CGRect(x: 0,y: 0,width: 50,height: 50)))
        editor.selection = objectCanvas.selection
        check(editor.selection?.regionActions?.map { $0.rawValue } == ["拷贝", "粘贴", "截图"],
              "empty lasso offers only copy and paste")
        objectCanvas.resolveTap(at: CGPoint(x: 380,y: 200), pencil: false, model: editor)
        objectCanvas.syncTextEditor(editor)
        check(editor.selection == nil && objectCanvas.selection == nil, "tap dismisses empty lasso")
        let paper = UIGraphicsImageRenderer(size: CGSize(width: 32,height: 16)).image { output in
            UIColor.white.setFill()
            output.fill(CGRect(x: 0,y: 0,width: 32,height: 16))
        }
        let photo = ImageAnnotation(imageBase64: paper.pngData()?.base64EncodedString() ?? "",
            x: 64, y: 142, width: 512, height: 16, layerID: marker.layerID)
        let highlighted = PageContent(strokes: [marker], images: [photo])
        check(renderedDensity(highlighted) > 0 && renderedDensity(PageContent(images: [photo])) == 0,
              "highlighter visible above opaque photo")
        objectCanvas.content = highlighted
        objectCanvas.resolveTap(at: CGPoint(x: 100,y: 150), pencil: false, model: editor)
        check(editor.selection?.imageIDs == Set([photo.id]) && editor.selection?.regionActions == nil, "finger hit selects image")
        editor.clearSelection()
        editor.insertImage(paper)
        check(editor.selection?.imageIDs.count == 1 && editor.isSelectionToolbarVisible,
              "import image enters object selection")
        editor.editSelectedImage(.flipX)
        check(editor.ink.images(for: 0).last?.mirroredX == true, "mirror selected image")
        editor.undo()
        editor.selectObjects(in: PageContent(images: editor.ink.images(for: 0)), page: 0)
        editor.copyInk()
        editor.clearSelection()
        objectCanvas.syncTextEditor(editor)
        let blank = CGPoint(x: 280, y: 260)
        objectCanvas.resolveTap(at: blank, pencil: false, model: editor)
        let pasteShown = objectCanvas.pasteButton != nil
        objectCanvas.resolveTap(at: blank, pencil: false, model: editor)
        check(pasteShown && objectCanvas.pasteButton == nil, "second blank tap dismisses paste")
        objectCanvas.resolveTap(at: blank, pencil: false, model: editor)
        objectCanvas.pasteButton?.sendActions(for: .touchUpInside)
        let pasted = editor.ink.images(for: 0).last
        check(pasted?.x == blank.x && pasted?.y == blank.y && editor.selection?.imageIDs.first == pasted?.id &&
              !editor.isSelectionToolbarVisible, "paste selects new image at tap with toolbar dismissed")
        if editor.ink.images(for: 0).count == 2 { editor.undo() }
        editor.selectObjects(in: PageContent(images: editor.ink.images(for: 0)), page: 0)
        editor.duplicateSelection()
        check(editor.selection?.imageIDs.count == 1 && !editor.isSelectionToolbarVisible,
              "duplicate selects new image and dismisses tools")
        let copies = editor.ink.images(for: 0)
        editor.selectObjects(in: PageContent(images: copies), page: 0)
        editor.groupSelection(true)
        check(editor.selection?.imageIDs.count == 2 && !editor.isSelectionToolbarVisible &&
              editor.ink.images(for: 0).first?.groupID != nil, "group selects both photos with tools hidden")
        editor.undo()
        editor.undo()
        editor.undo()
    }

    static func verifyRendering() async {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var messages: [String] = []
        func check(_ passed: Bool, _ name: String) {
            messages.append((passed ? "PASS " : "FAIL ") + name)
            try? messages.joined(separator: "\n").write(to: dir.appendingPathComponent("ink-progress.txt"),
                                                       atomically: true, encoding: .utf8)
        }
        let canvas = InkCanvasView(frame: CGRect(x: 0,y: 0,width: 640,height: 440))
        canvas.refreshViewport()
        canvas.pageSize = canvas.bounds.size
        var settings = ToolSettings()
        settings.setWidth(5, for: .fountainPen)
        let samples: [InkPoint] = (0...220).map { i in
            let t = Double(i) / 220
            return InkPoint(x: 80 + 470*t, y: 100 + 32*sin(12*t), pressure: 0.15+0.54*t,
                            altitude: 1, azimuth: 0, time: t*0.95)
        }
        var pen = canvas.makeStroke(points: samples, tool: .fountainPen, settings: settings)
        pen.lineStyle = .variable
        let stream = InkStream()
        var timings: [Double] = []
        for i in stride(from: 3, to: samples.count, by: 3) {
            var partial = pen
            partial.points = Array(samples.prefix(i))
            let t = CACurrentMediaTime()
            _ = stream.path(partial, predictions: [samples[i]], finished: false, clip: .infinite)
            timings.append((CACurrentMediaTime()-t)*1000)
        }
        messages.append("simulator geometry p95_ms=\(timings.sorted()[Int(Double(timings.count)*0.95)])")
        let final = stream.path(pen, predictions: [], finished: true, clip: .infinite)
        let replay = InkStream().path(pen, predictions: [], finished: true, clip: .infinite)
        check(!final.isEmpty && final == replay, "preview discarded and replay identical")
        var line = pen
        line.id = UUID()
        line.points = samples.map { p in var q = p; q.y = 150; q.pressure = 0.65; return q }
        verifyGraphiteAndCamera(canvas, line: line, settings: settings, check: check)
        var rested = line
        rested.restedAtLift = true
        var light = line
        light.points = light.points.map { var p = $0; p.pressure = 0.08; return p }
        canvas.landingRatio = 0.548
        let fresh = canvas.makeStroke(points: light.points, tool: .fountainPen, settings: settings)
        canvas.landingRatio = nil
        let entry = BrushMath.entryWidth(fresh,light.points[0])
        let freshPath = InkStream().path(fresh,predictions: [],finished: true,clip: .infinite)
        check(entry < fresh.baseWidth*0.548 && abs(80-freshPath.boundingBoxOfPath.minX-entry/2) < 0.01,
              "light pressure overrides thick hover")
        var legacy = fresh
        legacy.inkVersion = 2
        let priorPath = InkStream().path(legacy,predictions: [],finished: true,clip: .infinite)
        check(freshPath.boundingBoxOfPath.maxX > priorPath.boundingBoxOfPath.maxX &&
              freshPath.contains(CGPoint(x:550.15,y:150)), "fast lift retains rounded cap")
        let lifted = InkStream().path(line, predictions: [], finished: true, clip: .infinite)
        let stopped = InkStream().path(rested, predictions: [], finished: true, clip: .infinite)
        check(lifted.boundingBoxOfPath.maxX > 550 && lifted.boundingBoxOfPath.maxX < stopped.boundingBoxOfPath.maxX,
              "moving lift narrows, both tips extend in a round cap")
        var turn = pen
        turn.id = UUID()
        turn.velocityThinning = false
        let offsets: [Double] = [0,4,8,12,16,19,19.92,20,19.8,19.5,19,16]
        turn.points = offsets.enumerated().map { i,y in
            InkPoint(x: 100, y: 80+y, pressure: 0.5, altitude: 1, azimuth: 0, time: Double(i)*0.005)
        }
        let tip = InkStream().path(turn, predictions: [], finished: true, clip: .infinite)
        check(tip.contains(CGPoint(x: 100,y: 100.45)) && tip.contains(CGPoint(x: 100.3,y: 100.3)),
              "vertical reversal round shoulder")
        check(MathInk.image("\\frac{x^{2}}{\\pi}") != nil && MathInk.normalize("π×x²") == "\\pi \\times x^{2}", "LaTeX normalization and typesetting")
        let grid = EraseGrid([pen,line])
        let dirty = CGRect(x: 300,y: 147,width: 6,height: 6)
        check(grid.candidates(in: dirty) == [1], "eraser spatial query")
        let pieces = EraserEngine.erasePath(strokes: [line], from: nil, to: CGPoint(x:300,y:150),
                                            radius: 10, mode: .partial, highlighterOnly: false)
        grid.replace(1, with: pieces)
        check(pieces.count == 2 && grid.finalStrokes().first?.id == pen.id, "split and preserve layer order")
        var samplePage = PageContent(strokes: [pen,line])
        var sel = LassoSelection(pageIndex: 0)
        sel.strokeIDs.insert(line.id)
        samplePage.transformAll(by: CGAffineTransform(rotationAngle: .pi/2), scale: 1, angle: .pi/2, selection: sel)
        check(samplePage.strokes[0] == pen && abs(samplePage.strokes[1].points[0].x+150) < 0.001, "selection rotation")
        if let data = try? JSONEncoder().encode(samplePage) {
            check((try? JSONDecoder().decode(PageContent.self, from: data)) == samplePage, "saved ink round trip")
        }
        canvas.content = PageContent(strokes: [pen,line])
        canvas.lassoPolygon = (0..<80).map { i in
            let theta = 2.0 * Double.pi * Double(i) / 80
            return CGPoint(x: 320 + 285*cos(theta), y: 110 + 74*sin(theta))
        }
        canvas.finishLasso()
        canvas.updateOutline()
        check(canvas.selection?.count == 2 && canvas.outline.fillColor == nil &&
              canvas.outline.strokeColor?.alpha == 0.5 && !canvas.knobs.isHidden, "transparent lasso, half opacity, handles")
        let box = canvas.selectionBox
        check(canvas.controlHit(canvas.rotationPoint(box)) == .rotate &&
              canvas.controlHit(box.origin) == .resize, "rotation and resize hit targets")
        let image = UIGraphicsImageRenderer(size: canvas.bounds.size).image { output in
            UIColor.white.setFill()
            output.fill(canvas.bounds)
            canvas.layer.render(in: output.cgContext)
            for (i,tool) in [ToolKind.pencil,.highlighter,.ballpoint].enumerated() {
                var sample = canvas.makeStroke(points: samples, tool: tool, settings: settings)
                sample.baseWidth = tool == .highlighter ? 14 : 4
                output.cgContext.saveGState()
                output.cgContext.translateBy(x:0,y:CGFloat(180+i*56))
                StrokeRenderer.draw(sample, context: output.cgContext)
                output.cgContext.restoreGState()
            }
        }
        try? image.pngData()?.write(to: dir.appendingPathComponent("ink-check.png"))
        let testStore = DocumentStore()
        let notebook = testStore.demoItem()
        let editor = EditorViewModel(item: notebook, store: testStore)
        await verifySearch(editor, dir: dir, check: check)
        verifyZoomAndTools(editor, line: line, output: dir, check: check)
        check(editor.pageCount > 0, "zoom test released its overlay")
        let originalContent = editor.ink.content(for: 0)
        pen.layerID = editor.ink.activeLayer.id
        var marker = line
        marker.layerID = editor.ink.activeLayer.id
        marker.id = UUID()
        marker.tool = .highlighter
        marker.highlighterOpacity = 0.33
        verifyObjectActions(editor, canvas: canvas, marker: marker, check: check)
        editor.addStroke(page: 0,stroke: marker)
        editor.addStroke(page: 0,stroke: pen)
        editor.selection = LassoSelection(pageIndex: 0,strokeIDs: [pen.id,marker.id])
        let expression = "\\frac{a}{b}"
        let replaced = editor.replaceWriting([pen],page: 0,value: expression,formula: MathInk.image(expression))
        let converted = editor.ink.content(for: 0)
        check(replaced && converted.images.last?.latex == expression && converted.strokes.last == marker &&
              !converted.strokes.contains(pen) && editor.searchText(expression).count == 1,
              "replace handwriting, preserve marker and search LaTeX")
        let options = DocumentStore.ExportOptions(pages: [0])
        let urls = testStore.exportCustomURLs(item: notebook, ink: editor.ink, options: options)
        check(!options.includeTape && urls.first.flatMap { CGPDFDocument($0 as CFURL) }?.numberOfPages == 1,
              "reopen exported PDF with formula and marker")
        editor.undo()
        check(editor.ink.content(for: 0).strokes.last == pen, "undo formula restores handwriting")
        editor.undo()
        editor.undo()
        check(editor.ink.content(for: 0) == originalContent, "undo restores original page")
        let eraser = InkCanvasView(frame: canvas.bounds)
        eraser.content.tapes = [TapeAnnotation(points: line.points, width: 10, colorHex: "#FF0000", layerID: nil)]
        settings.eraserHighlighterOnly = false
        eraser.applyEraser(at: CGPoint(x: 300,y: 150),settings: settings)
        check(eraser.content.tapes.isEmpty,"erase tape segment")
        editor.addStroke(page: 0,stroke: pen)
        editor.setCanvasTouchActive(true)
        try? await Task.sleep(nanoseconds: 650_000_000)
        check(testStore.loadInk(for: notebook).content(for: 0) == originalContent, "defer autosave during active gesture")
        editor.setCanvasTouchActive(false)
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if testStore.loadInk(for: notebook).strokes(for: 0).last?.id == pen.id { break }
        }
        check(testStore.loadInk(for: notebook).strokes(for: 0).last == pen, "publish latest ink after idle")
        editor.addStroke(page: 0, stroke: marker)
        editor.setCanvasTouchActive(true)
        editor.flushPendingSave()
        check(testStore.loadInk(for: notebook).strokes(for: 0).last == marker, "lifecycle flush bypasses input deferral")
        editor.setCanvasTouchActive(false)
        editor.undo()
        editor.undo()
        let longStream = InkStream()
        var longPen = pen
        longPen.points = []
        var tailTimes = [Double]()
        for i in 0..<4096 {
            let t = Double(i)
            let p = InkPoint(x: t*0.8, y: 20*sin(t*0.04), pressure: 0.5, altitude: 1, azimuth: 0, time: t/240)
            longPen.points.append(p)
            if i%2 == 1 {
                let clip = CGRect(x: p.x-32, y: p.y-32, width: 64, height: 64)
                let start = CACurrentMediaTime()
                let tail = longStream.path(longPen, predictions: [], finished: false, clip: clip)
                if !tail.isEmpty { tailTimes.append((CACurrentMediaTime()-start)*1000) }
            }
        }
        check(tailTimes.count == 2048 && longStream.path(longPen, predictions: [], finished: true, clip: .infinite) ==
              InkStream().path(longPen, predictions: [], finished: true, clip: .infinite), "4096 samples incremental replay")
        if !tailTimes.isEmpty {
            messages.append("simulator long tail geometry p95_ms=\(tailTimes.sorted()[Int(Double(tailTimes.count)*0.95)])")
        }
        try? (messages.joined(separator: "\n")+"\n").write(to: dir.appendingPathComponent("ink-check.txt"),
                                                  atomically: true, encoding: .utf8)
    }
}
#endif

@MainActor
final class CanvasShortcuts:NSObject,UIGestureRecognizerDelegate {
    private weak var model:EditorViewModel?
    nonisolated(unsafe) private(set) weak var edgePanRecognizer: UIScreenEdgePanGestureRecognizer?
    private var edgeFiredForCurrentGesture = false

    func install(on view:UIView,model:EditorViewModel?) {
        self.model = model
        let focus = UITapGestureRecognizer(target:self,action:#selector(toggleFocus))
        focus.numberOfTouchesRequired = 4
        let edge = UIScreenEdgePanGestureRecognizer(target:self,action:#selector(openSwitcher(_:)))
        edge.edges = .left
        edgePanRecognizer = edge
        var gestures:[UIGestureRecognizer] = [focus,edge]
        for direction in [UISwipeGestureRecognizer.Direction.left,.right] {
            let swipe = UISwipeGestureRecognizer(target:self,action:#selector(history(_:)))
            swipe.direction = direction
            swipe.numberOfTouchesRequired = 3
            gestures.append(swipe)
        }
        for gesture in gestures {
            gesture.delegate = self
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesEnded = false
            gesture.allowedTouchTypes = [NSNumber(value:UITouch.TouchType.direct.rawValue)]
            view.addGestureRecognizer(gesture)
        }
        // Let our Note Switcher edge swipe take priority over UINavigationController's interactive pop gesture!
        DispatchQueue.main.async { [weak view, weak edge] in
            guard let view, let edge else { return }
            var r: UIResponder? = view
            while let cur = r {
                if let nav = cur as? UINavigationController {
                    nav.interactivePopGestureRecognizer?.require(toFail: edge)
                    break
                }
                r = cur.next
            }
        }
    }
    func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,shouldRecognizeSimultaneouslyWith otherGestureRecognizer:UIGestureRecognizer) -> Bool { true }
    func gestureRecognizerShouldBegin(_ gestureRecognizer:UIGestureRecognizer) -> Bool {
        guard !InkCanvasView.isPencilRecentlyActive else { return false }
        let d = UserDefaults.standard
        if gestureRecognizer is UISwipeGestureRecognizer { return d.bool(forKey:"swipeUndo") && model?.settings.twoFingerUndoEnabled == true }
        return !d.bool(forKey:gestureRecognizer is UITapGestureRecognizer ? "noFocus" : "noSwitcher")
    }
    @objc private func history(_ swipe:UISwipeGestureRecognizer) {
        if swipe.direction == .left { model?.performGestureUndo() } else { model?.performGestureRedo() }
    }
    @objc private func toggleFocus() { model?.focusToken += 1 }
    @objc private func openSwitcher(_ gesture:UIScreenEdgePanGestureRecognizer) {
        switch gesture.state {
        case .began:
            edgeFiredForCurrentGesture = false
        case .changed, .ended:
            if !edgeFiredForCurrentGesture && gesture.translation(in: gesture.view).x > 34 {
                edgeFiredForCurrentGesture = true
                model?.switchToken += 1
            }
            if gesture.state == .ended { edgeFiredForCurrentGesture = false }
        default:
            edgeFiredForCurrentGesture = false
        }
    }
}
