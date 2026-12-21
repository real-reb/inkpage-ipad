import PDFKit
import SwiftUI
import UIKit

/// PDFView with a per-page InkCanvasView overlay (PDFKit overlay API, iOS 16+).
/// - Prevents Apple Pencil strokes from triggering PDFView double-tap zoom / pinch zoom.
/// - Implements optional palm rejection guard while writing rapidly with Apple Pencil.
/// - Dynamically scales InkCanvasView backing store when zoomed in so ink stays razor sharp.
struct PDFCanvasView: UIViewRepresentable {
    @Environment(\.colorScheme) var paperScheme
    @AppStorage("nightPaper") var nightEnabled = true
    var night: Bool { nightEnabled && paperScheme == .dark }
    @ObservedObject var viewModel: EditorViewModel
    var onActivate: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel, onActivate: onActivate)
    }

    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        let id = coordinator.noteID
        guard let page = view.currentPage, let doc = view.document else { return }
        let p = view.convert(CGPoint(x:view.bounds.midX,y:view.bounds.midY),to:page)
        UserDefaults.standard.set([Double(doc.index(for:page)),Double(p.x),Double(p.y),Double(view.scaleFactor)],forKey:"reader."+id.uuidString)
    }

    func makeUIView(context: Context) -> PDFView {
        context.coordinator.night = night
        let pdfView = PDFView()
        pdfView.pageOverlayViewProvider = context.coordinator
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.pageShadowsEnabled = true
        pdfView.backgroundColor = .secondarySystemBackground
        pdfView.minScaleFactor = 0.4
        pdfView.maxScaleFactor = 6.0
        let usesIndependentDoc = viewModel.linkedPDFs.allObjects.contains { $0.window != nil && $0.document === viewModel.document }
        if usesIndependentDoc, let independent = PDFDocument(url: viewModel.store.pdfURL(for: viewModel.item)) {
            context.coordinator.usesIndependentDocument = true
            context.coordinator.lastPageSession = viewModel.pageSession
            pdfView.document = independent
        } else {
            context.coordinator.usesIndependentDocument = false
            context.coordinator.lastPageSession = viewModel.pageSession
            pdfView.document = viewModel.document
        }
        pdfView.layoutDocumentView()
        context.coordinator.pdfView = pdfView
        context.coordinator.captureBaselineScaleIfNeeded(pdfView)
        context.coordinator.startObserving(pdfView)
        context.coordinator.configureGestures(pdfView)

        let tapActivate = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleContainerTap(_:))
        )
        tapActivate.cancelsTouchesInView = false
        tapActivate.delaysTouchesBegan = false
        tapActivate.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tapActivate.delegate = context.coordinator
        pdfView.addGestureRecognizer(tapActivate)
        context.coordinator.activationTapRecognizer = tapActivate

        let twoFingerUndo = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTwoFingerUndo)
        )
        twoFingerUndo.numberOfTouchesRequired = 2
        twoFingerUndo.numberOfTapsRequired = 1
        twoFingerUndo.cancelsTouchesInView = false
        twoFingerUndo.delaysTouchesBegan = false
        twoFingerUndo.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        twoFingerUndo.delegate = context.coordinator
        pdfView.addGestureRecognizer(twoFingerUndo)
        context.coordinator.twoFingerUndoRecognizer = twoFingerUndo

        let threeFingerRedo = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleThreeFingerRedo)
        )
        threeFingerRedo.numberOfTouchesRequired = 3
        threeFingerRedo.numberOfTapsRequired = 1
        threeFingerRedo.cancelsTouchesInView = false
        threeFingerRedo.delaysTouchesBegan = false
        threeFingerRedo.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        threeFingerRedo.delegate = context.coordinator
        pdfView.addGestureRecognizer(threeFingerRedo)
        context.coordinator.threeFingerRedoRecognizer = threeFingerRedo

        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = context.coordinator
        pdfView.addInteraction(pencilInteraction)
        let existingPeer = viewModel.linkedPDFs.allObjects.first { $0 !== pdfView && $0.window != nil }
        viewModel.linkedPDFs.add(pdfView)
        if let peer = existingPeer {
            DispatchQueue.main.async { [weak pdfView, weak peer] in
                guard let v = pdfView, let peer,
                      let sv = Coordinator.findScrollView(in: v),
                      let peerSV = Coordinator.findScrollView(in: peer) else { return }
                v.scaleFactor = peer.scaleFactor
                v.layoutDocumentView()
                let b = peerSV.bounds, s = peerSV.contentSize, t = sv.contentSize
                let i = sv.adjustedContentInset
                let cx = max(-i.left, min(t.width - sv.bounds.width + i.right, b.midX / max(1, s.width) * t.width - sv.bounds.width / 2))
                let cy = max(-i.top, min(t.height - sv.bounds.height + i.bottom, b.midY / max(1, s.height) * t.height - sv.bounds.height / 2))
                sv.setContentOffset(CGPoint(x: cx, y: cy), animated: false)
            }
        } else if let a = UserDefaults.standard.array(forKey:"reader."+viewModel.item.id.uuidString) as? [Double], a.count == 4,
           viewModel.requestedPage == nil, let page = pdfView.document?.page(at:Int(a[0])) {
            DispatchQueue.main.async { [weak pdfView] in
                guard let v = pdfView else { return }
                v.scaleFactor = CGFloat(a[3])
                v.layoutDocumentView()
                let size = v.convert(v.bounds,to:page).size
                v.go(to:PDFDestination(page:page,at:CGPoint(x:CGFloat(a[1])-size.width/2,y:CGFloat(a[2])+size.height/2)))
            }
        }
        return pdfView
    }

    func updateUIView(_ pdfView: PDFView, context: Context) {
        context.coordinator.night = night
        context.coordinator.viewModel = viewModel
        context.coordinator.onActivate = onActivate

        let docNeedsReload = context.coordinator.usesIndependentDocument
            ? (context.coordinator.lastPageSession != viewModel.pageSession)
            : (pdfView.document !== viewModel.document)
        if docNeedsReload {
            context.coordinator.lastPageSession = viewModel.pageSession
            context.coordinator.clearPageCache()
            let oldScale = pdfView.scaleFactor
            let oldOffset = Coordinator.findScrollView(in:pdfView)?.contentOffset
            let preserve = viewModel.requestedPage == nil && abs((pdfView.document?.pageCount ?? 0) - viewModel.pageCount) <= 1
            if context.coordinator.usesIndependentDocument {
                pdfView.document = PDFDocument(url: viewModel.store.pdfURL(for: viewModel.item)) ?? viewModel.document
            } else {
                pdfView.document = viewModel.document
            }
            pdfView.layoutDocumentView()
            if preserve, let oldOffset {
                pdfView.scaleFactor = oldScale
                pdfView.layoutDocumentView()
                Coordinator.findScrollView(in:pdfView)?.setContentOffset(oldOffset,animated:false)
            }
            context.coordinator.resetBaselineScale(pdfView)
        }
        context.coordinator.captureBaselineScaleIfNeeded(pdfView)
        context.coordinator.configureGestures(pdfView)
        context.coordinator.refreshCanvases()

        if viewModel.zoomResetToken != context.coordinator.lastZoomResetToken {
            context.coordinator.lastZoomResetToken = viewModel.zoomResetToken
            context.coordinator.resetZoomToFit(pdfView)
        }

        if let requested = viewModel.requestedPage,
           let document = pdfView.document,
           requested >= 0, requested < document.pageCount,
           let page = document.page(at: requested) {
            let focusRect = (viewModel.requestedFocusPage == requested) ? viewModel.requestedFocusRect : nil
            pdfView.go(to: page)
            if let focusRect {
                let pageBounds = page.bounds(for: .cropBox)
                let pdfRect = CGRect(
                    x: pageBounds.minX + focusRect.minX,
                    y: pageBounds.minY + (pageBounds.height - focusRect.maxY),
                    width: max(focusRect.width, 20),
                    height: max(focusRect.height, 20)
                ).insetBy(dx: -40, dy: -40)
                pdfView.go(to: pdfRect, on: page)
            }
            DispatchQueue.main.async {
                viewModel.requestedPage = nil
                viewModel.requestedFocusRect = nil
                viewModel.requestedFocusPage = nil
            }
        }
    }

    final class Coordinator: NSObject, PDFPageOverlayViewProvider, UIPencilInteractionDelegate, UIGestureRecognizerDelegate {
        let noteID: UUID
        var night = false
        weak var viewModel: EditorViewModel?
        var onActivate: (() -> Void)?
        weak var pdfView: PDFView?
        weak var activationTapRecognizer: UITapGestureRecognizer?
        weak var twoFingerUndoRecognizer: UITapGestureRecognizer?
        weak var threeFingerRedoRecognizer: UITapGestureRecognizer?
        private let pageCache: NSCache<NSNumber,InkCanvasView> = {
            let cache = NSCache<NSNumber,InkCanvasView>()
            cache.countLimit = 3
            cache.totalCostLimit = 48000000
            return cache
        }()
        private var canvases: [Int: InkCanvasView] = [:]
        private var pageObserver: NSObjectProtocol?
        private var scaleObserver: NSObjectProtocol?
        private var palmGuardWorkItem: DispatchWorkItem?
        private var baselineScaleFactor: CGFloat = 0
        private var isProgrammaticZoom = false
        private var isDraggingLassoSelection = false
        var lastZoomResetToken = 0

        init(viewModel: EditorViewModel, onActivate: (() -> Void)?) {
            noteID = viewModel.item.id
            self.viewModel = viewModel
            self.onActivate = onActivate
        }

        deinit {
            if let pageObserver { NotificationCenter.default.removeObserver(pageObserver) }
            if let scaleObserver { NotificationCenter.default.removeObserver(scaleObserver) }
            palmGuardWorkItem?.cancel()
        }

        @objc func handleContainerTap(_ gesture: UITapGestureRecognizer) {
            onActivate?()
            // The canvas owns object taps. Only dismiss here for taps outside any page.
            var target = gesture.view?.hitTest(gesture.location(in: gesture.view), with: nil)
            while let view = target {
                if view is InkCanvasView { return }
                target = view.superview
            }
            if viewModel?.selection != nil { viewModel?.clearSelection() }
        }

        @objc func handleTwoFingerUndo() {
            guard !InkCanvasView.isPencilRecentlyActive else { return }
            onActivate?()
            viewModel?.performGestureUndo()
        }

        @objc func handleThreeFingerRedo() {
            guard !InkCanvasView.isPencilRecentlyActive else { return }
            onActivate?()
            viewModel?.performGestureRedo()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        func captureBaselineScaleIfNeeded(_ pdfView: PDFView) {
            if baselineScaleFactor <= 0.01 {
                let fit = pdfView.scaleFactorForSizeToFit
                if fit > 0.05 {
                    baselineScaleFactor = fit
                } else if pdfView.scaleFactor > 0.05 {
                    baselineScaleFactor = pdfView.scaleFactor
                }
            }
        }

        func resetBaselineScale(_ pdfView: PDFView) {
            baselineScaleFactor = 0
            captureBaselineScaleIfNeeded(pdfView)
        }

        func resetZoomToFit(_ pdfView: PDFView) {
            isProgrammaticZoom = true
            let fit = pdfView.scaleFactorForSizeToFit > 0.05
                ? pdfView.scaleFactorForSizeToFit
                : (baselineScaleFactor > 0.05 ? baselineScaleFactor : 1.0)
            baselineScaleFactor = fit
            UIView.animate(withDuration: 0.22) {
                pdfView.scaleFactor = fit
            }
            pdfView.autoScales = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.isProgrammaticZoom = false
                self?.updateCanvasZoomScales()
            }
            viewModel?.reportZoomChanged(percentage: 100, interactive: true)
        }

        func startObserving(_ pdfView: PDFView) {
            pageObserver = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged, object: pdfView, queue: .main
            ) { [weak self] _ in
                guard let self, let pdfView = self.pdfView,
                      let document = pdfView.document,
                      let page = pdfView.currentPage else { return }
                let index = document.index(for: page)
                self.viewModel?.pageChanged(to: index)
                self.updateCanvasZoomScales()
            }

            scaleObserver = NotificationCenter.default.addObserver(
                forName: .PDFViewScaleChanged, object: pdfView, queue: .main
            ) { [weak self] _ in
                guard let self, let pdfView = self.pdfView else { return }
                self.captureBaselineScaleIfNeeded(pdfView)
                let base = max(self.baselineScaleFactor, 0.1)
                let pct = max(10, min(999, Int(round((pdfView.scaleFactor / base) * 100))))
                self.sharpness?.cancel()
                let notify = !self.isProgrammaticZoom
                let job = DispatchWorkItem { [weak self, weak pdfView] in
                    guard let self, let pdfView else { return }
                    if notify && pct != self.lastReportedZoomPct {
                        self.lastReportedZoomPct = pct
                        self.viewModel?.reportZoomChanged(percentage:pct,interactive:true)
                    }
                    self.updateCanvasZoomScales()
                    if let document = pdfView.documentView {
                        self.refreshTiles(document, in:pdfView)
                    }
                }
                self.sharpness = job
                DispatchQueue.main.asyncAfter(deadline:.now()+0.12,execute:job)
            }
        }

        private var sharpness: DispatchWorkItem?
        private func refreshTiles(_ view:UIView, in pdf:PDFView) {
            guard !(view is InkCanvasView) else { return }
            let rect = view.convert(pdf.bounds,from:pdf).intersection(view.bounds)
            guard !rect.isEmpty else { return }
            if view.layer is CATiledLayer { view.setNeedsDisplay(rect) }
            for child in view.subviews { refreshTiles(child,in:pdf) }
        }

        private var lastReportedZoomPct: Int = 100

        private func updateCanvasZoomScales() {
            guard let pdfView, let document = pdfView.document else { return }
            let visibleIndices = Set(pdfView.visiblePages.map { document.index(for: $0) })
            let factor = max(1.0, pdfView.scaleFactor)
            for (index, canvas) in canvases {
                if visibleIndices.contains(index) {
                    canvas.setZoomRenderScale(factor)
                } else {
                    canvas.setZoomRenderScale(1.0)
                }
            }
        }

        // MARK: Overlay provider

        func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
            guard let viewModel, let document = view.document else { return nil }
            let index = document.index(for: page)
            let key = NSNumber(value:index)
            let canvas = canvases[index] ?? pageCache.object(forKey:key) ?? InkCanvasView()
            pageCache.removeObject(forKey:key)
            canvases[index] = canvas
            canvas.isInfiniteWhiteboard = false
            canvas.pageIndex = index
            canvas.pdfPage = page
            canvas.pageSize = page.bounds(for: .cropBox).size
            canvas.applyPaper(night, page:page)
            canvas.template = viewModel.ink.template
            canvas.layers = viewModel.ink.layers
            canvas.activeLayerID = viewModel.ink.activeLayer.id
            let content = viewModel.ink.content(for: index)
            if canvas.content != content {
                canvas.content = content
            }
            canvas.setZoomRenderScale(max(1.0, view.scaleFactor))
            canvas.replayAudio = viewModel.replayAudio
            canvas.syncTextEditor(viewModel)
            canvas.searchHighlightRects = viewModel.searchHighlights[index] ?? []
            canvas.settingsProvider = { [weak viewModel] in
                viewModel?.settings ?? ToolSettings()
            }
            canvas.onPaneActivated = { [weak self] in
                self?.onActivate?()
            }
            canvas.onPencilActivity = { [weak self] in
                self?.engagePalmRejectionGuardIfNeeded()
            }
            canvas.onTouchActiveChanged = { [weak viewModel] active in
                viewModel?.setCanvasTouchActive(active)
            }
            // Synchronous main-thread callbacks eliminate 1-frame ink disappearance flicker!
            canvas.onStrokeFinished = { [weak viewModel] page, stroke in
                guard let viewModel else { return }
                viewModel.addStroke(page:page,stroke:stroke)
                if page == viewModel.pageCount-1 {
                    let session = viewModel.pageSession
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.18) { [weak viewModel] in
                        viewModel?.extendAfterWriting(page,session:session)
                    }
                }
            }
            canvas.onEraseBegan = { [weak viewModel] page in
                viewModel?.eraseBegan(page: page)
            }
            canvas.onEraseEnded = { [weak viewModel] page, strokes in
                viewModel?.eraseEnded(page: page, content: strokes)
            }
            canvas.onSelectionChanged = { [weak viewModel] selection in
                viewModel?.selectionChanged(selection)
            }
            canvas.onSelectionTappedInside = { [weak viewModel] in
                viewModel?.revealSelectionToolbar()
            }
            canvas.onSelectionDragActiveChanged = { [weak self] dragging in
                self?.isDraggingLassoSelection = dragging
                if let pdfView = self?.pdfView {
                    self?.configureGestures(pdfView)
                }
            }
            canvas.onSelectionMoved = { [weak viewModel] page, selection, dx, dy in
                viewModel?.moveSelection(page: page, selection: selection, dx: dx, dy: dy)
            }
            canvas.onTapeFinished = { [weak viewModel] page, tape in
                viewModel?.addTape(page: page, tape: tape)
            }
            canvas.onTapeToggle = { [weak viewModel] page, tapeID in
                viewModel?.toggleTape(page: page, tapeID: tapeID)
            }
            canvas.isUserInteractionEnabled = true
            configureGestures(view, force: true)
            #if targetEnvironment(simulator)
            if index == 0 && CommandLine.arguments.contains("-InkPageLassoPreview") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak canvas] in canvas?.previewSelection() }
            }
            #endif
            return canvas
        }

        func pdfView(_ view: PDFView, willEndDisplayingOverlayView overlayView: UIView,
                     for page: PDFPage) {
            if let canvas = overlayView as? InkCanvasView {
                if !canvas.hasActiveTouch && canvas.canCachePage {
                    pageCache.setObject(canvas,forKey:NSNumber(value:canvas.pageIndex),cost:Int(canvas.bounds.width*canvas.bounds.height*16))
                }
                canvases.removeValue(forKey: canvas.pageIndex)
            }
        }

        var usesIndependentDocument = false
        var lastPageSession = UUID()

        func clearPageCache() {
            pageCache.removeAllObjects()
        }

        private var lastSelectionClearToken = 0
        private var lastSelectionScaleToken = 0

        func refreshCanvases() {
            guard let viewModel else { return }
            UIView.performWithoutAnimation {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                defer { CATransaction.commit() }

                let clearSelection = viewModel.selectionClearToken != lastSelectionClearToken
                lastSelectionClearToken = viewModel.selectionClearToken

                let scaleEvent = viewModel.selectionScaleEvent
                let shouldScaleLasso = scaleEvent != nil && scaleEvent!.token != lastSelectionScaleToken
                if let scaleEvent { lastSelectionScaleToken = scaleEvent.token }

                for (index, canvas) in canvases {
                    let activePage = pdfView?.document?.page(at: index) ?? viewModel.document?.page(at: index)
                    canvas.pdfPage = activePage
                    canvas.applyPaper(night, page: activePage)
                    canvas.template = viewModel.ink.template
                    canvas.layers = viewModel.ink.layers
                    canvas.activeLayerID = viewModel.ink.activeLayer.id

                    // NEVER overwrite canvas.content while an active touch (e.g. squeeze-to-eraser or drawing) is in progress!
                    if !canvas.hasActiveTouch {
                        let content = viewModel.ink.content(for: index)
                        if canvas.content != content {
                            canvas.content = content
                        }
                        if shouldScaleLasso, let scaleEvent, viewModel.selection?.pageIndex == index {
                            canvas.applyScaleToLasso(factor: scaleEvent.factor, center: scaleEvent.center)
                        }
                        if clearSelection || viewModel.settings.selectedTool != .lasso {
                            canvas.clearSelection()
                        }
                    }

                    canvas.replayAudio = viewModel.replayAudio
                    canvas.syncTextEditor(viewModel)
                    canvas.searchHighlightRects = viewModel.searchHighlights[index] ?? []
                    canvas.isUserInteractionEnabled = true
                }
            }
        }

        // MARK: Gesture isolation & Palm Rejection

        private func engagePalmRejectionGuardIfNeeded() {
            guard let pdfView, let viewModel, viewModel.settings.palmRejection else { return }
            configureGestures(pdfView)
            palmGuardWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, let pdfView = self.pdfView else { return }
                self.configureGestures(pdfView)
            }
            palmGuardWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.56, execute: item)
        }

        /// Restricts ALL PDFView internal zoom/tap/scroll/selection recognizers strictly away from
        /// Apple Pencil touches so rapid handwriting NEVER triggers double-tap zoom, and pauses
        /// finger pan/pinch while Apple Pencil is actively writing when palm rejection is enabled.
        private var gestureState: [Bool] = []
        private let pullHint = UILabel()
        private let ring = CAShapeLayer()
        private var armedEdge = 0
        private func trackPull(_ pan: UIPanGestureRecognizer) {
            guard let scroll = configuredScroll, let model = viewModel, let pdfView,
                  !scroll.isZooming, pan.numberOfTouches <= 1,
                  UserDefaults.standard.object(forKey:"pullExtendPages") as? Bool ?? true else {
                armedEdge = 0
                pullHint.removeFromSuperview()
                return
            }
            if pan.state == .ended || pan.state == .cancelled || pan.state == .failed {
                let edge = armedEdge
                armedEdge = 0
                pullHint.removeFromSuperview()
                if pan.state == .ended && edge != 0 {
                    model.insertBlankPage(after:edge < 0 ? -1 : model.pageCount-1)
                }
                return
            }
            let top = -scroll.adjustedContentInset.top
            let bottom = max(top,scroll.contentSize.height-scroll.bounds.height+scroll.adjustedContentInset.bottom)
            let offset = scroll.contentOffset.y
            let distance = max(top-offset,offset-bottom)
            guard distance > 12 else { armedEdge = 0; pullHint.removeFromSuperview(); return }
            let first = offset < top
            let next = distance >= 94 ? (first ? -1 : 1) : 0
            if next != 0 && armedEdge == 0 { UISelectionFeedbackGenerator().selectionChanged() }
            armedEdge = next
            if pullHint.superview == nil {
                pdfView.addSubview(pullHint)
                pullHint.isUserInteractionEnabled = false
                pullHint.font = .preferredFont(forTextStyle:.footnote)
                pullHint.textAlignment = .center
                pullHint.backgroundColor = .secondarySystemBackground
                pullHint.layer.cornerRadius = 18
                pullHint.clipsToBounds = true
                ring.path = UIBezierPath(arcCenter:CGPoint(x:19,y:18),radius:10,startAngle: -CGFloat.pi/2,endAngle:1.5*CGFloat.pi,clockwise:true).cgPath
                ring.fillColor = nil
                ring.lineWidth = 2
                ring.strokeColor = pdfView.tintColor.cgColor
                pullHint.layer.addSublayer(ring)
            }
            ring.strokeEnd = min(1,distance/94)
            pullHint.frame = CGRect(x:pdfView.bounds.midX-96,y:first ? 98 : pdfView.bounds.height-82,width:192,height:36)
            pullHint.text = "    " + (next == 0 ? "拉动" : "松开") + (first ? "添加上一页" : "添加下一页")
        }

        @objc private func updateGlide(_ pan: UIPanGestureRecognizer) {
            trackPull(pan)
            guard let scroll = configuredScroll, pan.state == .changed || pan.state == .began else { return }
            let velocity = pan.velocity(in: scroll)
            let drag = InkCanvasView.scrollDrag(hypot(velocity.x,velocity.y))
            scroll.decelerationRate = UIScrollView.DecelerationRate(rawValue: exp(-drag/1000))
        }

        private var viewportObservation: NSKeyValueObservation?
        private weak var configuredScroll: UIScrollView?
        func configureGestures(_ pdfView: PDFView, force: Bool = false) {
            guard let viewModel else { return }
            let settings = viewModel.settings
            let directOnly = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            let drawingMode = settings.selectedTool != .hand
            let palmBlocking = drawingMode && settings.palmRejection && InkCanvasView.isPencilRecentlyActive

            let scroll = Self.findScrollView(in: pdfView)
            let state = [drawingMode, settings.fingerDrawing, settings.palmRejection, palmBlocking, isDraggingLassoSelection]
            guard force || scroll !== configuredScroll || state != gestureState else { return }
            let gestureModeChanged = gestureState.first != drawingMode || configuredScroll !== scroll || gestureState.dropFirst(2).first != settings.palmRejection
            if configuredScroll !== scroll {
                scroll?.alwaysBounceVertical = true
                configuredScroll?.panGestureRecognizer.removeTarget(self,action: #selector(updateGlide(_:)))
                scroll?.panGestureRecognizer.addTarget(self,action: #selector(updateGlide(_:)))
                viewportObservation = scroll?.observe(\.bounds, options: [.new]) { [weak self] scrollView, _ in
                    guard let self else { return }
                    if scrollView.isDragging || scrollView.isZooming || scrollView.isDecelerating,
                       let pdf = self.pdfView, let model = self.viewModel, !model.syncingViewport, model.linkedPDFs.count > 1 {
                        model.syncingViewport = true
                        defer { model.syncingViewport = false }
                        for other in model.linkedPDFs.allObjects where other !== pdf && other.window != nil {
                            guard let peer = Self.findScrollView(in:other) else { continue }
                            if scrollView.isZooming { other.scaleFactor = pdf.scaleFactor }
                            func center(_ mid:CGFloat,_ extent:CGFloat,_ target:CGFloat,_ size:CGFloat,_ before:CGFloat,_ after:CGFloat) -> CGFloat {
                                max(-before,min(target-size+after,mid/max(1,extent)*target-size/2))
                            }
                            let b = scrollView.bounds, s = scrollView.contentSize, t = peer.contentSize
                            let i = peer.adjustedContentInset
                            peer.contentOffset = CGPoint(
                                x:center(b.midX,s.width,t.width,peer.bounds.width,i.left,i.right),
                                y:center(b.midY,s.height,t.height,peer.bounds.height,i.top,i.bottom))
                        }
                    }
                    if (scrollView.isDragging || scrollView.isZooming || scrollView.isDecelerating) {
                        if self.viewModel?.isSelectionToolbarVisible == true {
                            self.viewModel?.isSelectionToolbarVisible = false
                        }
                        if self.viewModel?.activePDFTextSelection != nil || self.viewModel?.selectedPDFMarkup != nil {
                            self.viewModel?.clearPDFTextOverlays()
                        }
                    }
                    if let screen = scrollView.window?.screen,
                       scrollView.isDragging || scrollView.isDecelerating || scrollView.isZooming {
                        InkDiagnostics.shared.viewportChanged(screen: screen, board: false,
                                                             zoom: self.pdfView?.scaleFactor ?? 1)
                    }
                    for canvas in self.canvases.values where canvas.window != nil {
                        canvas.refreshViewport(duringPinch: scrollView.isZooming)
                    }
                }
            }
            configuredScroll = scroll
            gestureState = state
            if let scrollView = scroll {
                scrollView.delaysContentTouches = false
                scrollView.canCancelContentTouches = !(drawingMode && settings.fingerDrawing) && !isDraggingLassoSelection
                if (drawingMode && settings.fingerDrawing) || palmBlocking || isDraggingLassoSelection {
                    scrollView.panGestureRecognizer.isEnabled = false
                } else {
                    scrollView.panGestureRecognizer.isEnabled = true
                    scrollView.panGestureRecognizer.allowedTouchTypes = drawingMode ? directOnly : directOnly + [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
                }
                if let pinch = scrollView.pinchGestureRecognizer {
                    pinch.allowedTouchTypes = directOnly
                    pinch.isEnabled = !palmBlocking
                }
            }

            if !force && !settings.fingerDrawing && !isDraggingLassoSelection && !gestureModeChanged { return }
            Self.restrictGesturesRecursively(
                in: pdfView,
                directOnly: directOnly,
                drawingMode: drawingMode,
                palmRejection: settings.palmRejection,
                palmBlocking: palmBlocking,
                keepRecognizer: activationTapRecognizer
            )
        }

        private static func restrictGesturesRecursively(
            in view: UIView,
            directOnly: [NSNumber],
            drawingMode: Bool,
            palmRejection: Bool,
            palmBlocking: Bool,
            keepRecognizer: UIGestureRecognizer?
        ) {
            if let recognizers = view.gestureRecognizers {
                for recognizer in recognizers where recognizer !== keepRecognizer {
                    // Never allow Apple Pencil touches to trigger PDFView tap-zoom, pinch, pan, or text-selection loupe!
                    if drawingMode && recognizer.allowedTouchTypes != directOnly {
                        recognizer.allowedTouchTypes = directOnly
                    }
                    if let tap = recognizer as? UITapGestureRecognizer, tap.numberOfTapsRequired >= 2 {
                        // Disable double-tap-to-zoom completely in drawing mode when palm rejection is on,
                        // and always block it while Pencil is active.
                        tap.isEnabled = !(drawingMode && (palmRejection || palmBlocking))
                    } else if recognizer is UILongPressGestureRecognizer {
                        // Disable PDFView's built-in text selection loupe so our InkCanvasView Smart Highlighter & Text Tool PDF action bar handle native PDF text cleanly!
                        recognizer.isEnabled = false
                    }
                }
            }
            for subview in view.subviews where !(subview is InkCanvasView) {
                restrictGesturesRecursively(
                    in: subview,
                    directOnly: directOnly,
                    drawingMode: drawingMode,
                    palmRejection: palmRejection,
                    palmBlocking: palmBlocking,
                    keepRecognizer: keepRecognizer
                )
            }
        }

        static func findScrollView(in view: UIView) -> UIScrollView? {
            if let scrollView = view as? UIScrollView { return scrollView }
            for subview in view.subviews {
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }

        // MARK: Apple Pencil gestures

        func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
            onActivate?()
            viewModel?.pencilDoubleTap()
        }

        @available(iOS 17.5, *)
        func pencilInteraction(_ interaction: UIPencilInteraction,
                               didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
            let began = squeeze.phase == .began
            let ended = squeeze.phase == .ended || squeeze.phase == .cancelled
            guard began || ended else { return }
            onActivate?()
            viewModel?.pencilSqueeze(began: began)
        }
    }
}
