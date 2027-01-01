import PDFKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Lightweight gesture gate that yields `UIScrollView.panGestureRecognizer` (via `require(toFail:)`)
/// ONLY when a single-finger touch lands on an active selection chrome, shape vertex, or PDF text handle.
/// Never toggles `panGestureRecognizer.isEnabled` inside `hitTest(_:with:)`, preventing UIKit touch lockout.
final class SelectionDragGuardRecognizer: UIGestureRecognizer {
    var shouldClaimTouch: ((UITouch, UIEvent) -> (claim: Bool, reason: String))?
    private var trackedTouch: UITouch?
    private var startPoint: CGPoint = .zero

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let activeCount = event.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        if activeCount > 1 {
            if state == .possible {
                InkDiagnostics.shared.record("sel_guard fail_multitouch active=\(activeCount)")
                state = .failed
            } else if state == .began || state == .changed {
                state = .cancelled
            }
            return
        }
        guard trackedTouch == nil, let touch = touches.first else { return }
        guard touch.type == .direct else {
            state = .failed
            return
        }
        if let decision = shouldClaimTouch?(touch, event), decision.claim {
            trackedTouch = touch
            startPoint = touch.location(in: view)
            InkDiagnostics.shared.record("sel_guard claim \(decision.reason)")
        } else {
            state = .failed
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        let activeCount = event.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        if activeCount > 1 {
            InkDiagnostics.shared.record("sel_guard multitouch_yield active=\(activeCount)")
            state = (state == .began || state == .changed) ? .cancelled : .failed
            return
        }
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        let pt = tracked.location(in: view)
        let dist = hypot(pt.x - startPoint.x, pt.y - startPoint.y)
        if state == .possible {
            if dist >= 2.5 {
                state = .began
                InkDiagnostics.shared.record("sel_guard began dist=\(String(format: "%.1f", dist))")
            }
        } else if state == .began || state == .changed {
            state = .changed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        if state == .began || state == .changed {
            state = .ended
            InkDiagnostics.shared.record("sel_guard ended")
        } else {
            state = .failed
            InkDiagnostics.shared.record("sel_guard tap_fail")
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        state = (state == .began || state == .changed) ? .cancelled : .failed
        InkDiagnostics.shared.record("sel_guard cancelled")
    }

    override func reset() {
        trackedTouch = nil
        startPoint = .zero
        super.reset()
    }
}

/// PDFView subclass that forwards hit-tests to active text-box / selection chrome
/// even when dragged partially outside a PDF page's bounds. Once deselected,
/// touches outside page bounds naturally ignore any off-page overflow.
final class InkPDFView: PDFView {
    var updateWritingInset: (() -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        updateWritingInset?()
    }
    var canvasesProvider: (() -> [InkCanvasView])?
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let canvases = canvasesProvider?() {
            for canvas in canvases where canvas.window != nil {
                let p = convert(point, to: canvas)
                if let hit = canvas.hitTestOutOfBoundsChrome(p, with: event) {
                    return hit
                }
            }
        }
        return super.hitTest(point, with: event)
    }
}

/// PDFView with a per-page InkCanvasView overlay (PDFKit overlay API, iOS 16+).
/// - Prevents Apple Pencil strokes from triggering PDFView double-tap zoom / pinch zoom.
/// - Implements optional palm rejection guard while writing rapidly with Apple Pencil.
/// - Dynamically scales InkCanvasView backing store when zoomed in so ink stays razor sharp.
struct PDFCanvasView: UIViewRepresentable {
    @Environment(\.colorScheme) var paperScheme
    @AppStorage("nightPaper") var nightEnabled = true
    @AppStorage(NightPaper.grayKey) var nightPaperGray = NightPaper.defaultGray
    @AppStorage("singlePage") var singlePage = false
    @AppStorage("narrowMargins") var narrowMargins = false
    private var effectiveSinglePage: Bool { viewModel.noteViewModeOverride ?? singlePage }
    var night: Bool { nightEnabled && paperScheme == .dark }
    @ObservedObject var viewModel: EditorViewModel
    var isActive = true
    var isSecondaryPane = false
    var onActivate: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel, isSecondaryPane: isSecondaryPane, onActivate: onActivate)
    }

    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        coordinator.saveReaderPosition(view)
    }

    func makeUIView(context: Context) -> PDFView {
        context.coordinator.night = night
        let pdfView = InkPDFView()
        pdfView.canvasesProvider = { [weak coord = context.coordinator] in
            coord?.activeCanvases ?? []
        }
        let selGuard = SelectionDragGuardRecognizer()
        selGuard.cancelsTouchesInView = false
        selGuard.delaysTouchesBegan = false
        selGuard.delaysTouchesEnded = false
        selGuard.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        selGuard.delegate = context.coordinator
        selGuard.shouldClaimTouch = { [weak coord = context.coordinator, weak pdfView] touch, _ in
            guard let coord, let pdfView else { return (false, "nil") }
            if touch.view is UIControl { return (false, "control") }
            for canvas in coord.activeCanvases where canvas.window != nil {
                let pt = touch.location(in: canvas)
                if canvas.hitsPDFSelectionHandle(atViewPoint: pt) {
                    return (true, "pdf_handle p\(canvas.pageIndex)")
                }
                if canvas.hitsActiveSelectionChrome(atViewPoint: pt) {
                    let sel = canvas.selection
                    let desc = "p\(canvas.pageIndex) imgs=\(sel?.imageIDs.count ?? 0) str=\(sel?.strokeIDs.count ?? 0) txt=\(sel?.textIDs.count ?? 0) inBounds=\(canvas.bounds.contains(pt))"
                    return (true, desc)
                }
            }
            _ = pdfView
            return (false, "outside")
        }
        pdfView.addGestureRecognizer(selGuard)
        context.coordinator.selectionDragGuard = selGuard
        pdfView.pageOverlayViewProvider = context.coordinator
        pdfView.autoScales = true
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
        // Apply display layout AFTER setting document so PDFKit runs only ONE layoutDocumentView() pass on open!
        context.coordinator.applyDisplayLayout(to: pdfView, singlePage: effectiveSinglePage, narrowMargins: narrowMargins)
        for sub in pdfView.subviews {
            if let sv = sub as? UIScrollView {
                sv.contentInsetAdjustmentBehavior = .never
                sv.isDirectionalLockEnabled = false
            }
        }
        Coordinator.disableDirectionalLockRecursively(in: pdfView)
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
        tapActivate.delaysTouchesEnded = false
        tapActivate.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.pencil.rawValue)
        ]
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
        twoFingerUndo.delaysTouchesEnded = false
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
        threeFingerRedo.delaysTouchesEnded = false
        threeFingerRedo.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        threeFingerRedo.delegate = context.coordinator
        pdfView.addGestureRecognizer(threeFingerRedo)
        context.coordinator.shortcuts.install(on:pdfView,model:viewModel)
        context.coordinator.threeFingerRedoRecognizer = threeFingerRedo

        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = context.coordinator
        pdfView.addInteraction(pencilInteraction)
        let savedReader = context.coordinator.loadSavedReaderPosition()
        if viewModel.requestedPage == nil, let savedReader {
            context.coordinator.pendingRestoreState = savedReader
        }
        var positionFirstPage = (savedReader == nil) && (viewModel.requestedPage ?? 0) == 0
        pdfView.updateWritingInset = { [weak pdfView, weak coordinator = context.coordinator] in
            guard !SplitResizeCoordinator.shared.isResizing else { return }
            guard let view = pdfView, let scroll = coordinator?.configuredScroll,
                  coordinator?.viewModel?.showTextEditor != true,
                  !scroll.isZooming, !scroll.isDragging, !scroll.isDecelerating,
                  view.bounds.height > 0, let first = view.document?.page(at: 0) else { return }
            let height = view.convert(first.bounds(for: view.displayBox), from: first).height
            guard height.isFinite, height > 0 else { return }
            let top = round(height * 0.2)
            let initial = positionFirstPage && coordinator?.pendingRestoreState == nil
            positionFirstPage = false
            if abs(scroll.contentInset.top - top) > 0.5 { scroll.contentInset.top = top }
            if coordinator?.pendingRestoreState != nil {
                coordinator?.restoreReaderPositionIfNeeded(view)
            } else if initial {
                scroll.contentOffset.y = -scroll.adjustedContentInset.top
            }
        }
        pdfView.setNeedsLayout()
        viewModel.linkedPDFs.add(pdfView)
        context.coordinator.attachLifecyclePersistence(for: pdfView)
        return pdfView
    }

    func updateUIView(_ pdfView: PDFView, context: Context) {
        context.coordinator.night = night
        context.coordinator.viewModel = viewModel
        context.coordinator.onActivate = onActivate
        context.coordinator.applyDisplayLayout(to: pdfView, singlePage: effectiveSinglePage, narrowMargins: narrowMargins)
        if viewModel.requestedPage != nil {
            context.coordinator.pendingRestoreState = nil
        }
        context.coordinator.restoreReaderPositionIfNeeded(pdfView)

        let docNeedsReload = context.coordinator.usesIndependentDocument
            ? (context.coordinator.lastPageSession != viewModel.pageSession)
            : (pdfView.document !== viewModel.document)
        if docNeedsReload {
            context.coordinator.lastPageSession = viewModel.pageSession
            context.coordinator.clearPageCache()
            let oldScale = pdfView.scaleFactor
            let oldOffset = Coordinator.findScrollView(in:pdfView)?.contentOffset
            let preserve = !isActive || viewModel.requestedPage == nil && abs((pdfView.document?.pageCount ?? 0) - viewModel.pageCount) <= 1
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
            if isActive { context.coordinator.resetZoomToFit(pdfView) }
        }

        if isActive, let requested = viewModel.requestedPage,
           let document = pdfView.document,
           requested >= 0, requested < document.pageCount,
           let page = document.page(at: requested) {
            let focusRect = (viewModel.requestedFocusPage == requested) ? viewModel.requestedFocusRect : nil
            let isContinuousVertical = pdfView.displayDirection != .horizontal && !pdfView.isUsingPageViewController
            if isContinuousVertical,
               let scrollView = Coordinator.findScrollView(in: pdfView),
               let docView = pdfView.documentView {
                let pageBounds = page.bounds(for: .cropBox)
                let targetPageRect: CGRect
                if let focusRect {
                    targetPageRect = CGRect(
                        x: pageBounds.minX + focusRect.minX,
                        y: pageBounds.minY + (pageBounds.height - focusRect.maxY),
                        width: max(focusRect.width, 20),
                        height: max(focusRect.height, 20)
                    ).insetBy(dx: -40, dy: -40)
                } else {
                    targetPageRect = pageBounds
                }
                let rectInPDF = pdfView.convert(targetPageRect, from: page)
                let rectInScroll = pdfView.convert(rectInPDF, to: scrollView)
                let minY = -scrollView.adjustedContentInset.top
                let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
                let desiredY: CGFloat
                if focusRect != nil {
                    desiredY = rectInScroll.midY - scrollView.bounds.height * 0.45
                } else {
                    let topPadding = min(24, max(0, (scrollView.bounds.height - rectInScroll.height) * 0.15))
                    desiredY = rectInScroll.minY - scrollView.adjustedContentInset.top - topPadding
                }
                let clampedY = min(max(desiredY, minY), maxY)
                if docView.bounds.height > 0 && abs(clampedY - scrollView.contentOffset.y) > 0.5 {
                    scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: clampedY), animated: true)
                } else {
                    pdfView.go(to: page)
                }
            } else {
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
        let isSecondaryPane: Bool
        var night = false
        let shortcuts = CanvasShortcuts()
        weak var viewModel: EditorViewModel?
        var onActivate: (() -> Void)?
        weak var pdfView: PDFView?
        private var resignObserver: NSObjectProtocol?
        var pendingRestoreState: [Double]?
        private var restoreRetryCount = 0

        private var viewportStorageKey: String {
            isSecondaryPane ? "reader.split." + noteID.uuidString : "reader." + noteID.uuidString
        }
        weak var selectionDragGuard: SelectionDragGuardRecognizer?
        weak var activationTapRecognizer: UITapGestureRecognizer?
        weak var twoFingerUndoRecognizer: UITapGestureRecognizer?
        weak var threeFingerRedoRecognizer: UITapGestureRecognizer?
        private let pageCache: NSCache<NSNumber,InkCanvasView> = {
            let cache = NSCache<NSNumber,InkCanvasView>()
            cache.countLimit = 6
            cache.totalCostLimit = 96_000_000
            return cache
        }()
        private var canvases: [Int: InkCanvasView] = [:]
        var activeCanvases: [InkCanvasView] { Array(canvases.values) }
        private var pageObserver: NSObjectProtocol?
        private var scaleObserver: NSObjectProtocol?
        private var splitBeginObserver: NSObjectProtocol?
        private var splitEndObserver: NSObjectProtocol?
        private var wasAutoScalingBeforeSplitResize = false
        private var palmGuardWorkItem: DispatchWorkItem?
        private var baselineScaleFactor: CGFloat = 0
        private var isProgrammaticZoom = false
        private var isDraggingLassoSelection = false
        var lastZoomResetToken = 0

        init(viewModel: EditorViewModel, isSecondaryPane: Bool, onActivate: (() -> Void)?) {
            noteID = viewModel.item.id
            self.isSecondaryPane = isSecondaryPane
            self.viewModel = viewModel
            self.onActivate = onActivate
        }

        deinit {
            if let pageObserver { NotificationCenter.default.removeObserver(pageObserver) }
            if let scaleObserver { NotificationCenter.default.removeObserver(scaleObserver) }
            if let splitBeginObserver { NotificationCenter.default.removeObserver(splitBeginObserver) }
            if let splitEndObserver { NotificationCenter.default.removeObserver(splitEndObserver) }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            palmGuardWorkItem?.cancel()
        }

        func loadSavedReaderPosition() -> [Double]? {
            if let own = UserDefaults.standard.array(forKey: viewportStorageKey) as? [Double], own.count == 4 {
                return own
            }
            if isSecondaryPane,
               let fallback = UserDefaults.standard.array(forKey: "reader." + noteID.uuidString) as? [Double],
               fallback.count == 4 {
                return fallback
            }
            return nil
        }

        func saveReaderPosition(_ view: PDFView) {
            guard pendingRestoreState == nil,
                  view.bounds.width > 10, view.bounds.height > 10,
                  let page = view.currentPage, let doc = view.document else { return }
            let idx = doc.index(for: page)
            guard idx != NSNotFound else { return }
            let p = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: page)
            guard p.x.isFinite && p.y.isFinite && view.scaleFactor.isFinite else { return }
            UserDefaults.standard.set([Double(idx), Double(p.x), Double(p.y), Double(view.scaleFactor)],
                                      forKey: viewportStorageKey)
        }

        func attachLifecyclePersistence(for view: PDFView) {
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
            }
            resignObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
            ) { [weak self, weak view] _ in
                guard let self, let view else { return }
                self.saveReaderPosition(view)
            }
        }

        func restoreReaderPositionIfNeeded(_ view: PDFView) {
            guard let a = pendingRestoreState, a.count == 4,
                  view.bounds.width > 10, view.bounds.height > 10,
                  let doc = view.document,
                  let page = doc.page(at: min(max(0, Int(a[0])), max(0, doc.pageCount - 1))) else { return }
            let targetScale = CGFloat(a[3])
            guard targetScale > 0.05 && targetScale.isFinite else {
                pendingRestoreState = nil
                return
            }
            isProgrammaticZoom = true
            view.scaleFactor = targetScale
            view.layoutDocumentView()
            let docReady = (view.documentView?.bounds.height ?? 0) > 10
            let size = view.convert(view.bounds, to: page).size
            let dest = PDFDestination(page: page, at: CGPoint(x: CGFloat(a[1]) - size.width * 0.5,
                                                              y: CGFloat(a[2]) + size.height * 0.5))
            view.go(to: dest)
            isProgrammaticZoom = false
            captureBaselineScaleIfNeeded(view)
            if docReady || restoreRetryCount >= 4 {
                pendingRestoreState = nil
                restoreRetryCount = 0
                updateCanvasZoomScales()
            } else {
                restoreRetryCount += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self, weak view] in
                    guard let self, let view else { return }
                    self.restoreReaderPositionIfNeeded(view)
                }
            }
        }

        @objc func handleContainerTap(_ gesture: UITapGestureRecognizer) {
            onActivate?()
            // The canvas owns object taps. Only dismiss here for taps outside any page.
            var target = gesture.view?.hitTest(gesture.location(in: gesture.view), with: nil)
            while let view = target {
                if view is InkCanvasView { return }
                target = view.superview
            }
            if viewModel?.showTextEditor == true {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
            if viewModel?.activePDFTextSelection != nil || viewModel?.selectedPDFMarkup != nil {
                viewModel?.clearPDFTextOverlays()
            }
            if viewModel?.selection != nil || viewModel?.isSelectionToolbarVisible == true {
                for canvas in canvases.values {
                    canvas.clearSelection(notify: false)
                }
                viewModel?.clearSelection()
            }
        }

        @objc func handleTwoFingerUndo() {
            guard !UserDefaults.standard.bool(forKey:"swipeUndo") else { return }
            guard !InkCanvasView.isPencilRecentlyActive else { return }
            onActivate?()
            viewModel?.performGestureUndo()
        }

        @objc func handleThreeFingerRedo() {
            guard !UserDefaults.standard.bool(forKey:"swipeUndo") else { return }
            guard !InkCanvasView.isPencilRecentlyActive else { return }
            onActivate?()
            viewModel?.performGestureRedo()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === selectionDragGuard || otherGestureRecognizer === selectionDragGuard {
                if gestureRecognizer === configuredScroll?.panGestureRecognizer || otherGestureRecognizer === configuredScroll?.panGestureRecognizer {
                    return false
                }
            }
            return true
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
            splitBeginObserver = NotificationCenter.default.addObserver(
                forName: SplitResizeCoordinator.didBeginNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self, let pdfView = self.pdfView else { return }
                self.sharpness?.cancel()
                self.wasAutoScalingBeforeSplitResize = pdfView.autoScales
                if pdfView.autoScales {
                    pdfView.autoScales = false
                }
            }

            splitEndObserver = NotificationCenter.default.addObserver(
                forName: SplitResizeCoordinator.didEndNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self, let pdfView = self.pdfView else { return }
                (pdfView as? InkPDFView)?.updateWritingInset?()
                if self.wasAutoScalingBeforeSplitResize {
                    self.wasAutoScalingBeforeSplitResize = false
                    self.isProgrammaticZoom = true
                    pdfView.autoScales = true
                    let fit = pdfView.scaleFactorForSizeToFit
                    if fit > 0.05 {
                        self.baselineScaleFactor = fit
                        UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                            pdfView.scaleFactor = fit
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
                        self?.isProgrammaticZoom = false
                        self?.updateCanvasZoomScales()
                    }
                } else {
                    self.scheduleViewportSettle(delay: 0.08)
                }
            }

            pageObserver = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged, object: pdfView, queue: .main
            ) { [weak self] _ in
                guard !SplitResizeCoordinator.shared.isResizing else { return }
                guard let self, let pdfView = self.pdfView,
                      let document = pdfView.document else { return }
                let index: Int = {
                    if let scroll = self.configuredScroll,
                       let edgeIndex = self.resolvedScrollPageIndex(scrollView: scroll, pdfView: pdfView, document: document) {
                        return edgeIndex
                    }
                    guard let page = pdfView.currentPage else { return NSNotFound }
                    return document.index(for: page)
                }()
                guard index != NSNotFound, index >= 0, index < document.pageCount else { return }
                self.viewModel?.pageChanged(to: index)
                self.preloadAdjacentPages(around: index)
                if let scroll = self.configuredScroll,
                   scroll.isDragging || scroll.isDecelerating || scroll.isZooming {
                    if scroll.isDragging || scroll.isDecelerating {
                        self.viewModel?.noteDidScroll(isActivelyScrolling: true)
                    }
                    self.scheduleViewportSettle(delay: 0.14)
                } else {
                    self.updateCanvasZoomScales()
                }
            }

            scaleObserver = NotificationCenter.default.addObserver(
                forName: .PDFViewScaleChanged, object: pdfView, queue: .main
            ) { [weak self] _ in
                guard !SplitResizeCoordinator.shared.isResizing else { return }
                guard let self, let pdfView = self.pdfView else { return }
                self.captureBaselineScaleIfNeeded(pdfView)
                let base = max(self.baselineScaleFactor, 0.1)
                let pct = max(10, min(999, Int(round((pdfView.scaleFactor / base) * 100))))
                if !self.isProgrammaticZoom && pct != self.lastReportedZoomPct {
                    self.lastReportedZoomPct = pct
                    self.viewModel?.reportZoomChanged(percentage: pct, interactive: true)
                }
                self.scheduleViewportSettle(delay: 0.14)
            }
        }

        private var sharpness: DispatchWorkItem?
        private var lastReportedZoomPct: Int = 100

        private func scheduleViewportSettle(delay: TimeInterval = 0.14) {
            sharpness?.cancel()
            let job = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if let scroll = self.configuredScroll,
                   scroll.isDragging || scroll.isDecelerating || scroll.isZooming {
                    if scroll.isDragging || scroll.isDecelerating {
                        self.viewModel?.noteDidScroll(isActivelyScrolling: true)
                    }
                    self.scheduleViewportSettle(delay: 0.12)
                    return
                }
                self.viewModel?.noteDidScroll(isActivelyScrolling: false)
                self.updateCanvasZoomScales()
                if let scroll = self.configuredScroll {
                    self.syncCurrentPageFromScroll(scroll)
                }
                if let pdfView = self.pdfView {
                    self.saveReaderPosition(pdfView)
                }
            }
            sharpness = job
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: job)
        }

        private func preloadAdjacentPages(around center: Int) {
            guard let pdfView, let document = pdfView.document, let viewModel else { return }
            let retina = pdfView.window?.screen.scale ?? UIScreen.main.scale
            let scale = max(1.0, pdfView.scaleFactor) * retina
            let noteID = viewModel.item.id
            let tpl = viewModel.ink.template
            let layers = viewModel.ink.layers
            let isNight = night
            for offset in [-1, 1, 2] {
                let target = center + offset
                guard target >= 0, target < document.pageCount,
                      let pdfPage = document.page(at: target) else { continue }
                let pageSize = pdfPage.bounds(for: .cropBox).size
                let rev = viewModel.pageRevision(for: target)
                let style = viewModel.ink.effectivePaperStyle(for: target)
                let content = viewModel.ink.content(for: target)
                InkCanvasView.preloadPDFPageInk(
                    noteID: noteID,
                    pageIndex: target,
                    revision: rev,
                    pageSize: pageSize,
                    content: content,
                    template: style.template,
                    paperStyle: style,
                    layers: layers,
                    night: isNight,
                    scale: scale
                )
                if offset == 1 {
                    PDFTextLayoutEngine.shared.prewarm(pdfPage: pdfPage)
                }
            }
        }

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
            canvas.showTopSeamHairline = (view.displayDirection != .horizontal && index > 0)
            canvas.pdfPage = page
            canvas.pageSize = page.bounds(for: .cropBox).size
            canvas.applyPaper(night, page:page)
            canvas.paperStyle = viewModel.ink.effectivePaperStyle(for: index)
            canvas.layers = viewModel.ink.layers
            canvas.activeLayerID = viewModel.ink.activeLayer.id
            let rev = viewModel.pageRevision(for: index)
            if canvas.appliedContentRevision != rev {
                canvas.appliedContentRevision = rev
                canvas.content = viewModel.ink.content(for: index)
            }
            let retina = view.window?.screen.scale ?? UIScreen.main.scale
            let zoomScale = max(1.0, view.scaleFactor)
            let isSeamless = view.displayDirection != .horizontal
            let gap = view.pageBreakMargins.top + view.pageBreakMargins.bottom
            canvas.bottomSeamBridgeHeight = (isSeamless && index < document.pageCount - 1) ? gap : 0
            syncCrossPageOverflow()
            let pageH = canvas.pageSize.height
            let hasBottomCrossing = canvas.bottomSeamBridgeHeight > 0.1 && pageH > 1 && (
                canvas.content.images.contains { StrokeRenderer.rotatedBounds(CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height), $0.rotation).maxY > pageH - 2.0 }
                || canvas.content.texts.contains { StrokeRenderer.actualTextRect($0).maxY > pageH - 2.0 }
                || canvas.content.strokes.contains { InkGeometry.strokeBounds($0).maxY > pageH - 2.0 }
            )
            if canvas.crossPageOverflow.isEmpty && !hasBottomCrossing {
                _ = canvas.applyPreloadedPDFInkIfAvailable(noteID: viewModel.item.id, revision: rev, scale: zoomScale * retina)
            }
            canvas.setZoomRenderScale(zoomScale)
            preloadAdjacentPages(around: index)
            PDFTextLayoutEngine.shared.prewarm(pdfPage: page)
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
            canvas.onStrokeFinished = { [weak self, weak viewModel, weak canvas] page, stroke in
                guard let viewModel else { return }
                let rev = viewModel.addStroke(page:page,stroke:stroke)
                canvas?.appliedContentRevision = rev
                self?.updateOverflowCacheForAddedStroke(page: page, stroke: stroke, newRevision: rev)
                self?.syncCrossPageOverflow()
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
            canvas.onEraseEnded = { [weak self, weak viewModel, weak canvas] page, strokes in
                guard let viewModel else { return }
                let rev = viewModel.eraseEnded(page: page, content: strokes)
                canvas?.appliedContentRevision = rev
                // Keep live-erased snapshots active for any neighbor pages not yet finalized until `onCrossPageEraseEnded` finishes them.
                self?.syncCrossPageOverflow(useLiveEraseContent: !(self?.externalErasedPages.isEmpty ?? true))
            }
            canvas.onSelectionChanged = { [weak viewModel] selection in
                viewModel?.selectionChanged(selection)
            }
            canvas.onSelectionTappedInside = { [weak viewModel] in
                viewModel?.revealSelectionToolbar()
            }
            canvas.onSelectionDragActiveChanged = { [weak self] dragging in
                guard let self else { return }
                let changed = (self.isDraggingLassoSelection != dragging)
                self.isDraggingLassoSelection = dragging
                if changed {
                    self.syncCrossPageOverflow()
                }
            }
            canvas.onTextEditingStateChanged = { [weak self] in
                self?.syncCrossPageOverflow()
            }
            canvas.onCrossPageTextTap = { [weak self] sourcePage, pt, textID in
                self?.canvases[sourcePage]?.openTextForEditing(at: pt, target: textID)
            }
            canvas.onSelectionMoved = { [weak self, weak viewModel] page, selection, dx, dy in
                viewModel?.moveSelection(page: page, selection: selection, dx: dx, dy: dy)
                if let self {
                    self.isDraggingLassoSelection = false
                    self.syncCrossPageOverflow()
                }
            }
            canvas.onCrossPageSelectionMoved = { [weak self, weak viewModel] sourcePage, targetPage, selection, dx, dy, polygon, rectangular, handoffContents, handoffFrame in
                guard let self, let viewModel else { return }
                let updated = viewModel.moveSelectionAcrossPages(
                    from: sourcePage,
                    to: targetPage,
                    selection: selection,
                    dx: dx,
                    dy: dy
                )
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if let srcCanvas = self.canvases[sourcePage] {
                    srcCanvas.appliedContentRevision = viewModel.pageRevision(for: sourcePage)
                    srcCanvas.content = viewModel.ink.content(for: sourcePage)
                    srcCanvas.clearSelection(notify: false)
                }
                if let dstCanvas = self.canvases[targetPage] {
                    dstCanvas.appliedContentRevision = viewModel.pageRevision(for: targetPage)
                    dstCanvas.content = viewModel.ink.content(for: targetPage)
                }
                self.isDraggingLassoSelection = false
                // Sync overflow BEFORE installing the destination handoff & starting final renders
                // so neither page ever renders a frame with stale/missing cross-page overflow!
                self.syncCrossPageOverflow()
                if let dstCanvas = self.canvases[targetPage] {
                    if let handoffContents, let handoffFrame {
                        dstCanvas.installCrossPageDragHandoff(contents: handoffContents, frame: handoffFrame)
                    }
                    dstCanvas.adoptExternalSelection(updated, polygon: polygon, rectangular: rectangular)
                    dstCanvas.refresh()
                }
                CATransaction.commit()
                viewModel.revealSelectionToolbar()
            }
            canvas.onConsolidateCrossPageLasso = { [weak self, weak viewModel] targetPage, baseSelection, neighborEntries in
                guard let self, let viewModel else { return baseSelection }
                let combined = viewModel.consolidateSelectionAcrossPages(
                    into: targetPage,
                    baseSelection: baseSelection,
                    from: neighborEntries
                )
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for entry in neighborEntries {
                    if let srcCanvas = self.canvases[entry.sourcePage] {
                        srcCanvas.appliedContentRevision = viewModel.pageRevision(for: entry.sourcePage)
                        srcCanvas.content = viewModel.ink.content(for: entry.sourcePage)
                        srcCanvas.clearSelection(notify: false)
                    }
                }
                if let dstCanvas = self.canvases[targetPage] {
                    dstCanvas.appliedContentRevision = viewModel.pageRevision(for: targetPage)
                    dstCanvas.content = viewModel.ink.content(for: targetPage)
                }
                self.syncCrossPageOverflow()
                CATransaction.commit()
                return combined
            }
            canvas.onTapeFinished = { [weak self, weak viewModel] page, tape in
                viewModel?.addTape(page: page, tape: tape)
                self?.syncCrossPageOverflow()
            }
            canvas.onCrossPageTapesFinished = { [weak self, weak viewModel] entries in
                viewModel?.addTapesAcrossPages(entries)
                self?.syncCrossPageOverflow()
            }
            canvas.onTapeToggle = { [weak self, weak viewModel] page, tapeID in
                viewModel?.toggleTape(page: page, tapeID: tapeID)
                self?.syncCrossPageOverflow()
            }
            // Cross-page writing, erasing, and image/selection dragging across adjacent PDF pages.
            // In seamless reading mode, the narrow seam between adjacent pages is never treated as outside-page.
            canvas.onCrossPageLookup = { [weak self] pointInSource, sourceCanvas in
                guard let self else { return nil }
                let isSeamlessVertical = self.pdfView?.displayDirection != .horizontal
                var bestSeamMatch: (distance: CGFloat, index: Int, point: CGPoint, canvas: InkCanvasView)?
                let srcBounds = sourceCanvas.bounds
                let srcDistY: CGFloat = pointInSource.y < srcBounds.minY
                    ? (srcBounds.minY - pointInSource.y)
                    : (pointInSource.y > srcBounds.maxY ? (pointInSource.y - srcBounds.maxY) : 0)

                // Never route points that are strictly inside the source page to an adjacent page.
                if srcBounds.contains(pointInSource) { return nil }
                for (otherIndex, otherCanvas) in self.canvases where otherIndex != sourceCanvas.pageIndex && otherCanvas.window != nil {
                    let ptInOther = sourceCanvas.convert(pointInSource, to: otherCanvas)
                    if otherCanvas.bounds.contains(ptInOther) {
                        let clamped = CGPoint(
                            x: min(max(ptInOther.x, 0), otherCanvas.bounds.width),
                            y: min(max(ptInOther.y, 0), otherCanvas.bounds.height)
                        )
                        return (otherIndex, otherCanvas.pagePoint(from: clamped), otherCanvas)
                    }
                    if isSeamlessVertical,
                       ptInOther.x >= otherCanvas.bounds.minX - 28,
                       ptInOther.x <= otherCanvas.bounds.maxX + 28 {
                        let otherDistY: CGFloat = ptInOther.y < otherCanvas.bounds.minY
                            ? (otherCanvas.bounds.minY - ptInOther.y)
                            : (ptInOther.y > otherCanvas.bounds.maxY ? (ptInOther.y - otherCanvas.bounds.maxY) : 0)
                        if otherDistY <= 48 && otherDistY < srcDistY {
                            if bestSeamMatch == nil || otherDistY < bestSeamMatch!.distance {
                                let clamped = CGPoint(
                                    x: min(max(ptInOther.x, 0), otherCanvas.bounds.width),
                                    y: min(max(ptInOther.y, 0), otherCanvas.bounds.height)
                                )
                                bestSeamMatch = (otherDistY, otherIndex, otherCanvas.pagePoint(from: clamped), otherCanvas)
                            }
                        }
                    }
                }
                if let match = bestSeamMatch {
                    return (match.index, match.point, match.canvas)
                }
                return nil
            }
            canvas.onCrossPageStrokesFinished = { [weak viewModel] entries in
                guard let viewModel else { return }
                viewModel.addStrokesAcrossPages(entries)
                if let maxPage = entries.map(\.0).max(), maxPage == viewModel.pageCount - 1 {
                    let session = viewModel.pageSession
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak viewModel] in
                        viewModel?.extendAfterWriting(maxPage, session: session)
                    }
                }
            }
            canvas.onCrossPageNeighbors = { [weak self] sourceCanvas in
                guard let self, self.pdfView?.displayDirection != .horizontal else { return [] }
                return self.canvases.values.filter { $0.window != nil && $0.pageIndex != sourceCanvas.pageIndex }
            }
            canvas.onHoverErasePreviewChanged = { [weak self] strokeIDs, fillIDs, tapeIDs in
                guard let self else { return }
                for (_, otherCanvas) in self.canvases where otherCanvas.window != nil {
                    otherCanvas.setExternalHoveredErasePreview(strokes: strokeIDs, fills: fillIDs, tapes: tapeIDs)
                }
            }
            canvas.onCrossPageErasePoint = { [weak self] targetPage, prevPoint, targetPoint, settings, allowCrossForward in
                guard let self,
                      !self.visitedCrossErasePages.contains(targetPage),
                      let targetCanvas = self.canvases[targetPage] else { return }
                let isTopLevel = self.visitedCrossErasePages.isEmpty
                self.visitedCrossErasePages.insert(targetPage)
                defer {
                    if isTopLevel {
                        self.visitedCrossErasePages.removeAll()
                    }
                }
                self.externalErasedPages.insert(targetPage)
                if allowCrossForward {
                    for (otherPage, otherCanvas) in self.canvases where otherPage != targetPage {
                        otherCanvas.clearEraserCursor()
                    }
                }
                let modified = targetCanvas.applyExternalEraser(
                    from: prevPoint, to: targetPoint, settings: settings,
                    allowCrossPageForward: allowCrossForward, showCursor: allowCrossForward)
                if modified {
                    self.syncCrossPageOverflow(useLiveEraseContent: true, immediateEraseRefresh: true)
                }
            }
            canvas.onLocalEraseModified = { [weak self] sourcePage in
                guard let self, self.visitedCrossErasePages.isEmpty else { return }
                self.visitedCrossErasePages.insert(sourcePage)
                defer { self.visitedCrossErasePages.remove(sourcePage) }
                self.syncCrossPageOverflow(useLiveEraseContent: true, immediateEraseRefresh: true)
            }
            canvas.onCrossPageEraseEnded = { [weak self] in
                guard let self else { return }
                let hadExternal = !self.externalErasedPages.isEmpty
                for page in self.externalErasedPages {
                    self.canvases[page]?.finishExternalEraser()
                }
                self.externalErasedPages.removeAll()
                self.visitedCrossErasePages.removeAll()
                if hadExternal {
                    self.syncCrossPageOverflow()
                }
            }
            canvas.onCrossPageSmartHighlightChanged = { [weak self] sourcePage, startPagePt, viewPt, sourceCanvas in
                guard let self else { return }
                self.updateCrossPageSmartHighlight(sourcePage: sourcePage, startPagePt: startPagePt, currentViewPt: viewPt, sourceCanvas: sourceCanvas, commit: false)
            }
            canvas.onCrossPageSmartHighlightEnded = { [weak self] sourcePage, startPagePt, viewPt, sourceCanvas in
                guard let self else { return }
                self.updateCrossPageSmartHighlight(sourcePage: sourcePage, startPagePt: startPagePt, currentViewPt: viewPt, sourceCanvas: sourceCanvas, commit: true)
            }
            canvas.onCrossPageSmartHighlightCancelled = { [weak self] in
                guard let self else { return }
                self.clearCrossPageSmartHighlightPreviews()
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
                if !canvas.hasActiveTouch {
                    canvases.removeValue(forKey: canvas.pageIndex)
                }
            }
        }

        var usesIndependentDocument = false
        var lastPageSession = UUID()

        func clearPageCache() {
            pageCache.removeAllObjects()
            canvases.removeAll()
            cachedPageOverflow.removeAll()
            lastOverflowSyncHash = nil
        }

        private struct CachedPageOverflowEntry {
            let revision: UInt64
            let size: CGSize
            let top: Bool
            let bottom: Bool
        }

        private var cachedPageOverflow: [Int: CachedPageOverflowEntry] = [:]
        private var lastOverflowSyncHash: Int?

        private func updateOverflowCacheForAddedStroke(page: Int, stroke: InkStroke, newRevision: UInt64) {
            guard let existing = cachedPageOverflow[page],
                  let pageSize = pdfView?.document?.page(at: page)?.bounds(for: .cropBox).size,
                  existing.size == pageSize else { return }
            let pad = max(2.0, stroke.baseWidth * 0.85)
            let r = InkGeometry.strokeBounds(stroke).insetBy(dx: -pad, dy: -pad)
            let newTop = existing.top || (r.minY < -0.1)
            let newBot = existing.bottom || (r.maxY > pageSize.height + 0.1)
            cachedPageOverflow[page] = CachedPageOverflowEntry(
                revision: newRevision,
                size: pageSize,
                top: newTop,
                bottom: newBot
            )
            // If this page still has no cross-page overflow at all, no neighbor slice could possibly change.
            if !existing.top && !existing.bottom && !newTop && !newBot {
                return
            }
            lastOverflowSyncHash = nil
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
                    canvas.paperStyle = viewModel.ink.effectivePaperStyle(for: index)
                    canvas.layers = viewModel.ink.layers
                    canvas.activeLayerID = viewModel.ink.activeLayer.id

                    // NEVER overwrite canvas.content while an active touch (e.g. squeeze-to-eraser or drawing) is in progress!
                    if !canvas.hasActiveTouch {
                        let rev = viewModel.pageRevision(for: index)
                        let willUpdateContent = (canvas.appliedContentRevision != rev)
                        let freshSel: LassoSelection? = {
                            guard let sel = viewModel.selection,
                                  sel.pageIndex == index,
                                  canvas.selection != sel,
                                  viewModel.shouldSuppressOverlaidCompanions(for: sel) else { return nil }
                            return sel
                        }()
                        var capturedFreshBackdrop = false
                        var didMutateContent = false
                        if willUpdateContent {
                            let nextContent = viewModel.ink.content(for: index)
                            didMutateContent = (canvas.content != nextContent)
                            if let freshSel, didMutateContent {
                                capturedFreshBackdrop = canvas.captureStaticBackdropIfReady(forFreshSelection: freshSel)
                            }
                            canvas.appliedContentRevision = rev
                            canvas.content = nextContent
                        }
                        if shouldScaleLasso, let scaleEvent, viewModel.selection?.pageIndex == index {
                            canvas.applyScaleToLasso(factor: scaleEvent.factor, center: scaleEvent.center)
                        }
                        if clearSelection || viewModel.selection == nil || viewModel.selection?.pageIndex != index {
                            canvas.clearSelection(notify: false)
                        } else if let sel = viewModel.selection, sel.pageIndex == index, canvas.selection != sel {
                            viewModel.selectionCanvas = canvas
                            canvas.adoptSelection(
                                sel,
                                preserveExcludedBackdrop: capturedFreshBackdrop,
                                presentFreshPreview: freshSel != nil && !sel.imageIDs.isEmpty,
                                skipInvalidate: didMutateContent
                            )
                        }
                    }

                    canvas.replayAudio = viewModel.replayAudio
                    canvas.syncTextEditor(viewModel)
                    canvas.searchHighlightRects = viewModel.searchHighlights[index] ?? []
                    canvas.isUserInteractionEnabled = true
                }
                syncCrossPageOverflow()
            }
        }

        /// Computes generalized N-page seamless overflow slices for images, shapes, text boxes, strokes, and tapes
        /// straddling ANY number of PDF page boundaries (2, 3, 4, ... N pages), including live erase synchronization.
        func syncCrossPageOverflow(useLiveEraseContent: Bool = false, immediateEraseRefresh: Bool = false) {
            guard let viewModel, let pdfView else { return }
            let isSeamlessVertical = pdfView.displayDirection != .horizontal
            guard isSeamlessVertical, let doc = pdfView.document else {
                for canvas in canvases.values {
                    canvas.bottomSeamBridgeHeight = 0
                    canvas.setCrossPageOverflow([])
                }
                return
            }
            let pageCount = doc.pageCount
            let pageGap = pdfView.pageBreakMargins.top + pdfView.pageBreakMargins.bottom
            var sigHasher = Hasher()
            sigHasher.combine(pageCount)
            sigHasher.combine(Int((pageGap * 100).rounded()))
            sigHasher.combine(isDraggingLassoSelection)
            sigHasher.combine(viewModel.selection?.pageIndex ?? -1)
            sigHasher.combine(viewModel.selection?.strokeIDs.count ?? 0)
            sigHasher.combine(viewModel.selection?.imageIDs.count ?? 0)
            sigHasher.combine(viewModel.selection?.textIDs.count ?? 0)
            sigHasher.combine(viewModel.selection?.tapeIDs.count ?? 0)
            sigHasher.combine(viewModel.showTextEditor)
            sigHasher.combine(viewModel.editingTextPage)
            sigHasher.combine(viewModel.editingText?.id)
            for idx in canvases.keys.sorted() {
                sigHasher.combine(idx)
            }
            for p in 0..<pageCount {
                let rev = viewModel.pageRevision(for: p)
                if let cached = cachedPageOverflow[p], cached.revision == rev, !cached.top && !cached.bottom {
                    // Page has no cross-page overflow; keep signature stable across ordinary interior strokes!
                    sigHasher.combine(0 as UInt64)
                } else {
                    sigHasher.combine(rev)
                }
            }
            let syncSignature = sigHasher.finalize()
            if !useLiveEraseContent && !immediateEraseRefresh && lastOverflowSyncHash == syncSignature {
                return
            }
            // Precompute cumulative vertical positions in document space so N-page offsets work even for unmounted middle pages.
            var pageSizes: [CGSize] = []
            var pageTops: [CGFloat] = []
            pageSizes.reserveCapacity(pageCount)
            pageTops.reserveCapacity(pageCount)
            var runningY: CGFloat = 0
            for p in 0..<pageCount {
                let sz = doc.page(at: p)?.bounds(for: .cropBox).size ?? .zero
                pageTops.append(runningY)
                pageSizes.append(sz)
                runningY += sz.height + pageGap
            }
            // Only inspect source pages that actually contain at least one overflowing element (O(overflowing pages)),
            // using per-page revision-keyed cache so heavy multi-thousand-stroke notes never rescan unchanged pages!
            struct OverflowSource {
                let pageIndex: Int
                let content: PageContent
                let size: CGSize
                let docTop: CGFloat
                let hasTopOverflow: Bool
                let hasBottomOverflow: Bool
            }
            var sources: [OverflowSource] = []
            for s in 0..<pageCount {
                let sSize = pageSizes[s]
                let pageRev = viewModel.pageRevision(for: s)
                if !useLiveEraseContent,
                   let cached = cachedPageOverflow[s],
                   cached.revision == pageRev,
                   cached.size == sSize {
                    if cached.top || cached.bottom {
                        let sContent = viewModel.ink.content(for: s)
                        sources.append(OverflowSource(
                            pageIndex: s,
                            content: sContent,
                            size: sSize,
                            docTop: pageTops[s],
                            hasTopOverflow: cached.top,
                            hasBottomOverflow: cached.bottom
                        ))
                    }
                    continue
                }
                let sContent: PageContent = {
                    if useLiveEraseContent, let sc = canvases[s] {
                        return sc.liveErasedContentSnapshot()
                    }
                    return viewModel.ink.content(for: s)
                }()
                if sContent.images.isEmpty && sContent.strokes.isEmpty && sContent.texts.isEmpty && sContent.tapes.isEmpty {
                    if !useLiveEraseContent {
                        cachedPageOverflow[s] = CachedPageOverflowEntry(revision: pageRev, size: sSize, top: false, bottom: false)
                    }
                    continue
                }
                var topOvf = false
                var botOvf = false
                for img in sContent.images where !(topOvf && botOvf) {
                    let r = StrokeRenderer.rotatedBounds(CGRect(x: img.x, y: img.y, width: img.width, height: img.height), img.rotation)
                    if r.minY < -0.1 { topOvf = true }
                    if r.maxY > sSize.height + 0.1 { botOvf = true }
                }
                for st in sContent.strokes where !(topOvf && botOvf) {
                    let pad = max(2.0, st.baseWidth * 0.85)
                    let r = InkGeometry.strokeBounds(st).insetBy(dx: -pad, dy: -pad)
                    if r.minY < -0.1 { topOvf = true }
                    if r.maxY > sSize.height + 0.1 { botOvf = true }
                }
                for t in sContent.texts where !(topOvf && botOvf) {
                    let r = StrokeRenderer.actualTextRect(t)
                    if r.minY < -0.1 { topOvf = true }
                    if r.maxY > sSize.height + 0.1 { botOvf = true }
                }
                for tp in sContent.tapes where tp.points.count > 1 && !(topOvf && botOvf) {
                    let pad = max(6.0, tp.width * 0.85)
                    let r = InkGeometry.bounds(of: tp.points.map(\.cgPoint)).insetBy(dx: -pad, dy: -pad)
                    if r.minY < -0.1 { topOvf = true }
                    if r.maxY > sSize.height + 0.1 { botOvf = true }
                }
                if !useLiveEraseContent {
                    cachedPageOverflow[s] = CachedPageOverflowEntry(revision: pageRev, size: sSize, top: topOvf, bottom: botOvf)
                }
                if topOvf || botOvf {
                    sources.append(OverflowSource(
                        pageIndex: s,
                        content: sContent,
                        size: sSize,
                        docTop: pageTops[s],
                        hasTopOverflow: topOvf,
                        hasBottomOverflow: botOvf
                    ))
                }
            }
            if !useLiveEraseContent {
                var finalHasher = Hasher()
                finalHasher.combine(pageCount)
                finalHasher.combine(Int((pageGap * 100).rounded()))
                finalHasher.combine(isDraggingLassoSelection)
                finalHasher.combine(viewModel.selection?.pageIndex ?? -1)
                finalHasher.combine(viewModel.selection?.strokeIDs.count ?? 0)
                finalHasher.combine(viewModel.selection?.imageIDs.count ?? 0)
                finalHasher.combine(viewModel.selection?.textIDs.count ?? 0)
                finalHasher.combine(viewModel.selection?.tapeIDs.count ?? 0)
                finalHasher.combine(viewModel.showTextEditor)
                finalHasher.combine(viewModel.editingTextPage)
                finalHasher.combine(viewModel.editingText?.id)
                for idx in canvases.keys.sorted() {
                    finalHasher.combine(idx)
                }
                for p in 0..<pageCount {
                    let rev = viewModel.pageRevision(for: p)
                    if let cached = cachedPageOverflow[p], cached.revision == rev, !cached.top && !cached.bottom {
                        finalHasher.combine(0 as UInt64)
                    } else {
                        finalHasher.combine(rev)
                    }
                }
                lastOverflowSyncHash = finalHasher.finalize()
            } else {
                lastOverflowSyncHash = nil
            }
            for (index, canvas) in canvases {
                canvas.bottomSeamBridgeHeight = (index < pageCount - 1) ? pageGap : 0
                guard index >= 0, index < pageCount else {
                    canvas.setCrossPageOverflow([])
                    continue
                }
                let curSize = pageSizes[index]
                let curDocTop = pageTops[index]
                let curIntersectRect = CGRect(x: -120, y: -max(pageGap, 4), width: curSize.width + 240, height: curSize.height + max(pageGap, 4) * 2)
                var slices: [InkCanvasView.CrossPageOverflowSlice] = []
                for src in sources where src.pageIndex != index {
                    if src.pageIndex < index && !src.hasBottomOverflow { continue }
                    if src.pageIndex > index && !src.hasTopOverflow { continue }
                    // Use exact live PDFView layout transform when both canvases are mounted so overflow aligns to 0.0px!
                    let offset: CGPoint = {
                        if let nCanvas = canvases[src.pageIndex],
                           nCanvas.window != nil, canvas.window != nil,
                           !nCanvas.bounds.isEmpty, !canvas.bounds.isEmpty {
                            let originInCurView = canvas.convert(CGPoint.zero, from: nCanvas)
                            let originInCurPage = canvas.pagePoint(from: originInCurView)
                            if originInCurPage.x.isFinite && originInCurPage.y.isFinite {
                                return originInCurPage
                            }
                        }
                        return CGPoint(
                            x: (curSize.width - src.size.width) * 0.5,
                            y: src.docTop - curDocTop
                        )
                    }()
                    // Only hide the dragged object from neighbor overflow while `dragLayer` / shape vertex editor is active!
                    let activeDragSel: LassoSelection? = {
                        guard let sel = viewModel.selection, sel.pageIndex == src.pageIndex,
                              canvases[src.pageIndex]?.isActivelyDraggingSelection == true else { return nil }
                        return sel
                    }()
                    let exclImg = activeDragSel?.imageIDs ?? []
                    let exclStr = activeDragSel?.strokeIDs ?? []
                    let exclTxt = activeDragSel?.textIDs ?? []
                    let exclTape = activeDragSel?.tapeIDs ?? []
                    let editingTextID: UUID? = (viewModel.showTextEditor && viewModel.editingTextPage == src.pageIndex)
                        ? viewModel.editingText?.id : nil
                    let overflowImages = src.content.images.filter { img in
                        guard !exclImg.contains(img.id) else { return false }
                        let r = StrokeRenderer.rotatedBounds(CGRect(x: img.x, y: img.y, width: img.width, height: img.height), img.rotation)
                        return r.offsetBy(dx: offset.x, dy: offset.y).intersects(curIntersectRect)
                    }
                    // Include ALL crossing strokes (pen, pencil, highlighter, shapes!) across ANY number of pages!
                    let overflowStrokes = src.content.strokes.filter { s in
                        guard !exclStr.contains(s.id) else { return false }
                        let pad = max(2.0, s.baseWidth * 0.85)
                        let r = InkGeometry.strokeBounds(s).insetBy(dx: -pad, dy: -pad)
                        return r.offsetBy(dx: offset.x, dy: offset.y).intersects(curIntersectRect)
                    }
                    let overflowTexts = src.content.texts.filter { t in
                        guard !exclTxt.contains(t.id), t.id != editingTextID else { return false }
                        let r = StrokeRenderer.actualTextRect(t)
                        return r.offsetBy(dx: offset.x, dy: offset.y).intersects(curIntersectRect)
                    }
                    // Include ALL crossing tapes across ANY number of pages!
                    let overflowTapes = src.content.tapes.filter { t in
                        guard !exclTape.contains(t.id), t.points.count > 1 else { return false }
                        let pad = max(6.0, t.width * 0.85)
                        let r = InkGeometry.bounds(of: t.points.map(\.cgPoint)).insetBy(dx: -pad, dy: -pad)
                        return r.offsetBy(dx: offset.x, dy: offset.y).intersects(curIntersectRect)
                    }
                    if !overflowImages.isEmpty || !overflowStrokes.isEmpty || !overflowTexts.isEmpty || !overflowTapes.isEmpty {
                        slices.append(InkCanvasView.CrossPageOverflowSlice(
                            sourcePage: src.pageIndex,
                            offset: offset,
                            images: overflowImages,
                            strokes: overflowStrokes,
                            texts: overflowTexts,
                            tapes: overflowTapes
                        ))
                    }
                }
                if !immediateEraseRefresh && canvas.crossPageOverflow != slices {
                    let summary = slices.map { "src=p\($0.sourcePage) off=(\(Int($0.offset.x)),\(Int($0.offset.y))) img=\($0.images.count) str=\($0.strokes.count) txt=\($0.texts.count) tape=\($0.tapes.count)" }.joined(separator: ";")
                    InkDiagnostics.shared.record("overflow_sync p\(index) gap=\(String(format: "%.1f", pageGap)) [\(summary)]")
                }
                canvas.setCrossPageOverflow(slices, immediateEraseRefresh: immediateEraseRefresh)
            }
        }

        private func clearCrossPageSmartHighlightPreviews() {
            for p in activeSmartHighlightPages {
                canvases[p]?.setExternalSmartHighlightPreview(rects: [], colorHex: "#FFD60A", opacity: 0.4)
            }
            activeSmartHighlightPages.removeAll()
            lastSmartHighlightPreviewByPage.removeAll()
            lastSmartHighlightSegmentCount = 0
            lastSmartHighlightCharCount = 0
        }

        private func updateCrossPageSmartHighlight(sourcePage: Int, startPagePt: CGPoint, currentViewPt: CGPoint, sourceCanvas: InkCanvasView, commit: Bool) {
            guard let pdfView, let doc = pdfView.document, let viewModel else {
                clearCrossPageSmartHighlightPreviews()
                return
            }
            let ptInPDF = sourceCanvas.convert(currentViewPt, to: pdfView)
            var targetPage = sourcePage
            var targetPagePt = sourceCanvas.pagePoint(from: currentViewPt)
            if let hitPage = pdfView.page(for: ptInPDF, nearest: true) {
                let hitIdx = doc.index(for: hitPage)
                if hitIdx != NSNotFound, hitIdx >= 0, hitIdx < doc.pageCount {
                    targetPage = hitIdx
                    if let targetCanvas = canvases[hitIdx] {
                        targetPagePt = targetCanvas.pagePoint(from: sourceCanvas.convert(currentViewPt, to: targetCanvas))
                    } else {
                        let pdfPt = pdfView.convert(ptInPDF, to: hitPage)
                        let crop = hitPage.bounds(for: .cropBox)
                        targetPagePt = CGPoint(x: pdfPt.x - crop.minX, y: crop.height - (pdfPt.y - crop.minY))
                    }
                }
            }
            let lo = min(sourcePage, targetPage)
            let hi = max(sourcePage, targetPage)
            let forward = targetPage >= sourcePage
            let colorHex = viewModel.settings.colorHex(for: .highlighter)
            let opacity = viewModel.settings.highlighterOpacity
            var newPreviewPages = Set<Int>()
            var resolvedByPage: [Int: (rects: [CGRect], text: String)] = [:]
            var failedTargetLookup = false
            for p in lo...hi {
                guard let pageCanvas = canvases[p] else { continue }
                let sPt: CGPoint?
                let ePt: CGPoint?
                if lo == hi {
                    sPt = startPagePt
                    ePt = targetPagePt
                } else if p == sourcePage {
                    sPt = forward ? startPagePt : nil
                    ePt = forward ? nil : startPagePt
                } else if p == targetPage {
                    sPt = forward ? nil : targetPagePt
                    ePt = forward ? targetPagePt : nil
                } else {
                    sPt = nil
                    ePt = nil
                }
                if let res = pageCanvas.pdfCharacterRange(from: sPt, to: ePt), !res.rects.isEmpty {
                    resolvedByPage[p] = (res.rects, res.text)
                } else if p == targetPage {
                    // Pointer is currently hovering over blank whitespace between lines:
                    // preserve the previous valid highlight preview instead of flashing or clearing!
                    failedTargetLookup = true
                }
            }
            if failedTargetLookup && !lastSmartHighlightPreviewByPage.isEmpty {
                resolvedByPage = lastSmartHighlightPreviewByPage
            }

            if commit {
                let entriesToCommit: [(Int, PDFMarkupKind, [CGRect], String)] = resolvedByPage.keys.sorted().compactMap { p in
                    guard let entry = resolvedByPage[p], !entry.rects.isEmpty else { return nil }
                    return (p, .highlight, entry.rects, entry.text)
                }
                let committedPages = Set(entriesToCommit.map { $0.0 })
                // Keep final preview on committed pages until their async staticInkLayer swap finishes atomically (zero flicker!).
                for (p, _, rects, _) in entriesToCommit {
                    canvases[p]?.setExternalSmartHighlightPreview(rects: rects, colorHex: colorHex, opacity: opacity)
                    canvases[p]?.deferSmartHighlightPreviewClearUntilStaticRender()
                }
                for old in activeSmartHighlightPages where !committedPages.contains(old) {
                    canvases[old]?.setExternalSmartHighlightPreview(rects: [], colorHex: colorHex, opacity: opacity)
                }
                activeSmartHighlightPages.removeAll()
                lastSmartHighlightPreviewByPage.removeAll()
                lastSmartHighlightSegmentCount = 0
                lastSmartHighlightCharCount = 0
                if !entriesToCommit.isEmpty {
                    viewModel.addPDFMarkupsAcrossPages(entriesToCommit)
                }
            } else if !resolvedByPage.isEmpty {
                lastSmartHighlightPreviewByPage = resolvedByPage
                var totalSegments = 0
                var totalChars = 0
                for (p, entry) in resolvedByPage {
                    newPreviewPages.insert(p)
                    totalSegments += entry.rects.count
                    totalChars += entry.text.count
                    canvases[p]?.setExternalSmartHighlightPreview(rects: entry.rects, colorHex: colorHex, opacity: opacity)
                }
                for old in activeSmartHighlightPages where !newPreviewPages.contains(old) {
                    canvases[old]?.setExternalSmartHighlightPreview(rects: [], colorHex: colorHex, opacity: opacity)
                }
                activeSmartHighlightPages = newPreviewPages
                if totalSegments > lastSmartHighlightSegmentCount {
                    sourceCanvas.smartHighlightStepHaptic(strong: true)
                } else if totalChars > lastSmartHighlightCharCount {
                    sourceCanvas.smartHighlightStepHaptic(strong: false)
                }
                lastSmartHighlightSegmentCount = totalSegments
                lastSmartHighlightCharCount = totalChars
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
        private var lastAppliedLayout: (Bool, Bool)?
        private var externalErasedPages = Set<Int>()
        private var visitedCrossErasePages = Set<Int>()
        private var activeSmartHighlightPages = Set<Int>()
        private var lastSmartHighlightPreviewByPage: [Int: (rects: [CGRect], text: String)] = [:]
        private var lastSmartHighlightSegmentCount = 0
        private var lastSmartHighlightCharCount = 0
        private let pullHint = UILabel()
        private let ring = CAShapeLayer()
        private var armedEdge = 0
        private var pullAnchorTranslation: CGFloat?

        func applyDisplayLayout(to pdfView: PDFView, singlePage: Bool, narrowMargins: Bool) {
            let modeChanged = lastAppliedLayout.map { $0.0 != singlePage } ?? true
            let marginChanged = lastAppliedLayout.map { $0.1 != narrowMargins } ?? false
            if let last = lastAppliedLayout, last.0 == singlePage && last.1 == narrowMargins { return }
            let preservedPage = pdfView.currentPage
            lastAppliedLayout = (singlePage, narrowMargins)
            if singlePage {
                // Single-page mode (Notability-style): horizontal one-page-at-a-time swipe paging.
                pdfView.displayDirection = .horizontal
                pdfView.displayMode = .singlePage
                if !pdfView.isUsingPageViewController {
                    pdfView.usePageViewController(true, withViewOptions: [
                        UIPageViewController.OptionsKey.interPageSpacing: narrowMargins ? 10 : 20
                    ])
                }
                pdfView.pageShadowsEnabled = true
                pdfView.pageBreakMargins = UIEdgeInsets(top: narrowMargins ? 6 : 14,
                                                        left: narrowMargins ? 2 : 18,
                                                        bottom: narrowMargins ? 6 : 14,
                                                        right: narrowMargins ? 2 : 18)
            } else {
                // Seamless vertical continuous scroll with ZERO dead inter-page gap (`top: 0, bottom: 0`)
                // and a subtle 2.0pt under-ink seam hairline drawn at zPosition = -10 strictly beneath all ink/tapes/media!
                if pdfView.isUsingPageViewController {
                    pdfView.usePageViewController(false, withViewOptions: nil)
                }
                pdfView.displayMode = .singlePageContinuous
                pdfView.displayDirection = .vertical
                pdfView.pageShadowsEnabled = false
                pdfView.pageBreakMargins = UIEdgeInsets(top: 0,
                                                        left: narrowMargins ? 0 : 28,
                                                        bottom: 0,
                                                        right: narrowMargins ? 0 : 28)
            }
            for (idx, canvas) in canvases {
                canvas.showTopSeamHairline = (!singlePage && idx > 0)
            }
            if let scroll = Self.findScrollView(in: pdfView) {
                scroll.alwaysBounceHorizontal = singlePage
                scroll.alwaysBounceVertical = !singlePage
                scroll.isDirectionalLockEnabled = false
                if !pdfView.isUsingPageViewController {
                    scroll.isPagingEnabled = false
                }
            }
            pdfView.layoutDocumentView()
            Self.disableDirectionalLockRecursively(in: pdfView)
            if let preservedPage, modeChanged {
                pdfView.go(to: preservedPage)
            }
            if modeChanged {
                configureGestures(pdfView, force: true)
            }
            syncCrossPageOverflow()
            if marginChanged || modeChanged {
                for canvas in canvases.values { canvas.refresh() }
            }
        }

        private func trackPull(_ pan: UIPanGestureRecognizer) {
            guard let scroll = configuredScroll, let model = viewModel, let pdfView,
                  !scroll.isZooming, pan.numberOfTouches <= 1,
                  UserDefaults.standard.object(forKey: "pullExtendPages") as? Bool ?? true else {
                armedEdge = 0
                pullAnchorTranslation = nil
                pullHint.removeFromSuperview()
                return
            }
            if pan.state == .ended || pan.state == .cancelled || pan.state == .failed {
                let edge = armedEdge
                armedEdge = 0
                pullAnchorTranslation = nil
                pullHint.removeFromSuperview()
                if pan.state == .ended && edge != 0 {
                    model.insertBlankPage(after: edge < 0 ? -1 : model.pageCount - 1)
                }
                return
            }
            let isHorizontal = pdfView.displayDirection == .horizontal
            let minEdge: CGFloat
            let maxEdge: CGFloat
            let offset: CGFloat
            let axisSpan: CGFloat
            let trans: CGFloat
            if isHorizontal {
                minEdge = -scroll.adjustedContentInset.left
                maxEdge = max(minEdge, scroll.contentSize.width - scroll.bounds.width + scroll.adjustedContentInset.right)
                offset = scroll.contentOffset.x
                axisSpan = max(120, scroll.bounds.width)
                trans = pan.translation(in: pdfView).x
            } else {
                minEdge = -scroll.adjustedContentInset.top
                maxEdge = max(minEdge, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                offset = scroll.contentOffset.y
                axisSpan = max(120, scroll.bounds.height)
                trans = pan.translation(in: pdfView).y
            }
            let overshoot = max(minEdge - offset, offset - maxEdge)
            guard overshoot > 8 else {
                armedEdge = 0
                pullAnchorTranslation = nil
                pullHint.removeFromSuperview()
                return
            }
            if pullAnchorTranslation == nil { pullAnchorTranslation = trans }
            // Measure true finger pull distance past the edge so 60% threshold is accurately reachable
            // despite UIScrollView's ~0.55x rubber-band damping asymptote!
            let fingerPull = max(overshoot, abs(trans - (pullAnchorTranslation ?? trans)))
            let threshold = axisSpan * 0.60
            let first = offset < minEdge
            let next = fingerPull >= threshold ? (first ? -1 : 1) : 0
            if next != 0 && armedEdge == 0 { UISelectionFeedbackGenerator().selectionChanged() }
            armedEdge = next
            if pullHint.superview == nil {
                pdfView.addSubview(pullHint)
                pullHint.isUserInteractionEnabled = false
                pullHint.font = .preferredFont(forTextStyle: .footnote)
                pullHint.textAlignment = .center
                pullHint.backgroundColor = .secondarySystemBackground
                pullHint.layer.cornerRadius = 18
                pullHint.clipsToBounds = true
                ring.path = UIBezierPath(arcCenter: CGPoint(x: 19, y: 18), radius: 10, startAngle: -CGFloat.pi / 2, endAngle: 1.5 * CGFloat.pi, clockwise: true).cgPath
                ring.fillColor = nil
                ring.lineWidth = 2
                ring.strokeColor = pdfView.tintColor.cgColor
                pullHint.layer.addSublayer(ring)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ring.strokeEnd = min(1, fingerPull / max(1, threshold))
            CATransaction.commit()
            if let page = pdfView.document?.page(at: first ? 0 : model.pageCount - 1) {
                let pageFrame = pdfView.convert(page.bounds(for: pdfView.displayBox), from: page)
                let visible = pageFrame.intersection(pdfView.bounds)
                let center = visible.isNull ? CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY)
                    : CGPoint(x: visible.midX, y: visible.midY)
                if isHorizontal {
                    pullHint.frame = CGRect(x: first ? pageFrame.minX - 204 : pageFrame.maxX + 12,
                                            y: center.y - 18, width: 192, height: 36)
                } else {
                    pullHint.frame = CGRect(x: center.x - 96, y: first ? pageFrame.minY - 54 : pageFrame.maxY + 18,
                                            width: 192, height: 36)
                }
            }
            let pct = Int(min(100, round(fingerPull / max(1, threshold) * 100)))
            let actionPrefix = next == 0
                ? L10nFormat("滑动添加 (%d%%)", pct)
                : L10n("松开")
            let pageDirection = L10n(first ? "上一页" : "下一页")
            pullHint.text = "    \(actionPrefix) \(pageDirection)"
        }

        @objc private func updateGlide(_ pan: UIPanGestureRecognizer) {
            trackPull(pan)
            guard let scroll = configuredScroll, pan.state == .changed || pan.state == .began else { return }
            if pan.state == .began {
                if scroll.isDirectionalLockEnabled {
                    scroll.isDirectionalLockEnabled = false
                }
                if let pdfView {
                    Self.disableDirectionalLockRecursively(in: pdfView)
                }
            }
            let velocity = pan.velocity(in: scroll)
            let drag = InkCanvasView.scrollDrag(hypot(velocity.x,velocity.y))
            scroll.decelerationRate = UIScrollView.DecelerationRate(rawValue: exp(-drag/1000))
        }

        /// PDFKit's internal `PDFScrollView` (and UIPageViewController inner scroll views) defaults to
        /// `isDirectionalLockEnabled = true` and can re-enable it across layout/zoom passes, causing zoomed
        /// panning to lock strictly to horizontal or vertical movement. Always keep free 2D panning enabled.
        static func disableDirectionalLockRecursively(in view: UIView) {
            if let sv = view as? UIScrollView, !(sv is UITextView) {
                if sv.isDirectionalLockEnabled {
                    sv.isDirectionalLockEnabled = false
                }
            }
            for sub in view.subviews where !(sub is InkCanvasView) && !(sub is UITextView) {
                disableDirectionalLockRecursively(in: sub)
            }
        }

        private func resolvedScrollPageIndex(scrollView: UIScrollView, pdfView: PDFView, document: PDFDocument) -> Int? {
            let total = document.pageCount
            guard total > 0 else { return nil }
            if pdfView.displayDirection != .horizontal, total > 1 {
                let minY = -scrollView.adjustedContentInset.top
                let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
                let scrollableSpan = maxY - minY
                if scrollableSpan > 24 {
                    if scrollView.contentOffset.y >= maxY - 12 {
                        return total - 1
                    }
                    if scrollView.contentOffset.y <= minY + 12 {
                        return 0
                    }
                }
                // Pick the page intersecting the vertical center of the viewport for smooth continuous tracking.
                let centerPt = CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY)
                if let centerPage = pdfView.page(for: centerPt, nearest: true) {
                    let idx = document.index(for: centerPage)
                    if idx != NSNotFound, idx >= 0, idx < total {
                        return idx
                    }
                }
            }
            if let page = pdfView.currentPage {
                let idx = document.index(for: page)
                if idx != NSNotFound, idx >= 0, idx < total {
                    return idx
                }
            }
            return nil
        }

        private func syncCurrentPageFromScroll(_ scrollView: UIScrollView) {
            guard let pdfView, let document = pdfView.document, let viewModel else { return }
            guard let idx = resolvedScrollPageIndex(scrollView: scrollView, pdfView: pdfView, document: document),
                  idx != viewModel.currentPage else { return }
            viewModel.pageChanged(to: idx)
            preloadAdjacentPages(around: idx)
        }

        private var viewportObservation: NSKeyValueObservation?
        fileprivate weak var configuredScroll: UIScrollView?
        func configureGestures(_ pdfView: PDFView, force: Bool = false) {
            guard let viewModel else { return }
            let settings = viewModel.settings
            let directOnly = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            let drawingMode = settings.selectedTool != .hand
            let palmBlocking = drawingMode && settings.palmRejection && InkCanvasView.isPencilRecentlyActive

            let scroll = Self.findScrollView(in: pdfView)
            let state = [drawingMode, settings.fingerDrawing, settings.palmRejection, palmBlocking, UserDefaults.standard.bool(forKey:"noPinch")]
            guard force || scroll !== configuredScroll || state != gestureState else { return }
            let gestureModeChanged = gestureState.first != drawingMode || configuredScroll !== scroll || gestureState.dropFirst(2).first != settings.palmRejection
            if configuredScroll !== scroll {
                let isHorizontal = pdfView.displayDirection == .horizontal
                scroll?.alwaysBounceVertical = !isHorizontal
                scroll?.alwaysBounceHorizontal = isHorizontal
                scroll?.isDirectionalLockEnabled = false
                configuredScroll?.panGestureRecognizer.removeTarget(self,action: #selector(updateGlide(_:)))
                scroll?.panGestureRecognizer.addTarget(self,action: #selector(updateGlide(_:)))
                if let guardRec = selectionDragGuard, let scroll {
                    scroll.panGestureRecognizer.require(toFail: guardRec)
                }
                if let edgePan = shortcuts.edgePanRecognizer, let scroll {
                    scroll.panGestureRecognizer.require(toFail: edgePan)
                }
                viewportObservation = scroll?.observe(\.bounds, options: [.new]) { [weak self] scrollView, _ in
                    guard let self else { return }
                    if scrollView.isDirectionalLockEnabled {
                        scrollView.isDirectionalLockEnabled = false
                    }
                    let isScrolling = scrollView.isDragging || scrollView.isDecelerating
                    if isScrolling {
                        self.viewModel?.noteDidScroll(isActivelyScrolling: true)
                        self.syncCurrentPageFromScroll(scrollView)
                    }
                    let isGesturing = isScrolling || scrollView.isZooming
                    if isGesturing {
                        if self.viewModel?.isSelectionToolbarVisible == true {
                            self.viewModel?.isSelectionToolbarVisible = false
                        }
                        if self.viewModel?.activePDFTextSelection != nil || self.viewModel?.selectedPDFMarkup != nil {
                            self.viewModel?.clearPDFTextOverlays()
                        }
                        if let screen = scrollView.window?.screen {
                            InkDiagnostics.shared.viewportChanged(screen: screen, board: false,
                                                                 zoom: self.pdfView?.scaleFactor ?? 1)
                        }
                        // Gesture Redraw Lock: ZERO main-thread backing-store rebuilds during scroll/pinch!
                        for canvas in self.canvases.values where canvas.window != nil {
                            canvas.syncViewportChromeDuringGesture()
                        }
                        self.scheduleViewportSettle(delay: 0.14)
                        return
                    }
                    self.scheduleViewportSettle(delay: 0.08)
                }
            }
            configuredScroll = scroll
            gestureState = state
            if let scrollView = scroll {
                scrollView.isDirectionalLockEnabled = false
                scrollView.delaysContentTouches = false
                scrollView.canCancelContentTouches = !(drawingMode && settings.fingerDrawing)
                if (drawingMode && settings.fingerDrawing) || palmBlocking {
                    scrollView.panGestureRecognizer.isEnabled = false
                } else {
                    scrollView.panGestureRecognizer.isEnabled = true
                    scrollView.panGestureRecognizer.allowedTouchTypes = drawingMode ? directOnly : directOnly + [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
                }
                if let pinch = scrollView.pinchGestureRecognizer {
                    pinch.allowedTouchTypes = directOnly
                    pinch.isEnabled = !palmBlocking && !UserDefaults.standard.bool(forKey:"noPinch")
                }
            }

            if !force && !settings.fingerDrawing && !gestureModeChanged { return }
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
                    // Eliminate ~350ms touchesEnded delay from PDFView's internal tap/selection recognizers
                    // so finger image/shape drops commit immediately on finger lift instead of snapping back!
                    if !(recognizer is UIPanGestureRecognizer) && !(recognizer is UIPinchGestureRecognizer) {
                        recognizer.delaysTouchesEnded = false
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
