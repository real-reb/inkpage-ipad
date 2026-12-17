import Foundation
import PDFKit
import Vision
import SwiftUI

final class EditorViewModel: ObservableObject {
    @Published var item: LibraryItem
    @Published var document: PDFDocument?
    @Published var ink: DocumentInkData
    @Published var settings: ToolSettings {
        didSet { saveSettings() }
    }
    @Published var currentPage: Int = 0
    @Published var pageCount: Int = 1
    /// Bumped whenever ink changes outside the canvas (undo, page ops…).
    @Published var inkVersion: Int = 0
    /// Set to ask the PDF view to jump to a page; consumed by the representable.
    @Published var requestedPage: Int?
    @Published var errorMessage: String?
    @Published var canUndo = false
    @Published var canRedo = false
    /// Current lasso selection (any page), for the selection action bar.
    @Published var selection: LassoSelection?
    /// Bump to force canvases to drop their selection.
    @Published var selectionClearToken: Int = 0
    /// Text annotation being edited (nil + pendingTextPoint = new text).
    @Published var editingText: TextAnnotation?
    @Published var editingTextPage: Int = 0
    @Published var pendingTextPoint: CGPoint?
    @Published var showTextEditor = false
    /// Audio-sync highlight cutoff date while a recording plays.
    @Published var audioHighlightUntil: Date?

    private let store: DocumentStore
    private var undoStack: [DocumentInkData] = []
    private var redoStack: [DocumentInkData] = []
    private var toolBeforeEraser: ToolKind?
    private var toolBeforeSqueeze: ToolKind?

    private static let settingsKey = "inkpage.toolSettings.v1"

    init(item: LibraryItem, store: DocumentStore) {
        self.item = item
        self.store = store
        let loadedDocument = store.loadDocument(for: item)
        self.document = loadedDocument
        self.ink = store.loadInk(for: item)
        self.pageCount = loadedDocument?.pageCount ?? item.pageCount
        if let data = UserDefaults.standard.data(forKey: Self.settingsKey),
           let decoded = try? JSONDecoder().decode(ToolSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = ToolSettings()
        }
    }

