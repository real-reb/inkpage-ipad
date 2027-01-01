import SwiftUI
import UIKit

/// Unbounded 2D infinite whiteboard canvas (`-∞ ... +∞` in all directions).
/// Finger pan & pinch navigate the infinite space (respecting palm rejection),
/// Apple Pencil writes at full Retina viewport clarity at any zoom (15%...800%),
/// and search hits smoothly pan/zoom directly to the matched world region.
struct WhiteboardCanvasView: UIViewRepresentable {
    @Environment(\.colorScheme) var paperScheme
    @AppStorage("nightPaper") var nightEnabled = true
    @AppStorage(NightPaper.grayKey) var nightPaperGray = NightPaper.defaultGray
    var night: Bool { nightEnabled && paperScheme == .dark }
    @ObservedObject var viewModel: EditorViewModel
    var isActive = true
    var isSecondaryPane = false
    var centerBottomInset: CGFloat = 24
    var centerTrailingInset: CGFloat = 20
    var onActivate: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel, isSecondaryPane: isSecondaryPane, onActivate: onActivate)
    }

    static func dismantleUIView(_ canvas: InkCanvasView, coordinator: Coordinator) {
        coordinator.saveCamera(canvas)
    }

    func makeUIView(context: Context) -> InkCanvasView {
        let canvas = InkCanvasView()
        canvas.isInfiniteWhiteboard = true
        canvas.applyPaper(night)
        canvas.pageIndex = 0
        canvas.whiteboardZoom = 1.0
        context.coordinator.canvas = canvas
        var style: UIButton.Configuration
        if #available(iOS 26.0, *) { style = .glass() } else { style = .gray() }
        style.image = UIImage(systemName:"scope")
        style.cornerStyle = .capsule
        let center = UIButton(configuration:style)
        center.accessibilityLabel = L10n("回到白板中心")
        center.isHidden = true
        center.translatesAutoresizingMaskIntoConstraints = false
        center.addTarget(context.coordinator,action:#selector(Coordinator.recenter),for:.touchUpInside)
        canvas.addSubview(center)
        canvas.centerButton = center
        let bottomC = center.bottomAnchor.constraint(equalTo: canvas.safeAreaLayoutGuide.bottomAnchor, constant: -max(24, centerBottomInset))
        let trailingC = center.trailingAnchor.constraint(equalTo: canvas.safeAreaLayoutGuide.trailingAnchor, constant: -max(20, centerTrailingInset))
        context.coordinator.centerBottomConstraint = bottomC
        context.coordinator.centerTrailingConstraint = trailingC
        NSLayoutConstraint.activate([
            center.widthAnchor.constraint(equalToConstant:48),
            center.heightAnchor.constraint(equalToConstant:48),
            trailingC,
            bottomC
        ])
        context.coordinator.attachGestures(to: canvas)
        context.coordinator.bindCallbacks(to: canvas)
        return canvas
    }

    func updateUIView(_ canvas: InkCanvasView, context: Context) {
        canvas.applyPaper(night)
        context.coordinator.viewModel = viewModel
        context.coordinator.onActivate = onActivate
        let targetBottom = -max(24, centerBottomInset)
        let targetTrailing = -max(20, centerTrailingInset)
        if let bc = context.coordinator.centerBottomConstraint,
           let tc = context.coordinator.centerTrailingConstraint,
           (abs(bc.constant - targetBottom) > 0.5 || abs(tc.constant - targetTrailing) > 0.5) {
            bc.constant = targetBottom
            tc.constant = targetTrailing
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                canvas.layoutIfNeeded()
            }
        }
        context.coordinator.initializeCameraIfNeeded(canvas)
        context.coordinator.updateGestureStates()

        canvas.paperStyle = viewModel.ink.effectivePaperStyle(for: 0)
        canvas.layers = viewModel.ink.layers
        canvas.activeLayerID = viewModel.ink.activeLayer.id

        let clearSelection = viewModel.selectionClearToken != context.coordinator.lastSelectionClearToken
        context.coordinator.lastSelectionClearToken = viewModel.selectionClearToken

        let scaleEvent = viewModel.selectionScaleEvent
        let shouldScaleLasso = scaleEvent != nil && scaleEvent!.token != context.coordinator.lastSelectionScaleToken
        if let scaleEvent { context.coordinator.lastSelectionScaleToken = scaleEvent.token }

        if !canvas.hasActiveTouch {
            let rev = viewModel.pageRevision(for: 0)
            if canvas.appliedContentRevision != rev {
                canvas.appliedContentRevision = rev
                canvas.content = viewModel.ink.content(for: 0)
            }
            if shouldScaleLasso, let scaleEvent {
                canvas.applyScaleToLasso(factor: scaleEvent.factor, center: scaleEvent.center)
            }
            if clearSelection || viewModel.selection == nil {
                canvas.clearSelection(notify: false)
            } else if let sel = viewModel.selection, sel.pageIndex == 0, canvas.selection != sel {
                viewModel.selectionCanvas = canvas
                canvas.adoptSelection(sel)
            }
        }

        canvas.replayAudio = viewModel.replayAudio
        canvas.syncTextEditor(viewModel)
        canvas.searchHighlightRects = viewModel.searchHighlights[0] ?? []

        if viewModel.zoomResetToken != context.coordinator.lastZoomResetToken {
            context.coordinator.lastZoomResetToken = viewModel.zoomResetToken
            if isActive { context.coordinator.resetZoom(canvas) }
        }

        if isActive, let focusRect = viewModel.requestedFocusRect {
            context.coordinator.focus(on: focusRect, in: canvas)
            DispatchQueue.main.async {
                viewModel.requestedFocusRect = nil
                viewModel.requestedFocusPage = nil
                viewModel.requestedPage = nil
            }
        }

    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
        let noteID: UUID
        let isSecondaryPane: Bool
        let shortcuts = CanvasShortcuts()
        weak var viewModel: EditorViewModel?
        var onActivate: (() -> Void)?
        weak var canvas: InkCanvasView?
        var centerBottomConstraint: NSLayoutConstraint?
        var centerTrailingConstraint: NSLayoutConstraint?
        private var resignObserver: NSObjectProtocol?

        private var viewportStorageKey: String {
            isSecondaryPane ? "board.split." + noteID.uuidString : "board." + noteID.uuidString
        }

        private var panGesture: UIPanGestureRecognizer?
        private var pinchGesture: UIPinchGestureRecognizer?
        private var didInitializeCamera = false
        private var coast: CADisplayLink?
        private var speed = CGPoint.zero
        private var lastTick = 0.0
        private var drag: CGFloat = 10

        private func stopGlide() {
            coast?.invalidate()
            coast = nil
            if let canvas {
                canvas.isNavigatingWhiteboard = false
                viewModel?.whiteboardViewportRect = canvas.visibleWorldRect
                saveCamera(canvas)
            } else {
                viewModel?.whiteboardViewportRect = .zero
            }
        }

        private func glide(_ velocity: CGPoint) {
            coast?.invalidate()
            let magnitude = hypot(velocity.x,velocity.y)
            guard magnitude > 35, let canvas else { stopGlide(); return }
            let limit = min(1,6000/magnitude)
            speed = CGPoint(x: velocity.x*limit,y: velocity.y*limit)
            drag = InkCanvasView.scrollDrag(magnitude)
            // Sentinel 0 so the very first CADisplayLink tick uses one true frame interval
            // instead of `link.timestamp - CACurrentMediaTime()` (which can be <= 0 and stall frame 1).
            lastTick = 0
            let link = CADisplayLink(target: self, selector: #selector(advanceGlide(_:)))
            let hz = Float(canvas.window?.screen.maximumFramesPerSecond ?? 60)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
            coast = link
            link.add(to: .main,forMode: .common)
        }

        @objc private func advanceGlide(_ link: CADisplayLink) {
            guard link === coast else { return }
            guard let canvas, canvas.window != nil, !canvas.hasActiveTouch,
                  hypot(speed.x,speed.y) > 12 else { stopGlide(); return }
            let rawDT = (lastTick > 0)
                ? (link.timestamp - lastTick)
                : max(1.0 / 120.0, link.targetTimestamp - link.timestamp)
            let dt = CGFloat(min(0.05, max(0.001, rawDT)))
            lastTick = link.timestamp
            let decay = exp(-drag*dt)
            let step = (1-decay)/drag
            // Render directly inside this VSync tick (no second CADisplayLink hop that halves FPS).
            canvas.stepWhiteboardGlide(to: CGPoint(x: canvas.cameraOffset.x + speed.x*step,
                                                   y: canvas.cameraOffset.y + speed.y*step))
            speed = CGPoint(x: speed.x*decay,y: speed.y*decay)
        }
        // A pan recognized in the same touch sequence can end after the pinch.
        // Ignore its remaining centroid shifts and release velocity until a fresh pan.
        private var consumedPan = false
        private var pinchStartZoom: CGFloat = 1.0
        private var pinchWorldAnchor = CGPoint.zero
        private var palmGuardWorkItem: DispatchWorkItem?
        private var isDraggingLassoSelection = false
        var lastSelectionClearToken = 0
        var lastSelectionScaleToken = 0
        var lastZoomResetToken = 0

        init(viewModel: EditorViewModel, isSecondaryPane: Bool, onActivate: (() -> Void)?) {
            noteID = viewModel.item.id
            self.isSecondaryPane = isSecondaryPane
            self.viewModel = viewModel
            self.onActivate = onActivate
            super.init()
            resignObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self, let canvas = self.canvas else { return }
                self.saveCamera(canvas)
            }
        }

        deinit {
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
            }
        }

        func saveCamera(_ canvas: InkCanvasView) {
            guard didInitializeCamera else { return }
            let rect = canvas.visibleWorldRect
            UserDefaults.standard.set([Double(rect.midX), Double(rect.midY), Double(canvas.whiteboardZoom)],
                                      forKey: viewportStorageKey)
        }

        func initializeCameraIfNeeded(_ canvas: InkCanvasView) {
            guard !didInitializeCamera, canvas.bounds.width > 10, canvas.bounds.height > 10 else { return }
            didInitializeCamera = true
            let primaryFallback = "board." + noteID.uuidString
            let saved = (UserDefaults.standard.array(forKey: viewportStorageKey) as? [Double])
                ?? (isSecondaryPane ? UserDefaults.standard.array(forKey: primaryFallback) as? [Double] : nil)
            if let a = saved, a.count == 3 {
                canvas.whiteboardZoom = CGFloat(a[2])
                canvas.cameraOffset = CGPoint(x:canvas.bounds.midX-CGFloat(a[0]*a[2]),y:canvas.bounds.midY-CGFloat(a[1]*a[2]))
                viewModel?.whiteboardViewportRect = canvas.visibleWorldRect
                return
            }
            // Center world origin (0, 0) nicely in the upper-left/center workspace,
            // or center on existing content if this whiteboard already has notes.
            let content = viewModel?.ink.content(for: 0) ?? PageContent()
            if let existingBounds = Self.contentBounds(of: content), !existingBounds.isNull {
                canvas.cameraOffset = CGPoint(
                    x: canvas.bounds.width / 2 - existingBounds.midX,
                    y: canvas.bounds.height / 2 - existingBounds.midY
                )
            } else {
                canvas.cameraOffset = CGPoint(x: canvas.bounds.width * 0.5,
                                              y: canvas.bounds.height * 0.5)
            }
            viewModel?.whiteboardViewportRect = canvas.visibleWorldRect
        }

        static func contentBounds(of content: PageContent) -> CGRect? {
            var rect = CGRect.null
            for s in content.strokes {
                rect = rect.union(InkGeometry.strokeBounds(s))
            }
            for t in content.texts {
                rect = rect.union(StrokeRenderer.actualTextRect(t))
            }
            for img in content.images {
                rect = rect.union(CGRect(x: img.x, y: img.y, width: img.width, height: img.height))
            }
            for tape in content.tapes {
                rect = rect.union(InkGeometry.bounds(of: tape.points.map(\.cgPoint)))
            }
            return rect.isNull ? nil : rect
        }

        func attachGestures(to canvas: InkCanvasView) {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 2
            pan.delegate = self
            canvas.addGestureRecognizer(pan)
            self.panGesture = pan

            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            pinch.delegate = self
            canvas.addGestureRecognizer(pinch)
            self.pinchGesture = pinch

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleActivateTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            tap.delegate = self
            canvas.addGestureRecognizer(tap)

            let twoFingerUndo = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerUndo))
            twoFingerUndo.numberOfTouchesRequired = 2
            twoFingerUndo.cancelsTouchesInView = false
            twoFingerUndo.delaysTouchesBegan = false
            twoFingerUndo.delaysTouchesEnded = false
            twoFingerUndo.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            twoFingerUndo.delegate = self
            canvas.addGestureRecognizer(twoFingerUndo)

            let threeFingerRedo = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerRedo))
            threeFingerRedo.numberOfTouchesRequired = 3
            threeFingerRedo.cancelsTouchesInView = false
            threeFingerRedo.delaysTouchesBegan = false
            threeFingerRedo.delaysTouchesEnded = false
            threeFingerRedo.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            threeFingerRedo.delegate = self
            canvas.addGestureRecognizer(threeFingerRedo)
            shortcuts.install(on:canvas,model:viewModel)
            if let edgePan = shortcuts.edgePanRecognizer {
                panGesture?.require(toFail: edgePan)
            }

            let pencilInteraction = UIPencilInteraction()
            pencilInteraction.delegate = self
            canvas.addInteraction(pencilInteraction)

            updateGestureStates()
        }

        func bindCallbacks(to canvas: InkCanvasView) {
            canvas.settingsProvider = { [weak self] in
                self?.viewModel?.settings ?? ToolSettings()
            }
            canvas.onPaneActivated = { [weak self] in
                self?.onActivate?()
            }
            canvas.onPencilActivity = { [weak self] in
                self?.engagePalmRejectionGuardIfNeeded()
            }
            canvas.onTouchActiveChanged = { [weak self] active in
                self?.viewModel?.setCanvasTouchActive(active)
            }
            canvas.onStrokeFinished = { [weak self, weak canvas] page, stroke in
                if let rev = self?.viewModel?.addStroke(page: page, stroke: stroke) {
                    canvas?.appliedContentRevision = rev
                }
            }
            canvas.onEraseBegan = { [weak self] page in
                self?.viewModel?.eraseBegan(page: page)
            }
            canvas.onEraseEnded = { [weak self] page, strokes in
                self?.viewModel?.eraseEnded(page: page, content: strokes)
            }
            canvas.onSelectionChanged = { [weak self] selection in
                self?.viewModel?.selectionChanged(selection)
            }
            canvas.onSelectionTappedInside = { [weak self] in
                self?.viewModel?.revealSelectionToolbar()
            }
            canvas.onSelectionDragActiveChanged = { [weak self] dragging in
                self?.isDraggingLassoSelection = dragging
                self?.updateGestureStates()
            }
            canvas.onSelectionMoved = { [weak self] page, selection, dx, dy in
                self?.viewModel?.moveSelection(page: page, selection: selection, dx: dx, dy: dy)
                self?.isDraggingLassoSelection = false
                self?.updateGestureStates()
            }
            canvas.onTapeFinished = { [weak self] page, tape in
                self?.viewModel?.addTape(page: page, tape: tape)
            }
            canvas.onTapeToggle = { [weak self] page, tapeID in
                self?.viewModel?.toggleTape(page: page, tapeID: tapeID)
            }
        }

        private func engagePalmRejectionGuardIfNeeded() {
            guard let viewModel, viewModel.settings.palmRejection else { return }
            updateGestureStates()
            palmGuardWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.updateGestureStates()
            }
            palmGuardWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.56, execute: item)
        }

        private var lastGestureState: [Bool] = []
        func updateGestureStates() {
            guard let viewModel else { return }
            let settings = viewModel.settings
            let directOnly = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            let allTouches = [
                NSNumber(value: UITouch.TouchType.direct.rawValue),
                NSNumber(value: UITouch.TouchType.pencil.rawValue)
            ]
            let isHand = settings.selectedTool == .hand
            let palmBlocking = !isHand && settings.palmRejection && InkCanvasView.isPencilRecentlyActive

            let state = [isHand, settings.fingerDrawing, palmBlocking, isDraggingLassoSelection, UserDefaults.standard.bool(forKey:"noPinch")]
            guard state != lastGestureState else { return }
            lastGestureState = state
            if let pan = panGesture {
                pan.allowedTouchTypes = isHand ? allTouches : directOnly
                if isDraggingLassoSelection {
                    pan.minimumNumberOfTouches = 2
                    pan.isEnabled = !palmBlocking
                } else if isHand {
                    pan.minimumNumberOfTouches = 1
                    pan.isEnabled = true
                } else if settings.fingerDrawing {
                    pan.minimumNumberOfTouches = 2
                    pan.isEnabled = !palmBlocking
                } else {
                    pan.minimumNumberOfTouches = 1
                    pan.isEnabled = !palmBlocking
                }
            }
            if let pinch = pinchGesture {
                pinch.allowedTouchTypes = directOnly
                pinch.isEnabled = !palmBlocking && !UserDefaults.standard.bool(forKey:"noPinch")
            }
        }

        @objc private func handleActivateTap(_ gesture: UITapGestureRecognizer) {
            onActivate?()
            // The canvas owns object taps. Only dismiss here for taps outside any page.
            var target = gesture.view?.hitTest(gesture.location(in: gesture.view), with: nil)
            while let view = target {
                if view is InkCanvasView { return }
                target = view.superview
            }
            if viewModel?.selection != nil { viewModel?.clearSelection() }
        }

        @objc private func handleTwoFingerUndo() {
            guard !UserDefaults.standard.bool(forKey:"swipeUndo") else { return }
            guard !InkCanvasView.isPencilRecentlyActive else { return }
            onActivate?()
            viewModel?.performGestureUndo()
        }

        @objc private func handleThreeFingerRedo() {
            guard !UserDefaults.standard.bool(forKey:"swipeUndo") else { return }
            guard !InkCanvasView.isPencilRecentlyActive else { return }
            onActivate?()
            viewModel?.performGestureRedo()
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let canvas else { return }
            // The pinch centroid already carries the two-finger translation.
            if gesture.state == .began { consumedPan = canvas.isBoardPinching }
            if consumedPan || canvas.isBoardPinching {
                gesture.setTranslation(.zero,in:canvas)
                return
            }
            switch gesture.state {
            case .began:
                onActivate?()
                coast?.invalidate()
                coast = nil
                gesture.setTranslation(.zero, in: canvas)
                canvas.isNavigatingWhiteboard = true
            case .changed:
                let delta = gesture.translation(in: canvas)
                canvas.cameraOffset = CGPoint(x: canvas.cameraOffset.x + delta.x,
                                              y: canvas.cameraOffset.y + delta.y)
                gesture.setTranslation(.zero, in: canvas)
            case .ended, .cancelled, .failed:
                if pinchGesture?.state == .changed || pinchGesture?.state == .began { return }
                if gesture.state == .ended { glide(gesture.velocity(in: canvas)); return }
                canvas.isNavigatingWhiteboard = false
                viewModel?.whiteboardViewportRect = canvas.visibleWorldRect
                saveCamera(canvas)
            default:
                break
            }
        }

        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard let canvas else { return }
            switch gesture.state {
            case .began:
                onActivate?()
                coast?.invalidate()
                coast = nil
                consumedPan = true
                panGesture?.setTranslation(.zero,in:canvas)
                canvas.isBoardPinching = true
                pinchStartZoom = canvas.whiteboardZoom
                pinchWorldAnchor = canvas.pagePoint(from:gesture.location(in:canvas))
                canvas.isNavigatingWhiteboard = true
            case .changed:
                guard gesture.numberOfTouches == 2 else { return }
                let anchorView = gesture.location(in: canvas)
                let worldBefore = pinchWorldAnchor
                let newZoom = max(0.15, min(8.0, pinchStartZoom * gesture.scale))
                canvas.setCamera(zoom:newZoom,offset:CGPoint(
                    x: anchorView.x - worldBefore.x * newZoom,
                    y: anchorView.y - worldBefore.y * newZoom
                ))
                viewModel?.reportZoomChanged(percentage: Int(round(newZoom * 100)), interactive: true)

            case .ended, .cancelled, .failed:
                panGesture?.setTranslation(.zero,in:canvas)
                canvas.isBoardPinching = false
                canvas.isNavigatingWhiteboard = false
                let pct = Int(round(canvas.whiteboardZoom * 100))
                viewModel?.reportZoomChanged(percentage: pct, interactive: true)
                viewModel?.whiteboardViewportRect = canvas.visibleWorldRect
                saveCamera(canvas)
            default:
                break
            }
        }

        @objc func recenter() {
            guard let canvas, !canvas.isBoardPinching else { return }
            onActivate?()
            coast?.invalidate()
            coast = nil
            canvas.isNavigatingWhiteboard = false
            canvas.setCamera(zoom:canvas.whiteboardZoom,offset:CGPoint(x:canvas.bounds.midX,y:canvas.bounds.midY))
            viewModel?.whiteboardViewportRect = canvas.visibleWorldRect
            saveCamera(canvas)
        }

        func resetZoom(_ canvas: InkCanvasView) {
            let centerView = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
            let worldCenter = canvas.pagePoint(from: centerView)
            canvas.whiteboardZoom = 1.0
            canvas.cameraOffset = CGPoint(
                x: centerView.x - worldCenter.x,
                y: centerView.y - worldCenter.y
            )
            viewModel?.whiteboardViewportRect = canvas.visibleWorldRect
            viewModel?.reportZoomChanged(percentage: 100, interactive: true)
        }

        func focus(on worldRect: CGRect, in canvas: InkCanvasView) {
            guard canvas.bounds.width > 10, canvas.bounds.height > 10 else { return }
            let padded = worldRect.insetBy(dx: -80, dy: -80)
            let fitX = canvas.bounds.width / max(padded.width, 160)
            let fitY = canvas.bounds.height / max(padded.height, 160)
            let targetZoom = max(0.5, min(1.6, min(fitX, fitY)))
            canvas.whiteboardZoom = targetZoom
            canvas.cameraOffset = CGPoint(
                x: canvas.bounds.width / 2 - worldRect.midX * targetZoom,
                y: canvas.bounds.height / 2 - worldRect.midY * targetZoom
            )
            viewModel?.whiteboardViewportRect = canvas.visibleWorldRect
            viewModel?.reportZoomChanged(percentage: Int(round(targetZoom * 100)), interactive: true)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard gestureRecognizer === panGesture, let canvas else { return true }
            if touch.view is UIControl { return false }
            return !canvas.hitsActiveSelectionChrome(atViewPoint: touch.location(in: canvas))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if (gestureRecognizer === panGesture && otherGestureRecognizer === pinchGesture)
                || (gestureRecognizer === pinchGesture && otherGestureRecognizer === panGesture) {
                return true
            }
            if gestureRecognizer is UITapGestureRecognizer || otherGestureRecognizer is UITapGestureRecognizer {
                return true
            }
            return false
        }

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
