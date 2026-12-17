import PDFKit
import SwiftUI
import UIKit

/// PDFView with a per-page InkCanvasView overlay (PDFKit overlay API, iOS 16+).
struct PDFCanvasView: UIViewRepresentable {
    @ObservedObject var viewModel: EditorViewModel

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel)
    }

    func makeUIView(context: Context) -> PDFView {
        let pdfView = PDFView()
        // Overlay provider must be set before the document, otherwise
        // PDFKit never asks for per-page overlay views.
        pdfView.pageOverlayViewProvider = context.coordinator
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.pageShadowsEnabled = true
        pdfView.backgroundColor = .secondarySystemBackground
        pdfView.minScaleFactor = 0.4
        pdfView.maxScaleFactor = 6
        pdfView.document = viewModel.document
        pdfView.layoutDocumentView()
        context.coordinator.pdfView = pdfView
        context.coordinator.startObserving(pdfView)

        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = context.coordinator
        pdfView.addInteraction(pencilInteraction)
        return pdfView
    }

    func updateUIView(_ pdfView: PDFView, context: Context) {
        if pdfView.document !== viewModel.document {
            pdfView.document = viewModel.document
            pdfView.layoutDocumentView()
        }
        context.coordinator.configureGestures(pdfView)
        context.coordinator.refreshCanvases()

        if let requested = viewModel.requestedPage,
           let document = pdfView.document,
           requested < document.pageCount,
           let page = document.page(at: requested) {
            pdfView.go(to: page)
            DispatchQueue.main.async { viewModel.requestedPage = nil }
        }
    }

    final class Coordinator: NSObject, PDFPageOverlayViewProvider, UIPencilInteractionDelegate {
        private weak var viewModel: EditorViewModel?
        weak var pdfView: PDFView?
        private var canvases: [Int: InkCanvasView] = [:]
        private var pageObserver: NSObjectProtocol?

        init(viewModel: EditorViewModel) {
            self.viewModel = viewModel
        }

        deinit {
            if let pageObserver {
                NotificationCenter.default.removeObserver(pageObserver)
            }
        }

        func startObserving(_ pdfView: PDFView) {
            pageObserver = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged, object: pdfView, queue: .main
            ) { [weak self] _ in
                guard let self, let pdfView = self.pdfView,
                      let document = pdfView.document,
                      let page = pdfView.currentPage else { return }
                let index = document.index(for: page)
                Task { @MainActor in
                    self.viewModel?.pageChanged(to: index)
                }
            }
        }

        // MARK: Overlay provider

        func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
            guard let viewModel, let document = view.document else { return nil }
            let index = document.index(for: page)
            let canvas = canvases[index] ?? InkCanvasView()
            canvases[index] = canvas
            canvas.pageIndex = index
            canvas.pageSize = page.bounds(for: .cropBox).size
            canvas.template = viewModel.ink.template
            canvas.layers = viewModel.ink.layers
            let content = viewModel.ink.content(for: index)
            if canvas.content != content {
                canvas.content = content
            }
            canvas.highlightUntil = viewModel.audioHighlightUntil
            canvas.searchHighlightRects = viewModel.searchHighlights[index] ?? []
            canvas.settingsProvider = { [weak viewModel] in
                viewModel?.settings ?? ToolSettings()
            }
            canvas.onStrokeFinished = { [weak viewModel] page, stroke in
                Task { @MainActor in viewModel?.addStroke(page: page, stroke: stroke) }
            }
            canvas.onEraseBegan = { [weak viewModel] page in
                Task { @MainActor in viewModel?.eraseBegan(page: page) }
            }
            canvas.onEraseEnded = { [weak viewModel] page, strokes in
                Task { @MainActor in viewModel?.eraseEnded(page: page, strokes: strokes) }
            }
            canvas.onSelectionChanged = { [weak viewModel] selection in
                Task { @MainActor in viewModel?.selectionChanged(selection) }
            }
            canvas.onSelectionMoved = { [weak viewModel] page, selection, dx, dy in
                Task { @MainActor in
                    viewModel?.moveSelection(page: page, selection: selection, dx: dx, dy: dy)
                }
            }
            canvas.onTextTap = { [weak viewModel] page, point in
                Task { @MainActor in viewModel?.textTap(page: page, point: point) }
            }
            canvas.onTapeFinished = { [weak viewModel] page, tape in
                Task { @MainActor in viewModel?.addTape(page: page, tape: tape) }
            }
            canvas.onTapeToggle = { [weak viewModel] page, tapeID in
                Task { @MainActor in viewModel?.toggleTape(page: page, tapeID: tapeID) }
            }
            canvas.isUserInteractionEnabled = true
            return canvas
        }

        func pdfView(_ view: PDFView, willEndDisplayingOverlayView overlayView: UIView,
                     for page: PDFPage) {
            if let canvas = overlayView as? InkCanvasView {
                canvases.removeValue(forKey: canvas.pageIndex)
            }
        }

        private var lastSelectionClearToken = 0

        func refreshCanvases() {
            guard let viewModel else { return }
            let clearSelection = viewModel.selectionClearToken != lastSelectionClearToken
            lastSelectionClearToken = viewModel.selectionClearToken
            for (index, canvas) in canvases {
                canvas.template = viewModel.ink.template
                canvas.layers = viewModel.ink.layers
                let content = viewModel.ink.content(for: index)
                if canvas.content != content {
                    canvas.content = content
                }
                canvas.highlightUntil = viewModel.audioHighlightUntil
                canvas.searchHighlightRects = viewModel.searchHighlights[index] ?? []
            canvas.searchHighlightRects = viewModel.searchHighlights[index] ?? []
                if clearSelection || viewModel.settings.selectedTool != .lasso {
                    canvas.clearSelection()
                }
                canvas.isUserInteractionEnabled = true
                canvas.setNeedsDisplay()
            }
        }

        /// Finger scrolls/zooms; pencil draws. With finger drawing on, the
        /// pan gesture is disabled in draw mode (use the hand tool to scroll).
        func configureGestures(_ pdfView: PDFView) {
            guard let viewModel,
                  let scrollView = Self.findScrollView(in: pdfView) else { return }
            let direct = NSNumber(value: UITouch.TouchType.direct.rawValue)
            let drawing = viewModel.settings.selectedTool != .hand
            if drawing && viewModel.settings.fingerDrawing {
                scrollView.panGestureRecognizer.isEnabled = false
            } else {
                scrollView.panGestureRecognizer.isEnabled = true
                scrollView.panGestureRecognizer.allowedTouchTypes = [direct]
            }
            scrollView.pinchGestureRecognizer?.allowedTouchTypes = [direct]
        }

        private static func findScrollView(in view: UIView) -> UIScrollView? {
            if let scrollView = view as? UIScrollView { return scrollView }
            for subview in view.subviews {
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }

        // MARK: Apple Pencil gestures

        func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
            Task { @MainActor in viewModel?.pencilDoubleTap() }
        }

        @available(iOS 17.5, *)
        func pencilInteraction(_ interaction: UIPencilInteraction,
                               didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
            let began = squeeze.phase == .began
            let ended = squeeze.phase == .ended || squeeze.phase == .cancelled
            guard began || ended else { return }
            Task { @MainActor in viewModel?.pencilSqueeze(began: began) }
        }
    }
}