    // MARK: Settings persistence

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
    }

    // MARK: Ink mutation + undo

    private func snapshotForUndo() {
        undoStack.append(ink)
        if undoStack.count > 60 { undoStack.removeFirst() }
        redoStack.removeAll()
        updateUndoFlags()
    }

    private func updateUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    private func persistInk() {
        do {
            try store.saveInk(ink, for: item)
            store.touch(item, pageCount: pageCount)
        } catch {
            errorMessage = "保存批注失败：\(error.localizedDescription)"
        }
    }

    func addStroke(page: Int, stroke: InkStroke) {
        snapshotForUndo()
        var stroke = stroke
        stroke.layerID = ink.activeLayer.id
        stroke.tiltShading = settings.tiltShading
        stroke.minWidthFactor = settings.minWidthFactor
        var strokes = ink.strokes(for: page)
        strokes.append(stroke)
        ink.setStrokes(strokes, for: page)
        inkVersion += 1
        persistInk()
    }

    func eraseBegan(page: Int) {
        snapshotForUndo()
    }

    func eraseEnded(page: Int, strokes: [InkStroke]) {
        ink.setStrokes(strokes, for: page)
        inkVersion += 1
        persistInk()
    }

    func clearCurrentPage() {
        snapshotForUndo()
        var content = ink.content(for: currentPage)
        content.strokes.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.texts.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.images.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.tapes.removeAll { ink.isEditable(layerID: $0.layerID) }
        ink.setContent(content, for: currentPage)
        selection = nil
        selectionClearToken += 1
        inkVersion += 1
        persistInk()
    }

    func setTemplate(_ template: PageTemplate) {
        snapshotForUndo()
        ink.template = template
        inkVersion += 1
        persistInk()
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(ink)
        ink = previous
        inkVersion += 1
        updateUndoFlags()
        persistInk()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(ink)
        ink = next
        inkVersion += 1
        updateUndoFlags()
        persistInk()
    }

    // MARK: Pages

    func pageChanged(to index: Int) {
        if index != currentPage {
            currentPage = index
        }
    }

    func goToPage(_ index: Int) {
        let clamped = min(max(index, 0), max(pageCount - 1, 0))
        requestedPage = clamped
        currentPage = clamped
    }

    func addBlankPageAfterCurrent() {
        guard let newDocument = store.insertBlankPage(in: item, after: currentPage) else {
            errorMessage = store.errorMessage ?? "添加页面失败。"
            return
        }
        ink.insertPage(at: currentPage + 1)
        document = newDocument
        pageCount = newDocument.pageCount
        undoStack.removeAll(); redoStack.removeAll(); updateUndoFlags()
        inkVersion += 1
        persistInk()
        goToPage(currentPage + 1)
    }

    func deleteCurrentPage() {
        guard pageCount > 1 else {
            errorMessage = "至少保留一页。"
            return
        }
        guard let newDocument = store.deletePage(in: item, at: currentPage) else {
            errorMessage = store.errorMessage ?? "删除页面失败。"
            return
        }
        ink.removePage(at: currentPage)
        document = newDocument
        pageCount = newDocument.pageCount
        undoStack.removeAll(); redoStack.removeAll(); updateUndoFlags()
        inkVersion += 1
        persistInk()
        goToPage(min(currentPage, pageCount - 1))
    }

    func duplicateCurrentPage() {
        guard let newDocument = store.duplicatePage(in: item, at: currentPage) else {
            errorMessage = store.errorMessage ?? "复制页面失败。"
            return
        }
        ink.duplicatePage(from: currentPage, to: currentPage + 1)
        document = newDocument
        pageCount = newDocument.pageCount
        undoStack.removeAll(); redoStack.removeAll(); updateUndoFlags()
        inkVersion += 1
        persistInk()
        goToPage(currentPage + 1)
    }

    // MARK: Lasso selection actions

    func selectionChanged(_ newSelection: LassoSelection?) {
        if selection != newSelection {
            selection = newSelection
        }
    }

    func clearSelection() {
        selection = nil
        selectionClearToken += 1
    }

    private func mutateContent(page: Int, _ mutate: (inout PageContent) -> Void) {
        snapshotForUndo()
        var content = ink.content(for: page)
        mutate(&content)
        ink.setContent(content, for: page)
        inkVersion += 1
        persistInk()
    }

    func moveSelection(page: Int, selection moved: LassoSelection, dx: Double, dy: Double) {
        mutateContent(page: page) { content in
            content.strokes = content.strokes.map { stroke in
                guard moved.strokeIDs.contains(stroke.id) else { return stroke }
                var copy = stroke
                copy.points = stroke.points.map {
                    var point = $0; point.x += dx; point.y += dy; return point
                }
                return copy
            }
            content.texts = content.texts.map { text in
                guard moved.textIDs.contains(text.id) else { return text }
                var copy = text; copy.x += dx; copy.y += dy; return copy
            }
            content.images = content.images.map { image in
                guard moved.imageIDs.contains(image.id) else { return image }
                var copy = image; copy.x += dx; copy.y += dy; return copy
            }
            content.tapes = content.tapes.map { tape in
                guard moved.tapeIDs.contains(tape.id) else { return tape }
                var copy = tape
                copy.points = tape.points.map {
                    var point = $0; point.x += dx; point.y += dy; return point
                }
                return copy
            }
        }
        var updated = moved
        updated.bounds = moved.bounds.offsetBy(dx: dx, dy: dy)
        selection = updated
    }

    func deleteSelection() {
        guard let selection else { return }
        mutateContent(page: selection.pageIndex) { content in
            content.strokes.removeAll { selection.strokeIDs.contains($0.id) }
            content.texts.removeAll { selection.textIDs.contains($0.id) }
            content.images.removeAll { selection.imageIDs.contains($0.id) }
            content.tapes.removeAll { selection.tapeIDs.contains($0.id) }
        }
        clearSelection()
    }

    func duplicateSelection() {
        guard let selection else { return }
        let offset = 18.0
        mutateContent(page: selection.pageIndex) { content in
            let strokes = content.strokes.filter { selection.strokeIDs.contains($0.id) }
            content.strokes += strokes.map { stroke in
                var copy = stroke
                copy.id = UUID()
                copy.points = stroke.points.map {
                    var point = $0; point.x += offset; point.y += offset; return point
                }
                return copy
            }
            let texts = content.texts.filter { selection.textIDs.contains($0.id) }
            content.texts += texts.map { text in
                var copy = text; copy.id = UUID()
                copy.x += offset; copy.y += offset; return copy
            }
            let images = content.images.filter { selection.imageIDs.contains($0.id) }
            content.images += images.map { image in
                var copy = image; copy.id = UUID()
                copy.x += offset; copy.y += offset; return copy
            }
            let tapes = content.tapes.filter { selection.tapeIDs.contains($0.id) }
            content.tapes += tapes.map { tape in
                var copy = tape; copy.id = UUID()
                copy.points = tape.points.map {
                    var point = $0; point.x += offset; point.y += offset; return point
                }
                return copy
            }
        }
        clearSelection()
    }

    func recolorSelection(hex: String) {
        guard let selection else { return }
        mutateContent(page: selection.pageIndex) { content in
            content.strokes = content.strokes.map { stroke in
                guard selection.strokeIDs.contains(stroke.id),
                      stroke.tool != .highlighter else { return stroke }
                var copy = stroke; copy.colorHex = hex; return copy
            }
            content.texts = content.texts.map { text in
                guard selection.textIDs.contains(text.id) else { return text }
                var copy = text; copy.colorHex = hex; return copy
            }
        }
    }

    /// Scales selection around its bounds center. factor 1 = unchanged.
    func scaleSelection(factor: Double) {
        guard let selection, factor > 0, abs(factor - 1) > 0.01 else { return }
        let centerX = selection.bounds.midX
        let centerY = selection.bounds.midY
        func scaled(_ value: Double, center: Double) -> Double {
            center + (value - center) * factor
        }
        mutateContent(page: selection.pageIndex) { content in
            content.strokes = content.strokes.map { stroke in
                guard selection.strokeIDs.contains(stroke.id) else { return stroke }
                var copy = stroke
                copy.baseWidth = stroke.baseWidth * factor
                copy.points = stroke.points.map {
                    var point = $0
                    point.x = scaled(point.x, center: centerX)
                    point.y = scaled(point.y, center: centerY)
                    return point
                }
                return copy
            }
            content.texts = content.texts.map { text in
                guard selection.textIDs.contains(text.id) else { return text }
                var copy = text
                copy.x = scaled(text.x, center: centerX)
                copy.y = scaled(text.y, center: centerY)
                copy.width = text.width * factor
                copy.fontSize = text.fontSize * factor
                return copy
            }
            content.images = content.images.map { image in
                guard selection.imageIDs.contains(image.id) else { return image }
                var copy = image
                copy.x = scaled(image.x, center: centerX)
                copy.y = scaled(image.y, center: centerY)
                copy.width = image.width * factor
                copy.height = image.height * factor
                return copy
            }
            content.tapes = content.tapes.map { tape in
                guard selection.tapeIDs.contains(tape.id) else { return tape }
                var copy = tape
                copy.width = tape.width * factor
                copy.points = tape.points.map {
                    var point = $0
                    point.x = scaled(point.x, center: centerX)
                    point.y = scaled(point.y, center: centerY)
                    return point
                }
                return copy
            }
        }
        clearSelection()
    }

    // MARK: Text annotations

    func textTap(page: Int, point: CGPoint) {
        let texts = ink.texts(for: page)
        if let hit = texts.last(where: { text in
            CGRect(x: text.x, y: text.y, width: text.width,
                   height: StrokeRenderer.textHeight(text)).contains(point)
        }) {
            editingText = hit
            pendingTextPoint = nil
        } else {
            editingText = nil
            pendingTextPoint = point
        }
        editingTextPage = page
        showTextEditor = true
    }

    func saveText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let editing = editingText {
            mutateContent(page: editingTextPage) { content in
                if trimmed.isEmpty {
                    content.texts.removeAll { $0.id == editing.id }
                } else if let index = content.texts.firstIndex(where: { $0.id == editing.id }) {
                    content.texts[index].text = trimmed
                    content.texts[index].fontSize = settings.width(for: .text)
                    content.texts[index].colorHex = settings.colorHex(for: .text)
                    content.texts[index].bold = settings.textBold
                }
            }
        } else if let point = pendingTextPoint, !trimmed.isEmpty {
            let annotation = TextAnnotation(
                text: trimmed,
                x: point.x, y: point.y,
                width: 280,
                fontSize: settings.width(for: .text),
                colorHex: settings.colorHex(for: .text),
                bold: settings.textBold,
                layerID: ink.activeLayer.id)
            mutateContent(page: editingTextPage) { content in
                content.texts.append(annotation)
            }
        }
        editingText = nil
        pendingTextPoint = nil
        showTextEditor = false
    }

    func deleteEditingText() {
        if let editing = editingText {
            mutateContent(page: editingTextPage) { content in
                content.texts.removeAll { $0.id == editing.id }
            }
        }
        editingText = nil
        pendingTextPoint = nil
        showTextEditor = false
    }

    // MARK: Tape

    func addTape(page: Int, tape: TapeAnnotation) {
        var tape = tape
        tape.layerID = ink.activeLayer.id
        mutateContent(page: page) { content in
            content.tapes.append(tape)
        }
    }

    func toggleTape(page: Int, tapeID: UUID) {
        mutateContent(page: page) { content in
            if let index = content.tapes.firstIndex(where: { $0.id == tapeID }) {
                content.tapes[index].revealed.toggle()
            }
        }
    }

    // MARK: Image insert

    func insertImage(_ image: UIImage) {
        guard let document, let page = document.page(at: currentPage) else { return }
        let pageSize = page.bounds(for: .cropBox).size
        let maxDimension: CGFloat = 1600
        let scale = min(1, maxDimension / max(image.size.width, image.size.height))
        let resized: UIImage
        if scale < 1 {
            let size = CGSize(width: image.size.width * scale,
                              height: image.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
        } else {
            resized = image
        }
        guard let data = resized.jpegData(compressionQuality: 0.82) else {
            errorMessage = "图片处理失败。"
            return
        }
        let width = min(pageSize.width * 0.45, 320)
        let aspect = image.size.height / max(image.size.width, 1)
        let annotation = ImageAnnotation(
            imageBase64: data.base64EncodedString(),
            x: (pageSize.width - width) / 2,
            y: pageSize.height * 0.22,
            width: width,
            height: width * aspect,
            layerID: ink.activeLayer.id)
        mutateContent(page: currentPage) { content in
            content.images.append(annotation)
        }
    }

    // MARK: Layers

    func selectLayer(_ layer: InkLayer) {
        ink.activeLayerID = layer.id
        inkVersion += 1
        persistInk()
    }

    func addLayer() {
        snapshotForUndo()
        let layer = InkLayer(name: "图层 \(ink.layers.count + 1)")
        ink.layers.append(layer)
        ink.activeLayerID = layer.id
        inkVersion += 1
        persistInk()
    }

    func updateLayer(_ layer: InkLayer) {
        guard let index = ink.layers.firstIndex(where: { $0.id == layer.id }) else { return }
        ink.layers[index] = layer
        inkVersion += 1
        persistInk()
    }

    func moveLayer(_ layer: InkLayer, up: Bool) {
        guard let index = ink.layers.firstIndex(where: { $0.id == layer.id }) else { return }
        let target = up ? index + 1 : index - 1
        guard ink.layers.indices.contains(target) else { return }
        snapshotForUndo()
        ink.layers.swapAt(index, target)
        inkVersion += 1
        persistInk()
    }

    /// Deletes a layer and its content on every page.
    func deleteLayer(_ layer: InkLayer) {
        guard ink.layers.count > 1 else { return }
        snapshotForUndo()
        ink.layers.removeAll { $0.id == layer.id }
        for page in 0..<pageCount {
            var content = ink.content(for: page)
            content.strokes.removeAll { ($0.layerID ?? ink.layers.first?.id) == layer.id }
            content.texts.removeAll { ($0.layerID ?? ink.layers.first?.id) == layer.id }
            content.images.removeAll { ($0.layerID ?? ink.layers.first?.id) == layer.id }
            content.tapes.removeAll { ($0.layerID ?? ink.layers.first?.id) == layer.id }
            ink.setContent(content, for: page)
        }
        if ink.activeLayerID == layer.id {
            ink.activeLayerID = ink.layers.last?.id
        }
        inkVersion += 1
        persistInk()
    }

    func layerContentCount(_ layer: InkLayer) -> Int {
        var count = 0
        for page in 0..<pageCount {
            let content = ink.content(for: page)
            count += content.strokes.filter { ($0.layerID ?? ink.layers.first?.id) == layer.id }.count
            count += content.texts.filter { ($0.layerID ?? ink.layers.first?.id) == layer.id }.count
            count += content.images.filter { ($0.layerID ?? ink.layers.first?.id) == layer.id }.count
            count += content.tapes.filter { ($0.layerID ?? ink.layers.first?.id) == layer.id }.count
        }
        return count
    }

    // MARK: Search (PDF text + handwriting OCR)

    struct SearchHit: Identifiable {
        var id = UUID()
        var page: Int
        var snippet: String
        var source: String
        /// Highlight rects in top-left page coordinates.
        var rects: [CGRect] = []
    }

    /// Search result highlights shown on pages (page index -> rects).
    @Published var searchHighlights: [Int: [CGRect]] = [:]

    func showSearchHit(_ hit: SearchHit) {
        searchHighlights = [hit.page: hit.rects]
        inkVersion += 1
        goToPage(hit.page)
    }

    func clearSearchHighlights() {
        searchHighlights = [:]
        inkVersion += 1
    }

    func searchPDFText(_ query: String) -> [SearchHit] {
        guard let document, !query.isEmpty else { return [] }
        return document.findString(query, withOptions: [.caseInsensitive]).compactMap { selection in
            guard let page = selection.pages.first else { return nil }
            let index = document.index(for: page)
            let pageBounds = page.bounds(for: .cropBox)
            let rect = selection.bounds(for: page)
            // PDF coordinates are bottom-left; ink uses top-left.
            let highlight = CGRect(
                x: rect.minX - pageBounds.minX,
                y: pageBounds.height - (rect.maxY - pageBounds.minY),
                width: rect.width, height: rect.height)
            return SearchHit(page: index,
                             snippet: selection.string ?? query,
                             source: "PDF 文本",
                             rects: [highlight])
        }
    }

    /// Search handwriting with ML Kit Digital Ink, line by line.
    func searchHandwritingMLKit(_ keyword: String) async -> [SearchHit] {
        var hits: [SearchHit] = []
        for page in 0..<pageCount {
            let strokes = ink.strokes(for: page)
                .filter { $0.tool != .highlighter && $0.tool != .shape }
            for line in DigitalInkService.lines(from: strokes) {
                guard let text = await DigitalInkService.shared
                    .recognizeLine(line),
                      text.localizedCaseInsensitiveContains(keyword) else {
                    continue
                }
                hits.append(SearchHit(
                    page: page, snippet: text, source: "手写识别",
                    rects: [DigitalInkService.lineBounds(line)]))
            }
        }
        return hits
    }

    func pageSize(_ page: Int) -> CGSize {
        document?.page(at: page)?.bounds(for: .cropBox).size
            ?? CGSize(width: 595, height: 842)
    }

    func pageImageForOCR(_ page: Int) -> UIImage? {
        store.renderPageImage(item: item, ink: ink, page: page, scale: 2)
    }

    func thumbnail(page: Int) -> UIImage? {
        store.pageThumbnail(for: item, page: page, ink: ink)
    }

    var audioFolder: URL { store.audioFolderURL(for: item) }

    // MARK: Handwriting recognition (Chinese)

    /// OCR the lasso-selected strokes with Apple Vision (zh-Hans + en).
    /// Stroke-order engines (e.g. ML Kit Digital Ink zh-Hani) would be the
    /// next step for higher Chinese handwriting accuracy.
    func recognizeSelectionText() async -> String {
        guard let selection else { return "" }
        let content = ink.content(for: selection.pageIndex)
        let strokes = content.strokes.filter { selection.strokeIDs.contains($0.id) }
        guard !strokes.isEmpty else { return "" }
        let bounds = selection.bounds.insetBy(dx: -24, dy: -24)
        let scale: CGFloat = 3
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            cg.scaleBy(x: scale, y: scale)
            cg.translateBy(x: -bounds.minX, y: -bounds.minY)
            for stroke in strokes {
                StrokeRenderer.draw(stroke, context: cg, includeGrain: false)
            }
        }
        // ML Kit Digital Ink (stroke trajectories) first; Vision OCR fallback.
        if let text = await DigitalInkService.shared.recognize(strokes: strokes),
           !text.isEmpty {
            return text
        }
        guard let cgImage = image.cgImage else { return "" }
        return await Self.recognizeHandwriting(in: cgImage)
    }

    static func recognizeHandwriting(in cgImage: CGImage) async -> String {
        await withCheckedContinuation { continuation in
            var resumed = false
            let lock = NSLock()
            func finish(_ text: String) {
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                if shouldResume { continuation.resume(returning: text) }
            }
            let request = VNRecognizeTextRequest { request, _ in
                let observations = request.results as? [VNRecognizedTextObservation] ?? []
                let sorted = observations.sorted {
                    $0.boundingBox.maxY > $1.boundingBox.maxY
                }
                finish(sorted.compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: "\n"))
            }
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0.01
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do { try handler.perform([request]) } catch { finish("") }
            }
        }
    }

    // MARK: Favorites

    func applyFavorite(slot: Int) {
        guard settings.favorites.indices.contains(slot),
              let favorite = settings.favorites[slot] else { return }
        var updated = settings
        updated.selectedTool = favorite.tool
        updated.setColorHex(favorite.colorHex, for: favorite.tool)
        updated.setWidth(favorite.width, for: favorite.tool)
        settings = updated
    }

    func saveFavorite(slot: Int) {
        guard settings.favorites.indices.contains(slot),
              settings.selectedTool.isDrawingTool else { return }
        var updated = settings
        updated.favorites[slot] = FavoritePreset(
            tool: settings.selectedTool,
            colorHex: settings.colorHex(for: settings.selectedTool),
            width: settings.width(for: settings.selectedTool)
        )
        settings = updated
    }

    // MARK: Apple Pencil gestures

    /// Double-tap: toggle eraser.
    func pencilDoubleTap() {
        if settings.selectedTool == .eraser {
            settings.selectedTool = toolBeforeEraser ?? .fountainPen
            toolBeforeEraser = nil
        } else {
            toolBeforeEraser = settings.selectedTool
            settings.selectedTool = .eraser
        }
    }

    /// Pencil Pro squeeze: hold for eraser, release to return.
    func pencilSqueeze(began: Bool) {
        if began {
            if settings.selectedTool != .eraser {
                toolBeforeSqueeze = settings.selectedTool
                settings.selectedTool = .eraser
            }
        } else if let previous = toolBeforeSqueeze {
            settings.selectedTool = previous
            toolBeforeSqueeze = nil
        }
    }

    // MARK: Export

    func exportPDF() -> URL? {
        export(kind: .annotatedPDFAllPages)
    }

    func exportCustom(_ options: DocumentStore.ExportOptions) -> URL? {
        let url = store.exportCustom(item: item, ink: ink, options: options)
        if url == nil { errorMessage = store.errorMessage ?? "导出失败。" }
        return url
    }

    // MARK: Bookmarks & outline

    func toggleBookmarkCurrentPage() {
        if let index = ink.bookmarks.firstIndex(where: { $0.page == currentPage }) {
            ink.bookmarks.remove(at: index)
        } else {
            ink.bookmarks.append(PageBookmark(
                page: currentPage, title: "第 \(currentPage + 1) 页"))
            ink.bookmarks.sort { $0.page < $1.page }
        }
        persistInk()
    }

    func renameBookmark(_ bookmark: PageBookmark, title: String) {
        guard let index = ink.bookmarks.firstIndex(where: { $0.id == bookmark.id })
        else { return }
        ink.bookmarks[index].title = title
        persistInk()
    }

    func deleteBookmark(_ bookmark: PageBookmark) {
        ink.bookmarks.removeAll { $0.id == bookmark.id }
        persistInk()
    }

    func addOutlineItem(title: String, level: Int) {
        ink.outline.append(OutlineItem(page: currentPage, title: title, level: level))
        ink.outline.sort { $0.page < $1.page }
        persistInk()
    }

    func deleteOutlineItem(_ item: OutlineItem) {
        ink.outline.removeAll { $0.id == item.id }
        persistInk()
    }

    func export(kind: DocumentStore.ExportKind) -> URL? {
        let url = store.export(item: item, ink: ink, kind: kind, currentPage: currentPage)
        if url == nil {
            errorMessage = store.errorMessage ?? "导出失败。"
        }
        return url
    }
}
