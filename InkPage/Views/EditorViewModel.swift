import Foundation
import PDFKit
import QuartzCore
import Vision
import SwiftUI
import UIKit

/// Thread-safe cache of `CGPDFDocument` handles keyed by file URL + modification date
/// so thumbnail workers avoid re-opening and re-parsing the entire PDF for every page.
private final class PDFThumbnailDocumentCache {
    static let shared = PDFThumbnailDocumentCache()
    private struct Entry {
        let doc: CGPDFDocument
        let modDate: Date?
    }
    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]
    private var order: [URL] = []

    func document(for url: URL) -> CGPDFDocument? {
        let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        lock.lock()
        if let existing = entries[url], existing.modDate == modDate {
            lock.unlock()
            return existing.doc
        }
        lock.unlock()
        guard let opened = CGPDFDocument(url as CFURL) else { return nil }
        lock.lock()
        entries[url] = Entry(doc: opened, modDate: modDate)
        order.removeAll { $0 == url }
        order.append(url)
        while order.count > 4 {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        lock.unlock()
        return opened
    }

    func invalidate(url: URL) {
        lock.lock()
        entries.removeValue(forKey: url)
        order.removeAll { $0 == url }
        lock.unlock()
    }
}

/// High-frequency transient HUD state decoupled from EditorViewModel so pinch-zoom percentage
/// updates & gesture toasts never invalidate EditorWorkspaceView or canvas updateUIView passes.
final class ViewportHUDState: ObservableObject {
    @Published var zoomPercentage: Int = 100
    @Published var isShowingZoomBadge: Bool = false
    @Published var gestureToast: String? = nil
}

struct SelectionScaleEvent: Equatable {
    var token: Int
    var factor: Double
    var center: CGPoint
}

/// Live native PDF text selection state (Text tool tap/drag on PDF text, matching Screenshot 2).
struct ActivePDFTextSelection: Equatable {
    let pageIndex: Int
    var text: String
    var lineRects: [CGRect]      // page coordinates (top-left origin)
    var screenBounds: CGRect     // global window coordinates for floating action bar positioning
}

/// Selected existing PDF text highlight/markup (single finger tap on existing markup, matching Screenshot 1).
struct SelectedPDFMarkupState: Equatable {
    let pageIndex: Int
    let markupID: UUID
    var screenBounds: CGRect     // global window coordinates for floating recolor/delete pill
}

final class EditorViewModel: ObservableObject {
    let linkedPDFs = NSHashTable<PDFView>.weakObjects()
    @Published var activePDFTextSelection: ActivePDFTextSelection?
    @Published var selectedPDFMarkup: SelectedPDFMarkupState?
    @Published var item: LibraryItem
    /// Per-note view mode override (nil = follow global default, false = Seamless, true = Single Page).
    @Published var noteViewModeOverride: Bool? = nil

    var effectiveSinglePage: Bool {
        noteViewModeOverride ?? UserDefaults.standard.bool(forKey: "singlePage")
    }

    func setNoteSinglePage(_ singlePage: Bool) {
        noteViewModeOverride = singlePage
        UserDefaults.standard.set(singlePage, forKey: "noteViewSinglePage.\(item.id.uuidString)")
    }
    private var preservePreviewsOnNextDocumentSet = false
    private var preserveSessionOnNextDocumentSet = false
    @Published var document: PDFDocument? {
        didSet {
            if preserveSessionOnNextDocumentSet {
                preserveSessionOnNextDocumentSet = false
            } else {
                pageSession = UUID()
            }
            if preservePreviewsOnNextDocumentSet {
                preservePreviewsOnNextDocumentSet = false
            } else {
                pagePreviews.removeAllObjects()
            }
            searchThumbnails.removeAllObjects()
            searchGeneration += 1
        }
    }
    private(set) var pageSession = UUID()
    private final class PreviewEntry {
        let image: UIImage
        let revision: UInt64
        init(_ image: UIImage, revision: UInt64) {
            self.image = image
            self.revision = revision
        }
    }
    private final class WhiteboardDiskEntry {
        let image: UIImage
        let signature: String
        init(_ image: UIImage, signature: String) {
            self.image = image
            self.signature = signature
        }
    }
    private static let sharedWhiteboardPreviews: NSCache<NSString, WhiteboardDiskEntry> = {
        let cache = NSCache<NSString, WhiteboardDiskEntry>()
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 40
        return cache
    }()
    private static let sharedLayerThumbnails: NSCache<NSString, PreviewEntry> = {
        let cache = NSCache<NSString, PreviewEntry>()
        cache.totalCostLimit = 16 * 1024 * 1024
        cache.countLimit = 160
        return cache
    }()
    private let pagePreviews: NSCache<NSString, PreviewEntry> = {
        let cache = NSCache<NSString, PreviewEntry>()
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 140
        return cache
    }()
    private let layerThumbnails: NSCache<NSString, PreviewEntry> = {
        let cache = NSCache<NSString, PreviewEntry>()
        cache.totalCostLimit = 12 * 1024 * 1024
        cache.countLimit = 120
        return cache
    }()
    /// Tracks content revisions per stable `pageID` so pure page reorders keep cached thumbnails hot.
    private var globalPreviewRevision: UInt64 = 1
    private var pageIDPreviewRevisions: [UUID: UInt64] = [:]
    private let pdfIOQueue = DispatchQueue(label: "com.lou.inkpage.pdf.io", qos: .userInitiated)
    @Published var ink: DocumentInkData {
        didSet {
            counts = nil
            searchThumbnails.removeAllObjects()
            searchGeneration += 1
            recognizedPages.removeAll(keepingCapacity: true)
            visionPages.removeAll(keepingCapacity: true)
        }
    }
    private let searchThumbnails: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()
    private let thumbnailQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.lou.inkpage.search.preview"
        q.qualityOfService = .utility
        q.maxConcurrentOperationCount = 3
        return q
    }()
    private var counts: [UUID: Int]?
    private(set) var searchGeneration = 0
    private var recognizedPages: [Int: [SearchHit]] = [:]
    var visionPages: [Int: [SearchHit]] = [:]

    @Published var settings: ToolSettings {
        didSet {
            if oldValue.selectedTool != settings.selectedTool {
                if settings.selectedTool == .eraser { toolBeforeEraser = oldValue.selectedTool }
                if settings.selectedTool != .lasso && (selection != nil || selectionCanvas?.selection != nil) {
                    clearSelection()
                }
                if showTextEditor {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
                trace.add("tool", settings.selectedTool.rawValue, currentPage)
            }
            if oldValue.highlighterStacking != settings.highlighterStacking
                || oldValue.highlighterBlendMode != settings.highlighterBlendMode {
                bumpAllPageRevisions()
                inkVersion += 1
            }
            if !isSyncingSettings {
                settings.saveToDefaults()
                onSettingsChanged?(settings)
            }
        }
    }
    @Published var currentPage: Int = 0
    @Published var pageCount: Int = 1
    @Published var pageIDs: [UUID] = []

    func pageID(for index: Int) -> UUID {
        if index >= 0 && index < pageIDs.count { return pageIDs[index] }
        return UUID()
    }

    func pageIndex(for id: UUID) -> Int? {
        pageIDs.firstIndex(of: id)
    }

    func deletePage(withID id: UUID) {
        guard let idx = pageIndex(for: id) else { return }
        deletePage(at: idx)
    }

    func clearPage(withID id: UUID) {
        guard let idx = pageIndex(for: id) else { return }
        clearPage(at: idx)
    }

    func duplicatePage(withID id: UUID) {
        guard let idx = pageIndex(for: id) else { return }
        duplicatePage(at: idx)
    }

    func insertBlankPage(afterID id: UUID) {
        guard let idx = pageIndex(for: id) else { return }
        insertBlankPage(after: idx)
    }

    func movePage(withID id: UUID, offset: Int) {
        guard let idx = pageIndex(for: id) else { return }
        let dest = idx + offset
        guard dest >= 0, dest < pageCount else { return }
        movePage(from: idx, to: dest)
    }

    func toggleBookmark(pageID id: UUID) {
        guard let idx = pageIndex(for: id) else { return }
        toggleBookmark(page: idx)
    }

    private func syncPageIDs(to count: Int) {
        let target = max(1, count)
        if pageIDs.count < target {
            pageIDs.append(contentsOf: (0..<(target - pageIDs.count)).map { _ in UUID() })
        } else if pageIDs.count > target {
            pageIDs.removeLast(pageIDs.count - target)
        }
    }
    @Published var inkVersion: Int = 0
    /// Flips to `true` as soon as the user puts pen/finger down to write on a freshly opened empty notebook,
    /// triggering the gentle fade-out of the Notability-style bottom quick-template strip.
    @Published var hasStartedWritingOnCanvas: Bool = false

    func markCanvasWritingStarted() {
        if !hasStartedWritingOnCanvas {
            hasStartedWritingOnCanvas = true
        }
    }

    var shouldShowQuickTemplateStrip: Bool {
        false
    }

    @discardableResult
    func convertQuickNoteToWhiteboard() -> Bool {
        guard item.isNotebook, !item.isWhiteboard else { return false }
        guard let converted = store.convertEmptyNoteToWhiteboard(item) else { return false }
        clearSelection()
        document = nil
        item = converted
        pageCount = 1
        currentPage = 0
        ink = store.loadInk(for: converted)
        hasStartedWritingOnCanvas = true
        bumpAllPageRevisions()
        inkVersion += 1
        return true
    }
    @Published var requestedPage: Int?
    @Published var requestedFocusPage: Int?
    @Published var requestedFocusRect: CGRect?
    @Published var errorMessage: String?
    @Published var noticeMessage: String?
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var selection: LassoSelection?
    weak var selectionCanvas: InkCanvasView?
    @Published var isSelectionToolbarVisible: Bool = false
    @Published var selectionClearToken: Int = 0
    @Published var selectionScaleEvent: SelectionScaleEvent?
    @Published var editingText: TextAnnotation?
    @Published var editingTextPage: Int = 0
    @Published var pendingTextPoint: CGPoint?
    @Published var showTextEditor = false
    @Published var replayAudio: AudioService?

    // Decoupled high-frequency HUD state (zoom badge + gesture toast) so zooming never triggers canvas updateUIView.
    let hud = ViewportHUDState()
    var zoomPercentage: Int { hud.zoomPercentage }
    var isShowingZoomBadge: Bool { hud.isShowingZoomBadge }
    var gestureToast: String? { hud.gestureToast }
    @Published var zoomResetToken: Int = 0
    @Published var focusToken = 0
    @Published var switchToken = 0
    private var gestureToastWorkItem: DispatchWorkItem?

    /// O(1) monotonic revision counters per page so canvases never run O(N*M) deep PageContent equality checks!
    private var globalContentRevision: UInt64 = 1
    private var pageRevisions: [Int: UInt64] = [:]

    func pageRevision(for page: Int) -> UInt64 {
        (globalContentRevision << 32) | (pageRevisions[page] ?? 0)
    }

    func previewRevision(for page: Int) -> UInt64 {
        let id = pageID(for: page)
        return (globalPreviewRevision << 32) | (pageIDPreviewRevisions[id] ?? 0)
    }

    @discardableResult
    private func bumpPageRevision(_ page: Int, bumpPreview: Bool = true) -> UInt64 {
        let next = (pageRevisions[page] ?? 0) &+ 1
        pageRevisions[page] = next
        if bumpPreview && page >= 0 && page < pageIDs.count {
            let id = pageIDs[page]
            pageIDPreviewRevisions[id] = (pageIDPreviewRevisions[id] ?? 0) &+ 1
        }
        return (globalContentRevision << 32) | next
    }

    private func bumpAllPageRevisions(preservePreviewRevisions: Bool = false) {
        globalContentRevision &+= 1
        if !preservePreviewRevisions {
            globalPreviewRevision &+= 1
        }
    }

    /// Current visible world rect of an infinite whiteboard, used when placing inserted images.
    var whiteboardViewportRect: CGRect = CGRect(x: -400, y: -300, width: 800, height: 600)

    /// Hook used in dual-note split view to keep shared tool settings synchronized across panes.
    var onSettingsChanged: ((ToolSettings) -> Void)?
    private var isSyncingSettings = false

    let trace = NoteTrace()
    private func traceMutation(_ name: String = #function) -> () -> Void {
        let revision = inkVersion
        let page = currentPage
        let operation = trace.add(name, "begin", page)
        return { [self] in
            let result = inkVersion == revision ? "unchanged" : "updated"
            trace.add(name, "#\(operation) \(result) revision=\(inkVersion)", page)
        }
    }
    var diagnosticPDF: URL? { item.isWhiteboard ? nil : store.pdfURL(for: item) }
    let store: DocumentStore
    private struct UndoEntry {
        let id: UUID = UUID()
        let ink: DocumentInkData
        var pdfData: Data?
        let pageIDs: [UUID]?
        let targetPage: Int?
    }
    private var undoStack: [UndoEntry] = []
    private var redoStack: [UndoEntry] = []
    private var toolBeforeEraser: ToolKind?
    private var toolBeforeSqueeze: ToolKind?
    private var isCanvasTouchActive = false
    private var pendingSqueezeRestore = false
    private var zoomHideWorkItem: DispatchWorkItem?
    @Published private(set) var isLoadingInk: Bool = false
    private var scaleTokenCounter = 0

    init(item: LibraryItem, store: DocumentStore) {
        let loadStart = CACurrentMediaTime()
        self.item = item
        self.store = store
        let viewKey = "noteViewSinglePage.\(item.id.uuidString)"
        if UserDefaults.standard.object(forKey: viewKey) != nil {
            self.noteViewModeOverride = UserDefaults.standard.bool(forKey: viewKey)
        }
        let loadedDocument = item.isWhiteboard ? nil : store.loadDocument(for: item)
        self.document = loadedDocument

        let initialCount = item.isWhiteboard ? 1 : (loadedDocument?.pageCount ?? item.pageCount)
        self.pageCount = initialCount
        self.pageIDs = (0..<max(1, initialCount)).map { _ in UUID() }
        self.settings = ToolSettings.loadFromDefaults()

        // Fast path: RAM-cached or compact ink.json (<= 320 KB) loads synchronously (< 5 ms) for zero pop-in.
        // Heavy cold-opened notes (> 320 KB) decode off the main thread so the navigation transition starts immediately!
        if let cached = store.cachedInkIfCurrent(for: item) {
            self.ink = cached
        } else if store.inkFileSize(for: item) <= 320 * 1024 {
            self.ink = store.loadInk(for: item)
        } else {
            self.ink = DocumentInkData()
            self.isLoadingInk = true
            let itemCopy = item
            let storeRef = store
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let decoded = storeRef.loadInk(for: itemCopy)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.item.id == itemCopy.id else { return }
                    let existingOutline = self.ink.outline
                    var merged = decoded
                    if merged.outline.isEmpty && !existingOutline.isEmpty {
                        merged.outline = existingOutline
                    }
                    self.ink = merged
                    self.isLoadingInk = false
                    self.bumpAllPageRevisions()
                    self.inkVersion += 1
                }
            }
        }

        // Never walk potentially huge PDF TOC outlines synchronously on the main thread during note open.
        if !item.isWhiteboard, let loadedDocument, self.ink.outline.isEmpty {
            let itemID = item.id
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let pdfOutline = DocumentStore.extractOutline(from: loadedDocument)
                guard !pdfOutline.isEmpty else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.item.id == itemID, self.ink.outline.isEmpty else { return }
                    self.ink.outline = pdfOutline
                }
            }
        }

        let loadMS = Int((CACurrentMediaTime() - loadStart) * 1000)
        let fType = item.isWhiteboard ? "whiteboard" : (item.isNotebook ? "notebook" : "pdf")
        let metricName = item.isWhiteboard ? "whiteboard_init_load" : "note_init_load"
        let pageTotal = initialCount
        Task { @MainActor in
            InkDiagnostics.shared.updateEnvironment(
                screen: item.isWhiteboard ? "editor_whiteboard" : "editor_note",
                fileType: fType,
                operationState: "editing"
            )
            InkDiagnostics.shared.recordPerformanceMetric(metricName, durationMS: loadMS, detail: "fileType=\(fType) pages=\(pageTotal)")
        }
    }

    func receiveSyncedSettings(_ newSettings: ToolSettings) {
        guard settings != newSettings else { return }
        isSyncingSettings = true
        settings = newSettings
        isSyncingSettings = false
    }

    // MARK: Zoom indicator

    private var zoomBadgeUpdate: TimeInterval = 0
    private var latestZoom = 100
    func reportZoomChanged(percentage: Int, interactive: Bool) {
        let clamped = max(10, min(999, percentage))
        latestZoom = clamped
        let now = ProcessInfo.processInfo.systemUptime
        if interactive && hud.isShowingZoomBadge && now - zoomBadgeUpdate < 0.06 { return }
        zoomBadgeUpdate = now
        if hud.zoomPercentage != clamped {
            trace.add("zoom", String(clamped), currentPage)
            hud.zoomPercentage = clamped
        }
        guard interactive else { return }
        if !hud.isShowingZoomBadge {
            withAnimation(.easeOut(duration: 0.16)) {
                hud.isShowingZoomBadge = true
            }
        }
        zoomHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.28)) {
                if let self {
                    self.hud.zoomPercentage = self.latestZoom
                    self.hud.isShowingZoomBadge = false
                }
            }
        }
        zoomHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    func resetZoom() {
        zoomResetToken += 1
    }

    // MARK: Active touch tracking (prevents premature squeeze-eraser exit)

    func setCanvasTouchActive(_ active: Bool) {
        isCanvasTouchActive = active
        if !active && waitingForIdle { scheduleSave() }
        if !active && pendingSqueezeRestore {
            pendingSqueezeRestore = false
            if let previous = toolBeforeSqueeze {
                settings.selectedTool = previous
                toolBeforeSqueeze = nil
            }
        }
    }

    // MARK: Ink mutation + undo

    private var maxUndoDepth: Int {
        let totalStrokes = ink.pages.values.reduce(0) { $0 + $1.count }
        if totalStrokes >= 3000 { return 18 }
        if totalStrokes >= 1200 { return 30 }
        return 60
    }

    private func snapshotForUndo() {
        undoStack.append(UndoEntry(ink: ink, pdfData: nil, pageIDs: nil, targetPage: nil))
        let limit = maxUndoDepth
        while undoStack.count > limit { undoStack.removeFirst() }
        redoStack.removeAll()
        updateUndoFlags()
    }

    private func snapshotPageOperationForUndo(targetPage: Int, originalData: Data? = nil) {
        flushPendingPDFWrites()
        let pdfData = originalData ?? (item.isWhiteboard ? nil : (try? Data(contentsOf: store.pdfURL(for: item))))
        undoStack.append(UndoEntry(ink: ink, pdfData: pdfData, pageIDs: pageIDs, targetPage: targetPage))
        // Keep at most 6 heavy PDF-bearing page snapshots in memory.
        var pdfSnapshots = 0
        for i in stride(from: undoStack.count - 1, through: 0, by: -1) where undoStack[i].pdfData != nil {
            pdfSnapshots += 1
            if pdfSnapshots > 6 {
                undoStack.removeSubrange(0...i)
                break
            }
        }
        let limit = maxUndoDepth
        while undoStack.count > limit { undoStack.removeFirst() }
        redoStack.removeAll()
        updateUndoFlags()
    }

    private func updateUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    private var pendingSave: DispatchWorkItem?
    private var saveRevision = 0
    private let saveRevisionLock = NSLock()
    private var latestSaveRevision = 0
    private var waitingForIdle = false
    private let encodingQueue = DispatchQueue(label: "com.lou.inkpage.sidecar", qos: .utility)

    @discardableResult
    private func bumpSaveRevision() -> Int {
        saveRevision += 1
        let rev = saveRevision
        saveRevisionLock.lock()
        latestSaveRevision = rev
        saveRevisionLock.unlock()
        return rev
    }

    private func isSaveRevisionCurrent(_ rev: Int) -> Bool {
        saveRevisionLock.lock()
        let cur = (latestSaveRevision == rev)
        saveRevisionLock.unlock()
        return cur
    }
    /// Accumulates world-space bounds modified during the current whiteboard editing session.
    /// Remains `.null` when the user only views/pans without editing, preserving the prior edit rect.
    private var sessionEditedWorldRect: CGRect = .null

    private func recordWhiteboardEditedRect(_ rect: CGRect) {
        guard item.isWhiteboard, !rect.isNull, !rect.isInfinite,
              rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite else { return }
        if sessionEditedWorldRect.isNull {
            sessionEditedWorldRect = rect
        } else {
            let combined = sessionEditedWorldRect.union(rect)
            // If the user panned far away on a huge whiteboard, refocus the thumbnail window
            // onto the newly edited cluster instead of zooming out over a giant empty expanse.
            if combined.width > 1350 || combined.height > 1100 {
                sessionEditedWorldRect = rect
            } else {
                sessionEditedWorldRect = combined
            }
        }
        ink.lastEditedWorldRect = sessionEditedWorldRect
    }

    private func recordWhiteboardDiff(before: PageContent, after: PageContent) {
        guard item.isWhiteboard else { return }
        if after.isEmpty {
            sessionEditedWorldRect = .null
            ink.lastEditedWorldRect = nil
            return
        }
        var activeDelta = CGRect.null
        var removedDelta = CGRect.null

        let oldStrokes = Dictionary(uniqueKeysWithValues: before.strokes.map { ($0.id, $0) })
        let newStrokeIDs = Set(after.strokes.map(\.id))
        for s in after.strokes {
            if oldStrokes[s.id] != s {
                activeDelta = activeDelta.union(InkGeometry.strokeBounds(s))
            }
        }
        for s in before.strokes where !newStrokeIDs.contains(s.id) {
            removedDelta = removedDelta.union(InkGeometry.strokeBounds(s))
        }

        let oldTexts = Dictionary(uniqueKeysWithValues: before.texts.map { ($0.id, $0) })
        let newTextIDs = Set(after.texts.map(\.id))
        for t in after.texts {
            if oldTexts[t.id] != t {
                activeDelta = activeDelta.union(StrokeRenderer.actualTextRect(t))
            }
        }
        for t in before.texts where !newTextIDs.contains(t.id) {
            removedDelta = removedDelta.union(StrokeRenderer.actualTextRect(t))
        }

        let oldImages = Dictionary(uniqueKeysWithValues: before.images.map { ($0.id, $0) })
        let newImageIDs = Set(after.images.map(\.id))
        for img in after.images {
            if oldImages[img.id] != img {
                let r = CGRect(x: img.x, y: img.y, width: img.width, height: img.height)
                activeDelta = activeDelta.union(StrokeRenderer.rotatedBounds(r, img.rotation))
            }
        }
        for img in before.images where !newImageIDs.contains(img.id) {
            let r = CGRect(x: img.x, y: img.y, width: img.width, height: img.height)
            removedDelta = removedDelta.union(StrokeRenderer.rotatedBounds(r, img.rotation))
        }

        let oldTapes = Dictionary(uniqueKeysWithValues: before.tapes.map { ($0.id, $0) })
        let newTapeIDs = Set(after.tapes.map(\.id))
        for tp in after.tapes {
            if oldTapes[tp.id] != tp {
                let r = InkGeometry.bounds(of: tp.points.map(\.cgPoint)).insetBy(dx: -tp.width / 2, dy: -tp.width / 2)
                activeDelta = activeDelta.union(r)
            }
        }
        for tp in before.tapes where !newTapeIDs.contains(tp.id) {
            let r = InkGeometry.bounds(of: tp.points.map(\.cgPoint)).insetBy(dx: -tp.width / 2, dy: -tp.width / 2)
            removedDelta = removedDelta.union(r)
        }

        // Prefer added/moved/modified bounds; fall back to erased/deleted bounds for pure erase/delete ops.
        let delta = !activeDelta.isNull ? activeDelta : removedDelta
        if !delta.isNull {
            recordWhiteboardEditedRect(delta)
        }
    }

    func flushPendingSave() {
        guard !isLoadingInk else { return }
        if pendingSave != nil { persistInk() }
    }

    private func scheduleSave() {
        guard !isLoadingInk else { return }
        waitingForIdle = false
        pendingSave?.cancel()
        let revision = bumpSaveRevision()
        // Adaptive save debounce: avoid hammering JSONEncoder + 25MB+ flash writes between consecutive
        // strokes on dense notes (lifecycle `flushPendingSave()` still flushes synchronously on exit/background).
        let totalStrokes = ink.pages.values.reduce(0) { $0 + $1.count }
        let debounceDelay: TimeInterval = totalStrokes >= 2000 ? 2.5 : (totalStrokes >= 600 ? 1.2 : 0.35)
        let work = DispatchWorkItem { [self] in
            guard revision == saveRevision else { return }
            if isCanvasTouchActive {
                waitingForIdle = true
                return
            }
            let snapshot = ink
            let destination = store.inkURL(for: item)
            let staged = destination.deletingLastPathComponent().appendingPathComponent(".save-" + UUID().uuidString)
            encodingQueue.async { [self] in
                let writeResult: Result<Bool, Error> = autoreleasepool {
                    do {
                        let data = try JSONEncoder().encode(snapshot)
                        guard self.isSaveRevisionCurrent(revision) else { return .success(false) }
                        try data.write(to: staged)
                        guard self.isSaveRevisionCurrent(revision) else {
                            try? FileManager.default.removeItem(at: staged)
                            return .success(false)
                        }
                        if FileManager.default.fileExists(atPath: destination.path) {
                            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
                        } else {
                            try FileManager.default.moveItem(at: staged, to: destination)
                        }
                        return .success(true)
                    } catch {
                        try? FileManager.default.removeItem(at: staged)
                        return .failure(error)
                    }
                }
                DispatchQueue.main.async { [self] in
                    guard revision == saveRevision else { return }
                    pendingSave = nil
                    switch writeResult {
                    case .success(let committed):
                        guard committed else { return }
                        store.cacheInkInMemory(snapshot, for: item)
                        if !isCanvasTouchActive {
                            store.touch(item, pageCount: pageCount)
                        }
                        trace.add("persist", "ok", currentPage)
                    case .failure(let error):
                        trace.add("persist", error.localizedDescription, currentPage)
                        errorMessage = L10nFormat("保存批注失败：%@", error.localizedDescription)
                    }
                }
            }
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounceDelay, execute: work)
    }

    private func persistInk() {
        guard !isLoadingInk else { return }
        waitingForIdle = false
        _ = bumpSaveRevision()
        pendingSave?.cancel()
        pendingSave = nil
        do {
            try store.saveInk(ink, for: item)
            store.touch(item, pageCount: pageCount)
            trace.add("persist", "ok", currentPage)
        } catch {
            trace.add("persist", error.localizedDescription, currentPage)
            errorMessage = L10nFormat("保存批注失败：%@", error.localizedDescription)
        }
    }

    @discardableResult
    func addStroke(page: Int, stroke: InkStroke) -> UInt64 {
        if !item.isWhiteboard && page >= 0 && page < pageCount && currentPage != page {
            pageChanged(to: page)
        }
        snapshotForUndo()
        var stroke = stroke
        if stroke.layerID == nil { stroke.layerID = ink.activeLayer.id }
        if stroke.tiltShading == nil { stroke.tiltShading = settings.tiltShading }
        if stroke.minWidthFactor == nil { stroke.minWidthFactor = settings.minWidthFactor }
        var strokes = ink.strokes(for: page)
        strokes.append(stroke)
        ink.setStrokes(strokes, for: page)
        if item.isWhiteboard && page == 0 {
            recordWhiteboardEditedRect(InkGeometry.strokeBounds(stroke))
        }
        trace.add("stroke", "committed", page, stroke: stroke)
        let rev = bumpPageRevision(page)
        inkVersion += 1
        scheduleSave()
        return rev
    }

    func addStrokesAcrossPages(_ entries: [(Int, InkStroke)]) {
        guard !entries.isEmpty else { return }
        snapshotForUndo()
        for (page, rawStroke) in entries {
            var stroke = rawStroke
            if stroke.layerID == nil { stroke.layerID = ink.activeLayer.id }
            if stroke.tiltShading == nil { stroke.tiltShading = settings.tiltShading }
            if stroke.minWidthFactor == nil { stroke.minWidthFactor = settings.minWidthFactor }
            var strokes = ink.strokes(for: page)
            strokes.append(stroke)
            ink.setStrokes(strokes, for: page)
            if item.isWhiteboard && page == 0 {
                recordWhiteboardEditedRect(InkGeometry.strokeBounds(stroke))
            }
            trace.add("stroke", "committed", page, stroke: stroke)
            _ = bumpPageRevision(page)
        }
        inkVersion += 1
        scheduleSave()
    }

    func extendAfterWriting(_ page:Int, session:UUID) {
        guard !item.isWhiteboard, pageSession == session, page == pageCount-1,
              UserDefaults.standard.object(forKey:"autoExtendPages") as? Bool ?? true else { return }
        if isCanvasTouchActive {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.15) { [weak self] in
                self?.extendAfterWriting(page,session:session)
            }
            return
        }
        insertBlankPage(after:page,automatic:true)
    }

    func eraseBegan(page: Int) {
        if !item.isWhiteboard && page >= 0 && page < pageCount && currentPage != page {
            pageChanged(to: page)
        }
        snapshotForUndo()
    }

    @discardableResult
    func eraseEnded(page: Int, content: PageContent) -> UInt64 {
        if UserDefaults.standard.bool(forKey:"autoReturnPen"), settings.selectedTool == .eraser, toolBeforeSqueeze == nil {
            settings.selectedTool = toolBeforeEraser ?? .aeroPen
        }
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let before = item.isWhiteboard && page == 0 ? ink.content(for: 0) : nil
        ink.setContent(content, for: page)
        if let before { recordWhiteboardDiff(before: before, after: content) }
        let rev = bumpPageRevision(page)
        inkVersion += 1
        scheduleSave()
        return rev
    }

    func clearCurrentPage() {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        snapshotForUndo()
        var content = ink.content(for: currentPage)
        content.strokes.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.texts.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.images.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.tapes.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.pdfMarkups.removeAll { ink.isEditable(layerID: $0.layerID) }
        ink.setContent(content, for: currentPage)
        if selectedPDFMarkup?.pageIndex == currentPage {
            selectedPDFMarkup = nil
        }
        if item.isWhiteboard && currentPage == 0 && content.isEmpty {
            sessionEditedWorldRect = .null
            ink.lastEditedWorldRect = nil
        }
        selection = nil
        isSelectionToolbarVisible = false
        selectionClearToken += 1
        _ = bumpPageRevision(currentPage)
        inkVersion += 1
        persistInk()
    }

    func setTemplate(_ template: PageTemplate) {
        var style = ink.documentPaperStyle
        style.template = template
        if template != .custom { style.customTemplateID = nil }
        setPaperStyle(style, forPage: nil)
    }

    func paperStyleForPicker(_ index: Int) -> PaperStyle {
        var style = ink.effectivePaperStyle(for: index)
        guard item.isNotebook, let size = document?.page(at: index)?.bounds(for: .cropBox).size else { return style }
        style.landscape = size.width > size.height
        for name in PaperStyle.sizes {
            var candidate = style
            candidate.sheetSize = name
            if abs(candidate.pageDimensions.width - size.width) < 1,
               abs(candidate.pageDimensions.height - size.height) < 1 { return candidate }
        }
        return style
    }

    func resizePaper(_ style: PaperStyle, forPage page: Int?) {
        guard item.isNotebook, !item.isWhiteboard, let source = document,
              let updated = store.loadDocument(for: item), updated.pageCount == source.pageCount else {
            errorMessage = L10n("无法读取笔记页面。")
            return
        }
        let target = style.pageDimensions
        var revised = ink
        for index in 0..<source.pageCount where page == nil || page == index {
            guard let original = source.page(at: index) else { errorMessage = L10n("无法读取原页面。"); return }
            let old = original.bounds(for: .cropBox).size
            if old == target { continue }
            guard old.width > 0, old.height > 0, original.annotations.isEmpty else {
                errorMessage = L10n("页面尺寸无效或含原生 PDF 批注，已取消调整以保留原内容。")
                return
            }
            let scale = min(target.width / old.width, target.height / old.height)
            let dx = (target.width - old.width * scale) / 2
            let dy = (target.height - old.height * scale) / 2
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: dx, ty: dy)
            var content = revised.content(for: index)
            content.transformAll(by: transform, scale: Double(scale), angle: 0)
            for n in content.pdfMarkups.indices {
                content.pdfMarkups[n].rects = content.pdfMarkups[n].rects.map { $0.applying(transform) }
            }
            revised.setContent(content, for: index)
            let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: target), format: AuthorInfo.pdfFormat(title: item.title))
            let data = renderer.pdfData { output in
                output.beginPage()
                let cg = output.cgContext
                cg.translateBy(x: dx, y: target.height - dy)
                cg.scaleBy(x: scale, y: -scale)
                original.draw(with: .cropBox, to: cg)
            }
            guard let replacement = PDFDocument(data: data)?.page(at: 0) else {
                errorMessage = L10n("生成新页面失败。")
                return
            }
            updated.removePage(at: index)
            updated.insert(replacement, at: index)
        }
        revised.setPaperStyle(style, for: page)
        let url = store.pdfURL(for: item)
        guard let data = updated.dataRepresentation(), let previous = try? Data(contentsOf: url) else {
            errorMessage = L10n("无法保存新尺寸。")
            return
        }
        do {
            try data.write(to: url, options: .atomic)
            do { try store.saveInk(revised, for: item) }
            catch {
                try previous.write(to: url, options: .atomic)
                throw error
            }
        } catch {
            errorMessage = L10nFormat("调整纸张失败：%@", error.localizedDescription)
            return
        }
        snapshotPageOperationForUndo(targetPage: page ?? currentPage, originalData: previous)
        waitingForIdle = false
        saveRevision += 1
        pendingSave?.cancel()
        pendingSave = nil
        selection = nil
        isSelectionToolbarVisible = false
        selectionClearToken += 1
        ink = revised
        document = updated
        bumpAllPageRevisions()
        inkVersion += 1
        store.touch(item, pageCount: pageCount)
        goToPage(page ?? currentPage)
    }

    func setPaperStyle(_ style: PaperStyle, forPage page: Int?) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        snapshotForUndo()
        ink.setPaperStyle(style, for: page)
        if let page {
            _ = bumpPageRevision(page)
        } else {
            bumpAllPageRevisions()
        }
        inkVersion += 1
        persistInk()
    }

    func clearPaperStyleOverride(for page: Int) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        snapshotForUndo()
        ink.pagePaperStyles.removeValue(forKey: String(page))
        _ = bumpPageRevision(page)
        inkVersion += 1
        persistInk()
    }

    func setTags(_ tags: [String], for page: Int) {
        ink.setTags(tags, for: page)
        inkVersion += 1
        persistInk()
    }

    func addCustomLink(page: Int, rect: CGRect, label: String, target: InkLinkTarget, colorHex: String = "#0A5CFF", showBorder: Bool = true) {
        snapshotForUndo()
        var current = ink.content(for: page)
        let link = InkLinkAnnotation(
            rect: rect,
            label: label,
            target: target,
            colorHex: colorHex,
            showBorder: showBorder,
            layerID: ink.activeLayer.id
        )
        current.links.append(link)
        ink.setContent(current, for: page)
        bumpPageRevision(page)
        inkVersion += 1
        persistInk()
    }

    func deleteCustomLink(page: Int, id: UUID) {
        var current = ink.content(for: page)
        guard current.links.contains(where: { $0.id == id }) else { return }
        snapshotForUndo()
        current.links.removeAll { $0.id == id }
        ink.setContent(current, for: page)
        bumpPageRevision(page)
        inkVersion += 1
        persistInk()
    }

    @MainActor
    func navigateToLinkTarget(_ target: InkLinkTarget, fromPage: Int) {
        switch target {
        case .page(let targetIdx):
            let clamped = min(max(0, targetIdx), max(0, pageCount - 1))
            if clamped != fromPage {
                LinkNavigationCoordinator.shared.recordJump(
                    fromNoteID: item.id,
                    title: item.title,
                    page: fromPage,
                    isCrossNote: false
                )
            }
            goToPage(clamped)
        case .note(let noteID, let pageIdx, let title):
            if noteID == item.id {
                navigateToLinkTarget(.page(pageIdx), fromPage: fromPage)
                return
            }
            LinkNavigationCoordinator.shared.recordJump(
                fromNoteID: item.id,
                title: item.title,
                page: fromPage,
                isCrossNote: true
            )
            LinkNavigationCoordinator.shared.requestCrossNoteJump(
                noteID: noteID,
                pageIndex: pageIdx,
                title: title
            )
        case .url(let raw):
            let normalized = raw.contains("://") ? raw : "https://\(raw)"
            if let url = URL(string: normalized) {
                UIApplication.shared.open(url)
            }
        }
    }

    private func changedPageIndices(from oldInk: DocumentInkData, to newInk: DocumentInkData) -> Set<Int>? {
        if oldInk.template != newInk.template
            || oldInk.paperStyle != newInk.paperStyle
            || oldInk.layers != newInk.layers {
            return nil
        }
        var changed = Set<Int>()
        func collect<T: Equatable>(_ a: [String: T], _ b: [String: T]) {
            for k in Set(a.keys).union(b.keys) where a[k] != b[k] {
                if let idx = Int(k) { changed.insert(idx) }
            }
        }
        collect(oldInk.pages, newInk.pages)
        collect(oldInk.textPages, newInk.textPages)
        collect(oldInk.imagePages, newInk.imagePages)
        collect(oldInk.tapePages, newInk.tapePages)
        collect(oldInk.markupPages, newInk.markupPages)
        collect(oldInk.linkPages, newInk.linkPages)
        collect(oldInk.pagePaperStyles, newInk.pagePaperStyles)
        return changed
    }

    private func restoreSnapshot(_ entry: UndoEntry) {
        if let pdfData = entry.pdfData, !item.isWhiteboard {
            flushPendingPDFWrites()
            let pdfURL = store.pdfURL(for: item)
            do {
                try pdfData.write(to: pdfURL, options: .atomic)
                if let restoredDoc = PDFDocument(url: pdfURL) {
                    document = restoredDoc
                    pageCount = restoredDoc.pageCount
                    item.pageCount = restoredDoc.pageCount
                    if let savedIDs = entry.pageIDs, savedIDs.count == restoredDoc.pageCount {
                        pageIDs = savedIDs
                    } else {
                        syncPageIDs(to: restoredDoc.pageCount)
                    }
                }
            } catch {
                errorMessage = L10nFormat("恢复页面失败：%@", error.localizedDescription)
            }
        }
        let previousInk = ink
        ink = entry.ink
        selection = nil
        isSelectionToolbarVisible = false
        selectionClearToken += 1
        if entry.pdfData != nil {
            bumpAllPageRevisions()
        } else if let changed = changedPageIndices(from: previousInk, to: entry.ink) {
            for p in changed { _ = bumpPageRevision(p) }
        } else {
            bumpAllPageRevisions()
        }
        inkVersion += 1
        updateUndoFlags()
        if entry.pdfData != nil {
            persistInk()
        } else {
            scheduleSave()
        }
        if entry.pdfData != nil, let target = entry.targetPage {
            goToPage(min(max(target, 0), max(pageCount - 1, 0)))
        }
    }

    private func flushPendingPDFWrites() {
        pdfIOQueue.sync {}
    }

    func undo() {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let previous = undoStack.popLast() else { return }
        let needsPDFSync = previous.pdfData != nil && !item.isWhiteboard
        if needsPDFSync { flushPendingPDFWrites() }
        let redoPDF = needsPDFSync
            ? (try? Data(contentsOf: store.pdfURL(for: item)))
            : nil
        redoStack.append(UndoEntry(
            ink: ink,
            pdfData: redoPDF,
            pageIDs: redoPDF != nil ? pageIDs : nil,
            targetPage: redoPDF != nil ? currentPage : nil
        ))
        restoreSnapshot(previous)
    }

    func redo() {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let next = redoStack.popLast() else { return }
        let needsPDFSync = next.pdfData != nil && !item.isWhiteboard
        if needsPDFSync { flushPendingPDFWrites() }
        let undoPDF = needsPDFSync
            ? (try? Data(contentsOf: store.pdfURL(for: item)))
            : nil
        undoStack.append(UndoEntry(
            ink: ink,
            pdfData: undoPDF,
            pageIDs: undoPDF != nil ? pageIDs : nil,
            targetPage: undoPDF != nil ? currentPage : nil
        ))
        restoreSnapshot(next)
    }

    /// Notability 2-finger tap Undo with brief non-intrusive toast.
    func performGestureUndo() {
        guard settings.twoFingerUndoEnabled, canUndo else { return }
        undo()
        showGestureToast(L10n("已撤销"))
    }

    /// Notability 3-finger tap Redo with brief non-intrusive toast.
    func performGestureRedo() {
        guard settings.twoFingerUndoEnabled, canRedo else { return }
        redo()
        showGestureToast(L10n("已重做"))
    }

    func showGestureToast(_ message: String) {
        gestureToastWorkItem?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            hud.gestureToast = message
        }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.25)) {
                self?.hud.gestureToast = nil
            }
        }
        gestureToastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: work)
    }

    // MARK: Pages

    /// Page indicator only appears while scrolling the note, then fades out 5s after scrolling stops.
    /// Any further scroll or active page-jump input continuously cancels/resets the 5s timer.
    @Published var isPageIndicatorVisible: Bool = false
    private var isUserScrollingNote: Bool = false
    private var isEditingPageJump: Bool = false
    private var pageIndicatorHideWorkItem: DispatchWorkItem?

    func noteDidScroll(isActivelyScrolling: Bool) {
        if isActivelyScrolling {
            pageIndicatorHideWorkItem?.cancel()
            pageIndicatorHideWorkItem = nil
            isUserScrollingNote = true
            if !isPageIndicatorVisible {
                isPageIndicatorVisible = true
            }
        } else {
            isUserScrollingNote = false
            if isPageIndicatorVisible && !isEditingPageJump {
                schedulePageIndicatorAutoHide(delay: 5.0)
            }
        }
    }

    func setPageJumpEditing(_ editing: Bool) {
        isEditingPageJump = editing
        pageIndicatorHideWorkItem?.cancel()
        pageIndicatorHideWorkItem = nil
        if editing {
            if !isPageIndicatorVisible {
                isPageIndicatorVisible = true
            }
        } else if isPageIndicatorVisible && !isUserScrollingNote {
            schedulePageIndicatorAutoHide(delay: 5.0)
        }
    }

    func keepPageIndicatorAlive() {
        pageIndicatorHideWorkItem?.cancel()
        pageIndicatorHideWorkItem = nil
        if !isPageIndicatorVisible {
            isPageIndicatorVisible = true
        }
        if !isEditingPageJump && !isUserScrollingNote {
            schedulePageIndicatorAutoHide(delay: 5.0)
        }
    }

    private func schedulePageIndicatorAutoHide(delay: TimeInterval = 5.0) {
        pageIndicatorHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.isUserScrollingNote, !self.isEditingPageJump else { return }
            self.isPageIndicatorVisible = false
        }
        pageIndicatorHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func pageChanged(to index: Int) {
        if index != currentPage {
            trace.add("pageChanged", "visible", index)
            currentPage = index
        }
    }

    func goToPage(_ index: Int) {
        let clamped = min(max(index, 0), max(pageCount - 1, 0))
        trace.add("goToPage", "requested", clamped)
        requestedPage = clamped
        currentPage = clamped
    }

    func addBlankPageAfterCurrent() {
        insertBlankPage(after: currentPage)
    }

    func insertBlankPage(after index: Int, automatic: Bool = false) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard !item.isWhiteboard else { return }
        if !automatic {
            snapshotPageOperationForUndo(targetPage: min(max(index, 0), max(pageCount - 1, 0)))
        }
        guard let newDocument = store.insertBlankPage(in: item, after: index) else {
            if !automatic { _ = undoStack.popLast(); updateUndoFlags() }
            errorMessage = store.errorMessage ?? L10n("添加页面失败。")
            return
        }
        if !automatic || index + 1 < pageCount { ink.insertPage(at: index + 1) }
        document = newDocument
        pageCount = newDocument.pageCount
        item.pageCount = newDocument.pageCount
        let insertAt = min(max(index + 1, 0), pageIDs.count)
        pageIDs.insert(UUID(), at: insertAt)
        syncPageIDs(to: pageCount)
        if automatic { bumpAllPageRevisions(); persistInk(); return }
        bumpAllPageRevisions()
        inkVersion += 1
        persistInk()
        goToPage(index + 1)
    }

    func deleteCurrentPage() {
        deletePage(at: currentPage)
    }

    func deletePage(at index: Int) {
        let finishTrace = traceMutation("deletePage(at:\(index))")
        defer { finishTrace() }
        guard !item.isWhiteboard else { return }
        guard pageCount > 1 else {
            errorMessage = L10n("至少保留一页。")
            return
        }
        guard let liveDoc = document, index >= 0, index < pageCount, index < liveDoc.pageCount else { return }
        trace.add("deletePageTarget", "index=\(index) total=\(pageCount)", index)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)

        // Optimistic undo entry (heavy PDF bytes backfilled asynchronously on pdfIOQueue before disk write,
        // avoiding 500ms+ main-thread stall on large PDFs).
        let undoEntry = UndoEntry(ink: ink, pdfData: nil, pageIDs: pageIDs, targetPage: index)
        let undoID = undoEntry.id
        undoStack.append(undoEntry)
        if undoStack.count > 60 { undoStack.removeFirst() }
        redoStack.removeAll()
        updateUndoFlags()

        // 1. Instant in-memory PDFDocument removal (<1ms, zero main-thread disk I/O or JSON encode)
        liveDoc.removePage(at: index)
        ink.removePage(at: index)
        pageCount = liveDoc.pageCount
        item.pageCount = liveDoc.pageCount
        withAnimation(.spring(response: 0.24, dampingFraction: 0.90)) {
            if index < pageIDs.count { pageIDs.remove(at: index) }
            syncPageIDs(to: pageCount)
        }
        clearSelection()
        clearSearchHighlights()
        // Only bump revisions for pages at/after `index` whose indices shifted; pages before `index`
        // stay 100% warm in staticInkLayer & sidebar thumbnails without redundant redraws!
        if index < pageCount {
            for p in index..<pageCount {
                _ = bumpPageRevision(p, bumpPreview: false)
            }
        }
        inkVersion += 1
        // Cache immediately in memory and defer JSON disk write asynchronously on `encodingQueue`
        // (eliminates 80-400ms synchronous main-thread JSON/index/widget stall on page delete!).
        store.cacheInkInMemory(ink, for: item)
        scheduleSave()
        if index < currentPage {
            currentPage = max(0, currentPage - 1)
        } else if index == currentPage || currentPage >= pageCount {
            goToPage(min(index, max(0, pageCount - 1)))
        }

        // 2. Single-read undo snapshot capture & background PDF disk write on serial IO queue
        let capturedItem = item
        let capturedStore = store
        let pdfURL = store.pdfURL(for: item)
        pdfIOQueue.async { [weak self] in
            let beforeData = try? Data(contentsOf: pdfURL)
            let written = capturedStore.deletePage(in: capturedItem, at: index, preloadedData: beforeData)
            PDFThumbnailDocumentCache.shared.invalidate(url: pdfURL)
            DispatchQueue.main.async {
                guard let self else { return }
                if let beforeData, let idx = self.undoStack.lastIndex(where: { $0.id == undoID }) {
                    self.undoStack[idx].pdfData = beforeData
                }
                if written == nil {
                    self.errorMessage = capturedStore.errorMessage ?? L10n("后台保存删除页面失败。")
                }
            }
        }
    }

    func duplicateCurrentPage() {
        duplicatePage(at: currentPage)
    }

    /// Expands page margins ("页面留白 / 拓展页面") for a single page or all pages while shifting all
    /// existing annotations (strokes, shapes, texts, images, tapes, PDF markups) by `(+left, +top)` so
    /// annotations stay pixel-locked to their original PDF content. Fully undoable in a single step.
    func expandPageMargins(
        pageIndex: Int,
        leftRatio: CGFloat,
        rightRatio: CGFloat,
        topRatio: CGFloat,
        bottomRatio: CGFloat,
        applyToAllPages: Bool,
        usePageTemplate: Bool
    ) {
        let finishTrace = traceMutation("expandPageMargins(page:\(pageIndex),all:\(applyToAllPages))")
        defer { finishTrace() }
        guard !item.isWhiteboard, let currentDoc = document, currentDoc.pageCount > 0 else { return }
        let lR = max(0, min(2.0, leftRatio))
        let rR = max(0, min(2.0, rightRatio))
        let tR = max(0, min(2.0, topRatio))
        let bR = max(0, min(2.0, bottomRatio))
        guard lR > 0.001 || rR > 0.001 || tR > 0.001 || bR > 0.001 else { return }

        let targetIndices: [Int]
        if applyToAllPages {
            targetIndices = Array(0..<currentDoc.pageCount)
        } else {
            guard pageIndex >= 0, pageIndex < currentDoc.pageCount else { return }
            targetIndices = [pageIndex]
        }

        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        flushPendingPDFWrites()
        snapshotPageOperationForUndo(targetPage: pageIndex)

        var insetsByPage: [Int: UIEdgeInsets] = [:]
        var stylesByPage: [Int: PaperStyle] = [:]
        for p in targetIndices {
            guard let pg = currentDoc.page(at: p) else { continue }
            let sz = pg.bounds(for: .cropBox).size
            let ins = UIEdgeInsets(
                top: (sz.height * tR).rounded(),
                left: (sz.width * lR).rounded(),
                bottom: (sz.height * bR).rounded(),
                right: (sz.width * rR).rounded()
            )
            insetsByPage[p] = ins
            stylesByPage[p] = ink.effectivePaperStyle(for: p)
        }
        guard let expandedDoc = DocumentStore.expandPDFPages(
            in: currentDoc,
            insetsByPage: insetsByPage,
            paperStyleByPage: stylesByPage,
            fillMarginsWithPaperStyle: usePageTemplate
        ) else {
            _ = undoStack.popLast()
            updateUndoFlags()
            errorMessage = L10n("拓展页面失败，请稍后重试。")
            return
        }

        guard store.replacePDFDocument(expandedDoc, for: item) else {
            _ = undoStack.popLast()
            updateUndoFlags()
            errorMessage = store.errorMessage ?? L10n("保存拓展后的页面失败。")
            return
        }
        PDFThumbnailDocumentCache.shared.invalidate(url: store.pdfURL(for: item))

        // Shift all existing annotations on expanded pages by (+left, +top) in top-left page coordinates.
        for p in targetIndices {
            guard let ins = insetsByPage[p] else { continue }
            let dx = Double(ins.left)
            let dy = Double(ins.top)
            guard abs(dx) > 0.01 || abs(dy) > 0.01 else { continue }
            var pageContent = ink.content(for: p)
            if pageContent.isEmpty { continue }

            for i in pageContent.strokes.indices {
                for j in pageContent.strokes[i].points.indices {
                    pageContent.strokes[i].points[j].x += dx
                    pageContent.strokes[i].points[j].y += dy
                }
                if var c1 = pageContent.strokes[i].curveControl1 {
                    c1.x += dx; c1.y += dy
                    pageContent.strokes[i].curveControl1 = c1
                }
                if var c2 = pageContent.strokes[i].curveControl2 {
                    c2.x += dx; c2.y += dy
                    pageContent.strokes[i].curveControl2 = c2
                }
                if var holes = pageContent.strokes[i].fillHolePolygons {
                    for h in holes.indices {
                        for k in holes[h].indices {
                            holes[h][k].x += dx
                            holes[h][k].y += dy
                        }
                    }
                    pageContent.strokes[i].fillHolePolygons = holes
                }
                if var spine = pageContent.strokes[i].bakedSpine {
                    for s in spine.indices {
                        spine[s].x += dx
                        spine[s].y += dy
                    }
                    pageContent.strokes[i].bakedSpine = spine
                }
            }
            for i in pageContent.texts.indices {
                pageContent.texts[i].x += dx
                pageContent.texts[i].y += dy
            }
            for i in pageContent.images.indices {
                pageContent.images[i].x += dx
                pageContent.images[i].y += dy
            }
            for i in pageContent.tapes.indices {
                for j in pageContent.tapes[i].points.indices {
                    pageContent.tapes[i].points[j].x += dx
                    pageContent.tapes[i].points[j].y += dy
                }
            }
            for i in pageContent.pdfMarkups.indices {
                pageContent.pdfMarkups[i].rects = pageContent.pdfMarkups[i].rects.map {
                    $0.offsetBy(dx: CGFloat(dx), dy: CGFloat(dy))
                }
            }
            ink.setContent(pageContent, for: p)
        }

        clearSelection()
        clearSearchHighlights()
        document = expandedDoc
        pageSession = UUID()
        pageCount = expandedDoc.pageCount
        item.pageCount = expandedDoc.pageCount
        bumpAllPageRevisions()
        inkVersion += 1
        persistInk()
        goToPage(min(pageIndex, max(0, pageCount - 1)))
    }

    func duplicatePage(at index: Int) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard !item.isWhiteboard else { return }
        guard index >= 0, index < pageCount else { return }
        snapshotPageOperationForUndo(targetPage: index)
        guard let newDocument = store.duplicatePage(in: item, at: index) else {
            _ = undoStack.popLast()
            updateUndoFlags()
            errorMessage = store.errorMessage ?? L10n("复制页面失败。")
            return
        }
        ink.duplicatePage(from: index, to: index + 1)
        document = newDocument
        pageCount = newDocument.pageCount
        item.pageCount = newDocument.pageCount
        let insertAt = min(max(index + 1, 0), pageIDs.count)
        pageIDs.insert(UUID(), at: insertAt)
        syncPageIDs(to: pageCount)
        bumpAllPageRevisions()
        inkVersion += 1
        persistInk()
        goToPage(index + 1)
    }

    func movePage(from source: Int, to destination: Int) {
        guard source >= 0 else { return }
        _ = movePages(IndexSet(integer:source),to:destination)
    }

    @discardableResult
    func movePages(_ sources:IndexSet, to destination:Int) -> Bool {
        guard !item.isWhiteboard, !sources.isEmpty, sources.count <= pageCount,
              sources.allSatisfy({ (0..<pageCount).contains($0) }),
              (0...(pageCount-sources.count)).contains(destination) else { return false }
        var order = (0..<pageCount).filter { !sources.contains($0) }
        order.insert(contentsOf:sources,at:destination)
        guard !order.elementsEqual(0..<pageCount) else { return false }
        guard let liveDoc = document, liveDoc.pageCount == pageCount else { return false }
        let lifted = sources.compactMap { liveDoc.page(at: $0) }
        guard lifted.count == sources.count else { return false }

        let finishTrace = traceMutation()
        defer { finishTrace() }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),to:nil,from:nil,for:nil)

        // Optimistic undo entry (PDF bytes backfilled asynchronously on pdfIOQueue before disk write).
        let undoEntry = UndoEntry(ink: ink, pdfData: nil, pageIDs: pageIDs, targetPage: currentPage)
        let undoID = undoEntry.id
        undoStack.append(undoEntry)
        if undoStack.count > 60 { undoStack.removeFirst() }
        redoStack.removeAll()
        updateUndoFlags()

        // 1. Instant in-memory PDFDocument reorder (<1ms, zero main-thread disk I/O)
        for index in sources.reversed() { liveDoc.removePage(at: index) }
        for (offset, page) in lifted.enumerated() { liveDoc.insert(page, at: destination + offset) }

        // 2. Remap ink content, bookmarks, outline, and stable pageIDs
        var updated = ink
        var positions = [Int:Int]()
        for (new,old) in order.enumerated() where old != new {
            positions[old] = new
            updated.setContent(ink.content(for:old),for:new)
        }
        updated.bookmarks = ink.bookmarks.map { value in
            var result = value
            result.page = positions[value.page] ?? value.page
            return result
        }.sorted { $0.page < $1.page }
        updated.outline = ink.outline.map { value in
            var result = value
            result.page = positions[value.page] ?? value.page
            return result
        }.sorted { $0.page < $1.page }

        clearSelection()
        clearSearchHighlights()
        requestedFocusPage = nil
        requestedFocusRect = nil
        ink = updated

        syncPageIDs(to: pageCount)
        let oldIDs = pageIDs
        let reorderedIDs = order.map { oldIDs[$0] }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            pageIDs = reorderedIDs
        }
        // Keep cached thumbnails warm (previewRevision per pageID unchanged) while refreshing PDFCanvas overlays.
        bumpAllPageRevisions(preservePreviewRevisions: true)
        inkVersion += 1
        persistInk()
        goToPage(destination)

        // 3. Serialize Undo PDF snapshot capture & PDF disk write on background serial IO queue
        let capturedItem = item
        let capturedStore = store
        let expectedCount = pageCount
        let pdfURL = store.pdfURL(for: item)
        pdfIOQueue.async { [weak self] in
            let beforeData = try? Data(contentsOf: pdfURL)
            let written = capturedStore.movePages(in: capturedItem, sources: sources, to: destination, expectedCount: expectedCount)
            PDFThumbnailDocumentCache.shared.invalidate(url: pdfURL)
            DispatchQueue.main.async {
                guard let self else { return }
                if let beforeData, let idx = self.undoStack.lastIndex(where: { $0.id == undoID }) {
                    self.undoStack[idx].pdfData = beforeData
                }
                if written == nil {
                    self.errorMessage = capturedStore.errorMessage ?? L10n("后台保存页面顺序失败。")
                }
            }
        }
        return true
    }

    func clearPage(at index: Int) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        snapshotForUndo()
        var content = ink.content(for: index)
        content.strokes.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.texts.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.images.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.tapes.removeAll { ink.isEditable(layerID: $0.layerID) }
        content.pdfMarkups.removeAll { ink.isEditable(layerID: $0.layerID) }
        ink.setContent(content, for: index)
        if selectedPDFMarkup?.pageIndex == index {
            selectedPDFMarkup = nil
        }
        if selection?.pageIndex == index {
            selection = nil
            isSelectionToolbarVisible = false
            selectionClearToken += 1
        }
        _ = bumpPageRevision(index)
        inkVersion += 1
        persistInk()
    }

    // MARK: Lasso selection actions

    func selectionChanged(_ newSelection: LassoSelection?) {
        let wasEmpty = (selection == nil)
        if selection != newSelection {
            selection = newSelection
        }
        if newSelection == nil {
            isSelectionToolbarVisible = false
        } else if wasEmpty {
            isSelectionToolbarVisible = true
        }
    }

    func revealSelectionToolbar() {
        guard selection != nil else { return }
        if !isSelectionToolbarVisible {
            withAnimation(.easeOut(duration: 0.18)) {
                isSelectionToolbarVisible = true
            }
        }
    }

    /// IDs of freshly inserted media/shape items still in their initial selection session.
    /// Overlaid content does NOT follow them until the user deselects and re-selects them.
    var newlyInsertedSelectionIDs: Set<UUID> = []

    func shouldSuppressOverlaidCompanions(for sel: LassoSelection) -> Bool {
        guard !newlyInsertedSelectionIDs.isEmpty else { return false }
        let mediaIDs = sel.imageIDs.union(sel.strokeIDs)
        guard !mediaIDs.isEmpty else { return false }
        return mediaIDs.isSubset(of: newlyInsertedSelectionIDs)
    }

    func clearSelection() {
        newlyInsertedSelectionIDs.removeAll()
        selection = nil
        isSelectionToolbarVisible = false
        selectionClearToken += 1
        selectionCanvas?.clearSelection(notify: false)
    }

    func toggleShapeFill(
        page: Int,
        id: UUID,
        defaultFillColorHex: String? = nil,
        fillTool: ToolKind? = nil,
        fillOpacity: Double? = nil
    ) {
        mutateContent(page: page) { content in
            guard let i = content.strokes.firstIndex(where: { $0.id == id }),
                  ink.isEditable(layerID: content.strokes[i].layerID) else { return }
            let filled = content.strokes[i].shapeFilled == true
            if filled {
                content.strokes[i].shapeFilled = false
            } else {
                content.strokes[i].shapeFilled = true
                if let hex = defaultFillColorHex {
                    content.strokes[i].shapeFillColorHex = hex
                }
                if let fillTool {
                    content.strokes[i].shapeFillTool = fillTool
                }
                if let fillOpacity {
                    content.strokes[i].shapeFillOpacity = fillOpacity
                }
            }
        }
    }

    /// Inserts a standalone multi-stroke enclosed fill region right beneath its earliest contour stroke.
    func addMultiStrokeFillRegion(page: Int, fillStroke: InkStroke, insertBeforeStrokeID: UUID?) {
        mutateContent(page: page) { content in
            if let beforeID = insertBeforeStrokeID,
               let idx = content.strokes.firstIndex(where: { $0.id == beforeID }) {
                content.strokes.insert(fillStroke, at: idx)
            } else {
                content.strokes.insert(fillStroke, at: 0)
            }
        }
    }

    /// Removes a standalone multi-stroke fill region (e.g., when long-pressed a second time to unfill).
    func removeFillRegion(page: Int, id: UUID) {
        mutateContent(page: page) { content in
            guard let i = content.strokes.firstIndex(where: { $0.id == id }),
                  ink.isEditable(layerID: content.strokes[i].layerID) else { return }
            content.strokes.remove(at: i)
        }
    }

    var selectedHasFilledStroke: Bool {
        guard let sel = selection, !sel.strokeIDs.isEmpty else { return false }
        let content = ink.content(for: sel.pageIndex)
        return content.strokes.contains { sel.strokeIDs.contains($0.id) && $0.shapeFilled == true }
    }

    var selectedHasFillableStroke: Bool {
        guard let sel = selection, !sel.strokeIDs.isEmpty else { return false }
        let content = ink.content(for: sel.pageIndex)
        return content.strokes.contains { sel.strokeIDs.contains($0.id) && ($0.shapeFilled == true || $0.isClosedFillable) }
    }

    var selectedFillColorHex: String? {
        guard let sel = selection, !sel.strokeIDs.isEmpty else { return nil }
        let content = ink.content(for: sel.pageIndex)
        if let firstFilled = content.strokes.first(where: { sel.strokeIDs.contains($0.id) && $0.shapeFilled == true }) {
            return firstFilled.effectiveFillColorHex
        }
        return nil
    }

    var selectedFillTool: ToolKind {
        guard let sel = selection, !sel.strokeIDs.isEmpty else { return .aeroPen }
        let content = ink.content(for: sel.pageIndex)
        if let firstFilled = content.strokes.first(where: { sel.strokeIDs.contains($0.id) && $0.shapeFilled == true }) {
            return firstFilled.effectiveFillTool
        }
        if let first = content.strokes.first(where: { sel.strokeIDs.contains($0.id) }) {
            return first.tool
        }
        return .aeroPen
    }

    var selectedFillOpacity: Double {
        guard let sel = selection, !sel.strokeIDs.isEmpty else { return 1.0 }
        let content = ink.content(for: sel.pageIndex)
        if let firstFilled = content.strokes.first(where: { sel.strokeIDs.contains($0.id) && $0.shapeFilled == true }) {
            return firstFilled.effectiveFillOpacity
        }
        return 1.0
    }

    func setSelectionFillColor(hex: String?) {
        guard let sel = selection, !sel.strokeIDs.isEmpty else { return }
        var removedFillIDs: Set<UUID> = []
        mutateContent(page: sel.pageIndex) { content in
            let hasAlreadyFilled = content.strokes.contains {
                sel.strokeIDs.contains($0.id) && $0.shapeFilled == true
            }
            for i in content.strokes.indices where sel.strokeIDs.contains(content.strokes[i].id) {
                let isTarget = hasAlreadyFilled
                    ? (content.strokes[i].shapeFilled == true)
                    : (content.strokes[i].shapeFilled == true || content.strokes[i].isClosedFillable)
                guard isTarget else { continue }
                if let hex, !hex.isEmpty {
                    let wasFilled = content.strokes[i].shapeFilled == true
                    content.strokes[i].shapeFilled = true
                    content.strokes[i].shapeFillColorHex = hex
                    if !wasFilled && content.strokes[i].shapeFillTool == nil {
                        content.strokes[i].shapeFillTool = content.strokes[i].tool
                    }
                } else {
                    content.strokes[i].shapeFilled = false
                    content.strokes[i].shapeFillColorHex = nil
                    content.strokes[i].shapeFillTool = nil
                    content.strokes[i].shapeFillOpacity = nil
                }
            }
            if hex == nil || hex?.isEmpty == true {
                for s in content.strokes where sel.strokeIDs.contains(s.id) && s.isFillOnlyRegion == true && s.shapeFilled != true {
                    removedFillIDs.insert(s.id)
                }
                content.strokes.removeAll { removedFillIDs.contains($0.id) }
            }
        }
        if !removedFillIDs.isEmpty, var updatedSel = selection {
            updatedSel.strokeIDs.subtract(removedFillIDs)
            if updatedSel.isEmpty {
                clearSelection()
            } else {
                selection = updatedSel
                if selectionCanvas?.pageIndex == updatedSel.pageIndex {
                    selectionCanvas?.adoptSelection(updatedSel)
                }
            }
        }
    }

    func setSelectionFillStyle(tool: ToolKind, opacity: Double? = nil) {
        guard let sel = selection, !sel.strokeIDs.isEmpty else { return }
        mutateContent(page: sel.pageIndex) { content in
            let hasAlreadyFilled = content.strokes.contains {
                sel.strokeIDs.contains($0.id) && $0.shapeFilled == true
            }
            for i in content.strokes.indices where sel.strokeIDs.contains(content.strokes[i].id) {
                let isTarget = hasAlreadyFilled
                    ? (content.strokes[i].shapeFilled == true)
                    : (content.strokes[i].shapeFilled == true || content.strokes[i].isClosedFillable)
                guard isTarget else { continue }
                content.strokes[i].shapeFilled = true
                content.strokes[i].shapeFillTool = tool
                if let opacity {
                    content.strokes[i].shapeFillOpacity = BrushMath.clamp(opacity, 0.05, 1.0)
                } else {
                    switch tool {
                    case .highlighter:
                        content.strokes[i].shapeFillOpacity = settings.highlighterOpacity
                    case .pencil:
                        content.strokes[i].shapeFillOpacity = settings.pencilOpacity
                    default:
                        content.strokes[i].shapeFillOpacity = 1.0
                    }
                }
            }
        }
    }

    func beginSelectionFillOpacityEdit() {
        guard let sel = selection, !sel.strokeIDs.isEmpty else { return }
        snapshotForUndo()
    }

    func setSelectionFillOpacity(_ opacity: Double, recordUndo: Bool = true) {
        guard let sel = selection, !sel.strokeIDs.isEmpty else { return }
        let clamped = BrushMath.clamp(opacity, 0.05, 1.0)
        let apply: (inout PageContent) -> Void = { content in
            for i in content.strokes.indices where sel.strokeIDs.contains(content.strokes[i].id) {
                guard content.strokes[i].shapeFilled == true else { continue }
                content.strokes[i].shapeFillOpacity = clamped
                if content.strokes[i].isFillOnlyRegion == true {
                    if content.strokes[i].effectiveFillTool == .highlighter {
                        content.strokes[i].highlighterOpacity = clamped
                    } else if content.strokes[i].effectiveFillTool == .pencil {
                        content.strokes[i].pencilOpacity = clamped
                    }
                }
            }
        }
        if recordUndo {
            mutateContent(page: sel.pageIndex, apply)
        } else {
            let before = ink.content(for: sel.pageIndex)
            var content = before
            apply(&content)
            ink.setContent(content, for: sel.pageIndex)
            if item.isWhiteboard && sel.pageIndex == 0 {
                recordWhiteboardDiff(before: before, after: content)
            }
            _ = bumpPageRevision(sel.pageIndex)
            inkVersion += 1
            scheduleSave()
        }
    }

    private func mutateContent(page: Int, _ mutate: (inout PageContent) -> Void) {
        snapshotForUndo()
        let before = ink.content(for: page)
        var content = before
        mutate(&content)
        content.recomputeAttachedConnectors()
        ink.setContent(content, for: page)
        if item.isWhiteboard && page == 0 {
            recordWhiteboardDiff(before: before, after: content)
        }
        _ = bumpPageRevision(page)
        inkVersion += 1
        scheduleSave()
    }

    private var editableLayerIDSet: Set<UUID> {
        let active = ink.activeLayer
        guard active.visible && !active.locked else { return [] }
        return [active.id]
    }

    func updateShapePoints(page: Int, strokeID: UUID, newPoints: [InkPoint], updatedStroke: InkStroke? = nil) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let editableLayers = editableLayerIDSet
        let defaultLayerID = ink.layers.first?.id
        mutateContent(page: page) { content in
            guard let idx = content.strokes.firstIndex(where: { $0.id == strokeID }),
                  ink.isEditable(layerID: content.strokes[idx].layerID) else { return }
            let oldBox = InkGeometry.bounds(of: content.strokes[idx].points.map(\.cgPoint))
            let baseSel = LassoSelection(pageIndex: page, strokeIDs: [strokeID], bounds: oldBox)
            let companions = self.shouldSuppressOverlaidCompanions(for: baseSel) ? LassoSelection(pageIndex: page) : content.overlaidCompanions(for: baseSel, editableLayerIDs: editableLayers, defaultLayerID: defaultLayerID)

            content.strokes[idx].points = newPoints
            content.strokes[idx].shapeRotation = nil
            if let meta = updatedStroke {
                content.strokes[idx].startBinding = meta.startBinding
                content.strokes[idx].endBinding = meta.endBinding
                content.strokes[idx].curveConicWeight = meta.curveConicWeight
                content.strokes[idx].curveControl1 = meta.curveControl1
                content.strokes[idx].curveControl2 = meta.curveControl2
                content.strokes[idx].curveMidOffsetX = meta.curveMidOffsetX
                content.strokes[idx].curveMidOffsetY = meta.curveMidOffsetY
            }

            let newBox = InkGeometry.bounds(of: newPoints.map(\.cgPoint))
            if !companions.isEmpty, oldBox.width > 1, oldBox.height > 1, newBox.width > 1, newBox.height > 1 {
                let sx = newBox.width / oldBox.width
                let sy = newBox.height / oldBox.height
                let affine = CGAffineTransform(translationX: newBox.minX, y: newBox.minY)
                    .scaledBy(x: sx, y: sy)
                    .translatedBy(x: -oldBox.minX, y: -oldBox.minY)
                let avgScale = Double(sqrt(max(0.01, abs(sx * sy))))
                content.transformAll(by: affine, scale: avgScale, angle: 0, selection: companions)
            }
            if var sel = selection, sel.pageIndex == page, sel.strokeIDs.contains(strokeID) {
                sel.bounds = InkGeometry.strokeBounds(content.strokes[idx])
                selection = sel
            }
        }
    }

    func moveSelection(page: Int, selection moved: LassoSelection, dx: Double, dy: Double) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let editableLayers = editableLayerIDSet
        mutateContent(page: page) { content in
            let effective = self.shouldSuppressOverlaidCompanions(for: moved) ? moved : content.selectionWithOverlaidContent(for: moved, editableLayerIDs: editableLayers, defaultLayerID: ink.layers.first?.id)
            content.strokes = content.strokes.map { stroke in
                guard effective.strokeIDs.contains(stroke.id) else { return stroke }
                var copy = stroke
                copy.points = stroke.points.map {
                    var point = $0; point.x += dx; point.y += dy; return point
                }
                if let spine = stroke.bakedSpine {
                    copy.bakedSpine = spine.map { BakedInkNode(x: $0.x + dx, y: $0.y + dy, w: $0.w, a: $0.a) }
                }
                return copy
            }
            content.texts = content.texts.map { text in
                guard effective.textIDs.contains(text.id) else { return text }
                var copy = text; copy.x += dx; copy.y += dy; return copy
            }
            content.images = content.images.map { image in
                guard effective.imageIDs.contains(image.id) else { return image }
                var copy = image; copy.x += dx; copy.y += dy; return copy
            }
            content.tapes = content.tapes.map { tape in
                guard effective.tapeIDs.contains(tape.id) else { return tape }
                var copy = tape
                copy.points = tape.points.map {
                    var point = $0; point.x += dx; point.y += dy; return point
                }
                return copy
            }
            let movedObjects = effective.imageIDs.union(effective.textIDs).union(effective.strokeIDs)
            content.recomputeAttachedConnectors(detachingMovedStrokeIDs: effective.strokeIDs, movedObjectIDs: movedObjects)
        }
        selection = moved
    }

    /// Atomically moves selected objects (images, strokes, texts, tapes) from `sourcePage` to `targetPage`
    /// in a single undoable transaction, translating their coordinates into `targetPage` page space.
    @discardableResult
    func moveSelectionAcrossPages(
        from sourcePage: Int,
        to targetPage: Int,
        selection moved: LassoSelection,
        dx: Double,
        dy: Double
    ) -> LassoSelection {
        guard sourcePage != targetPage, !moved.isEmpty else {
            moveSelection(page: sourcePage, selection: moved, dx: dx, dy: dy)
            return moved
        }
        let finishTrace = traceMutation()
        defer { finishTrace() }
        snapshotForUndo()

        var src = ink.content(for: sourcePage)
        var dst = ink.content(for: targetPage)
        let effectiveMoved = self.shouldSuppressOverlaidCompanions(for: moved) ? moved : src.selectionWithOverlaidContent(for: moved, editableLayerIDs: editableLayerIDSet, defaultLayerID: ink.layers.first?.id)

        var movedStrokes: [InkStroke] = []
        src.strokes.removeAll { stroke in
            guard effectiveMoved.strokeIDs.contains(stroke.id) else { return false }
            var copy = stroke
            copy.points = stroke.points.map {
                var p = $0; p.x += dx; p.y += dy; return p
            }
            if let spine = stroke.bakedSpine {
                copy.bakedSpine = spine.map { BakedInkNode(x: $0.x + dx, y: $0.y + dy, w: $0.w, a: $0.a) }
            }
            movedStrokes.append(copy)
            return true
        }
        dst.strokes.append(contentsOf: movedStrokes)

        var movedTexts: [TextAnnotation] = []
        src.texts.removeAll { text in
            guard effectiveMoved.textIDs.contains(text.id) else { return false }
            var copy = text
            copy.x += dx
            copy.y += dy
            movedTexts.append(copy)
            return true
        }
        dst.texts.append(contentsOf: movedTexts)

        var movedImages: [ImageAnnotation] = []
        src.images.removeAll { image in
            guard effectiveMoved.imageIDs.contains(image.id) else { return false }
            var copy = image
            copy.x += dx
            copy.y += dy
            movedImages.append(copy)
            return true
        }
        dst.images.append(contentsOf: movedImages)

        var movedTapes: [TapeAnnotation] = []
        src.tapes.removeAll { tape in
            guard effectiveMoved.tapeIDs.contains(tape.id) else { return false }
            var copy = tape
            copy.points = tape.points.map {
                var p = $0; p.x += dx; p.y += dy; return p
            }
            movedTapes.append(copy)
            return true
        }
        dst.tapes.append(contentsOf: movedTapes)

        ink.setContent(src, for: sourcePage)
        ink.setContent(dst, for: targetPage)
        _ = bumpPageRevision(sourcePage)
        _ = bumpPageRevision(targetPage)

        var updated = moved
        updated.pageIndex = targetPage
        updated.bounds = moved.bounds.offsetBy(dx: dx, dy: dy)
        selection = updated
        inkVersion += 1
        scheduleSave()
        return updated
    }

    /// Consolidates items selected across one or more adjacent seamless PDF pages into `targetPage`'s
    /// coordinate space at exact 0.0px layout offsets (without pushing an undo step on passive selection).
    @discardableResult
    func consolidateSelectionAcrossPages(
        into targetPage: Int,
        baseSelection: LassoSelection,
        from neighborEntries: [(sourcePage: Int, selection: LassoSelection, dx: Double, dy: Double)]
    ) -> LassoSelection {
        guard !neighborEntries.isEmpty else { return baseSelection }
        var dst = ink.content(for: targetPage)
        var combined = baseSelection
        combined.pageIndex = targetPage
        var unionBox = combined.bounds.isEmpty && combined.isEmpty ? CGRect.null : combined.bounds

        for entry in neighborEntries where entry.sourcePage != targetPage && !entry.selection.isEmpty {
            var src = ink.content(for: entry.sourcePage)
            let dx = entry.dx, dy = entry.dy
            let eff = self.shouldSuppressOverlaidCompanions(for: entry.selection) ? entry.selection : src.selectionWithOverlaidContent(for: entry.selection, editableLayerIDs: editableLayerIDSet, defaultLayerID: ink.layers.first?.id)

            var movedStrokes: [InkStroke] = []
            src.strokes.removeAll { stroke in
                guard eff.strokeIDs.contains(stroke.id) else { return false }
                var copy = stroke
                copy.points = stroke.points.map { var p = $0; p.x += dx; p.y += dy; return p }
                if let spine = stroke.bakedSpine {
                    copy.bakedSpine = spine.map { BakedInkNode(x: $0.x + dx, y: $0.y + dy, w: $0.w, a: $0.a) }
                }
                movedStrokes.append(copy)
                combined.strokeIDs.insert(copy.id)
                unionBox = unionBox.union(InkGeometry.strokeBounds(copy))
                return true
            }
            dst.strokes.append(contentsOf: movedStrokes)

            var movedTexts: [TextAnnotation] = []
            src.texts.removeAll { text in
                guard eff.textIDs.contains(text.id) else { return false }
                var copy = text
                copy.x += dx; copy.y += dy
                movedTexts.append(copy)
                combined.textIDs.insert(copy.id)
                unionBox = unionBox.union(StrokeRenderer.actualTextRect(copy))
                return true
            }
            dst.texts.append(contentsOf: movedTexts)

            var movedImages: [ImageAnnotation] = []
            src.images.removeAll { image in
                guard eff.imageIDs.contains(image.id) else { return false }
                var copy = image
                copy.x += dx; copy.y += dy
                movedImages.append(copy)
                combined.imageIDs.insert(copy.id)
                unionBox = unionBox.union(StrokeRenderer.rotatedBounds(CGRect(x: copy.x, y: copy.y, width: copy.width, height: copy.height), copy.rotation))
                return true
            }
            dst.images.append(contentsOf: movedImages)

            var movedTapes: [TapeAnnotation] = []
            src.tapes.removeAll { tape in
                guard eff.tapeIDs.contains(tape.id) else { return false }
                var copy = tape
                copy.points = tape.points.map { var p = $0; p.x += dx; p.y += dy; return p }
                movedTapes.append(copy)
                combined.tapeIDs.insert(copy.id)
                unionBox = unionBox.union(InkGeometry.bounds(of: copy.points.map(\.cgPoint)))
                return true
            }
            dst.tapes.append(contentsOf: movedTapes)

            ink.setContent(src, for: entry.sourcePage)
            _ = bumpPageRevision(entry.sourcePage)
        }

        ink.setContent(dst, for: targetPage)
        _ = bumpPageRevision(targetPage)
        if !unionBox.isNull {
            combined.bounds = unionBox
        }
        return combined
    }

    enum MultiObjectAlignment: String, CaseIterable, Identifiable {
        case left, centerX, right, top, centerY, bottom, distributeH, distributeV
        var id: String { rawValue }
        var title: String {
            switch self {
            case .left: return "左对齐"
            case .centerX: return "水平居中"
            case .right: return "右对齐"
            case .top: return "顶端对齐"
            case .centerY: return "垂直居中"
            case .bottom: return "底端对齐"
            case .distributeH: return "水平等距分布"
            case .distributeV: return "垂直等距分布"
            }
        }
        var systemImage: String {
            switch self {
            case .left: return "align.horizontal.left"
            case .centerX: return "align.horizontal.center"
            case .right: return "align.horizontal.right"
            case .top: return "align.vertical.top"
            case .centerY: return "align.vertical.center"
            case .bottom: return "align.vertical.bottom"
            case .distributeH: return "rectangle.split.3x1"
            case .distributeV: return "rectangle.split.1x2"
            }
        }
    }

    /// Number of independently alignable objects (texts, images, shapes) in the current selection.
    var selectedAlignableCount: Int {
        guard let sel = selection else { return 0 }
        let page = ink.content(for: sel.pageIndex)
        let shapes = page.strokes.filter { sel.strokeIDs.contains($0.id) && ($0.shapeKind != nil || $0.tool == .shape) }.count
        return sel.textIDs.count + sel.imageIDs.count + shapes
    }

    /// Align or evenly distribute 2+ selected objects (Notability + GoodNotes multi-object layout).
    func alignSelectedObjects(_ mode: MultiObjectAlignment) {
        guard var sel = selection else { return }
        enum TargetKind { case text(UUID), image(UUID), shape(UUID) }
        struct AlignItem { let kind: TargetKind; let rect: CGRect }

        let before = ink.content(for: sel.pageIndex)
        var items: [AlignItem] = []
        for t in before.texts where sel.textIDs.contains(t.id) {
            items.append(AlignItem(kind: .text(t.id), rect: StrokeRenderer.actualTextRect(t)))
        }
        for img in before.images where sel.imageIDs.contains(img.id) {
            let r = StrokeRenderer.rotatedBounds(CGRect(x: img.x, y: img.y, width: img.width, height: img.height), img.rotation)
            items.append(AlignItem(kind: .image(img.id), rect: r))
        }
        for s in before.strokes where sel.strokeIDs.contains(s.id) && (s.shapeKind != nil || s.tool == .shape) {
            items.append(AlignItem(kind: .shape(s.id), rect: InkGeometry.strokeBounds(s)))
        }
        guard items.count >= 2 else { return }
        if (mode == .distributeH || mode == .distributeV) && items.count < 3 { return }

        let unionRect = items.map(\.rect).reduce(CGRect.null) { $0.union($1) }
        guard !unionRect.isNull, !unionRect.isEmpty else { return }

        var deltas: [UUID: CGPoint] = [:]
        func idOf(_ k: TargetKind) -> UUID {
            switch k { case .text(let id), .image(let id), .shape(let id): return id }
        }

        switch mode {
        case .left:
            for item in items { deltas[idOf(item.kind)] = CGPoint(x: unionRect.minX - item.rect.minX, y: 0) }
        case .centerX:
            for item in items { deltas[idOf(item.kind)] = CGPoint(x: unionRect.midX - item.rect.midX, y: 0) }
        case .right:
            for item in items { deltas[idOf(item.kind)] = CGPoint(x: unionRect.maxX - item.rect.maxX, y: 0) }
        case .top:
            for item in items { deltas[idOf(item.kind)] = CGPoint(x: 0, y: unionRect.minY - item.rect.minY) }
        case .centerY:
            for item in items { deltas[idOf(item.kind)] = CGPoint(x: 0, y: unionRect.midY - item.rect.midY) }
        case .bottom:
            for item in items { deltas[idOf(item.kind)] = CGPoint(x: 0, y: unionRect.maxY - item.rect.maxY) }
        case .distributeH:
            let sorted = items.sorted { $0.rect.minX < $1.rect.minX }
            let totalWidth = sorted.reduce(CGFloat(0)) { $0 + $1.rect.width }
            let span = (sorted.last!.rect.maxX - sorted.first!.rect.minX) - totalWidth
            let gap = span / CGFloat(sorted.count - 1)
            var cursor = sorted.first!.rect.minX
            for item in sorted {
                deltas[idOf(item.kind)] = CGPoint(x: cursor - item.rect.minX, y: 0)
                cursor += item.rect.width + gap
            }
        case .distributeV:
            let sorted = items.sorted { $0.rect.minY < $1.rect.minY }
            let totalHeight = sorted.reduce(CGFloat(0)) { $0 + $1.rect.height }
            let span = (sorted.last!.rect.maxY - sorted.first!.rect.minY) - totalHeight
            let gap = span / CGFloat(sorted.count - 1)
            var cursor = sorted.first!.rect.minY
            for item in sorted {
                deltas[idOf(item.kind)] = CGPoint(x: 0, y: cursor - item.rect.minY)
                cursor += item.rect.height + gap
            }
        }

        let finishTrace = traceMutation()
        defer { finishTrace() }
        var newUnion = CGRect.null
        mutateContent(page: sel.pageIndex) { content in
            content.texts = content.texts.map { text in
                guard let d = deltas[text.id] else { return text }
                var copy = text
                copy.x += Double(d.x)
                copy.y += Double(d.y)
                newUnion = newUnion.union(StrokeRenderer.actualTextRect(copy))
                return copy
            }
            content.images = content.images.map { img in
                guard let d = deltas[img.id] else { return img }
                var copy = img
                copy.x += Double(d.x)
                copy.y += Double(d.y)
                newUnion = newUnion.union(StrokeRenderer.rotatedBounds(CGRect(x: copy.x, y: copy.y, width: copy.width, height: copy.height), copy.rotation))
                return copy
            }
            content.strokes = content.strokes.map { stroke in
                guard let d = deltas[stroke.id] else { return stroke }
                var copy = stroke
                copy.points = stroke.points.map {
                    var pt = $0; pt.x += Double(d.x); pt.y += Double(d.y); return pt
                }
                if let spine = stroke.bakedSpine {
                    copy.bakedSpine = spine.map { BakedInkNode(x: $0.x + Double(d.x), y: $0.y + Double(d.y), w: $0.w, a: $0.a) }
                }
                newUnion = newUnion.union(InkGeometry.strokeBounds(copy))
                return copy
            }
        }
        // Include any non-shape strokes/tapes that were also part of the selection bounds
        let updatedPage = ink.content(for: sel.pageIndex)
        for s in updatedPage.strokes where sel.strokeIDs.contains(s.id) && s.shapeKind == nil && s.tool != .shape {
            newUnion = newUnion.union(InkGeometry.strokeBounds(s))
        }
        for t in updatedPage.tapes where sel.tapeIDs.contains(t.id) {
            newUnion = newUnion.union(InkGeometry.bounds(of: t.points.map(\.cgPoint)))
        }
        if !newUnion.isNull {
            sel.bounds = newUnion
        }
        selection = sel
        if let canvas = selectionCanvas, canvas.pageIndex == sel.pageIndex {
            canvas.appliedContentRevision = pageRevision(for: sel.pageIndex)
            canvas.content = updatedPage
            canvas.adoptSelection(sel)
            canvas.refresh()
        }
    }

    func deleteSelection() {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let selection else { return }
        let targetCanvas = selectionCanvas
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            UIView.performWithoutAnimation {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                targetCanvas?.clearSelection(notify: false)
                clearSelection()
                mutateContent(page: selection.pageIndex) { content in
                    content.strokes.removeAll { selection.strokeIDs.contains($0.id) }
                    content.texts.removeAll { selection.textIDs.contains($0.id) }
                    content.images.removeAll { selection.imageIDs.contains($0.id) }
                    content.tapes.removeAll { selection.tapeIDs.contains($0.id) }
                }
                if let targetCanvas, targetCanvas.pageIndex == selection.pageIndex {
                    targetCanvas.content = ink.content(for: selection.pageIndex)
                    targetCanvas.refresh()
                }
                CATransaction.commit()
            }
        }
    }

    private struct ClipboardInk: Codable {
        let origin: CGPoint
        let content: PageContent
    }

    private static let clipType = "com.lou.inkpage.selection"
    private static var cachedInProcessClip: (changeCount: Int, clip: ClipboardInk)?

    func copyInk(cut: Bool = false) {
        isSelectionToolbarVisible = false
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let sel = selection else { return }
        let page = ink.content(for: sel.pageIndex)
        let items = PageContent(strokes: page.strokes.filter { sel.strokeIDs.contains($0.id) },
                                texts: page.texts.filter { sel.textIDs.contains($0.id) },
                                images: page.images.filter { sel.imageIDs.contains($0.id) },
                                tapes: page.tapes.filter { sel.tapeIDs.contains($0.id) })
        // 拷贝 = region screenshot including background + ink, always,
        // even when the lasso contains no editable items.
        var pasteItems: [[String: Any]] = []
        // The whiteboard's world origin can be negative. Rasterize only the
        // selected area in world coordinates, never crop a scaled whole-board image.
        let sheet = CGRect(origin: .zero, size: pageSize(sel.pageIndex))
        let region = item.isWhiteboard ? sel.bounds : sheet.intersection(sel.bounds)
        if !region.isEmpty, !region.isInfinite {
            let dimScale = 4096.0 / max(1.0, region.width, region.height)
            let areaScale = sqrt(16_000_000.0 / max(1.0, region.width * region.height))
            let scale = max(2.0, min(4.0, min(dimScale, areaScale)))
            if let image = Self.renderRegion(url: store.pdfURL(for: item), source: ink, page: sel.pageIndex,
                                              region: region, scale: scale, board: item.isWhiteboard,
                                              sheet: item.isWhiteboard ? nil : sheet,
                                              highlighterStacking: settings.highlighterStacking,
                                              highlighterBlendMode: settings.highlighterBlendMode) {
                pasteItems.append(["public.png": image])
            }
        }
        var encodedClip: ClipboardInk?
        if !items.isEmpty {
            let clip = ClipboardInk(origin: sel.bounds.origin, content: items)
            encodedClip = clip
            if let data = try? JSONEncoder().encode(clip) {
                if pasteItems.isEmpty { pasteItems.append([:]) }
                pasteItems[0][Self.clipType] = data
            }
        }
        guard !pasteItems.isEmpty else { return }
        UIPasteboard.general.setItems(pasteItems, options: [.localOnly: true])
        if let encodedClip {
            Self.cachedInProcessClip = (UIPasteboard.general.changeCount, encodedClip)
        } else {
            Self.cachedInProcessClip = nil
        }
        if cut && !items.isEmpty { deleteSelection() }
    }

    /// Captures an ultra-high-resolution lossless PNG screenshot of the current lasso selection's
    /// bounding box (including PDF/paper background and all visible ink, text,
    /// images, shapes, and tapes) and copies it to the system pasteboard.
    func screenshotSelection() {
        isSelectionToolbarVisible = false
        guard let sel = selection else { return }
        let sheet = CGRect(origin: .zero, size: pageSize(sel.pageIndex))
        let padded = sel.bounds.insetBy(dx: -6, dy: -6)
        let region = item.isWhiteboard ? padded : sheet.intersection(padded)
        guard !region.isEmpty, !region.isInfinite, region.width >= 1, region.height >= 1 else {
            showGestureToast(L10n("截图区域为空"))
            return
        }
        let dimScale = 6000.0 / max(1.0, region.width, region.height)
        let areaScale = sqrt(24_000_000.0 / max(1.0, region.width * region.height))
        let scale = max(2.0, min(6.0, min(dimScale, areaScale)))
        guard let image = Self.renderRegion(url: store.pdfURL(for: item), source: ink, page: sel.pageIndex,
                                            region: region, scale: scale, board: item.isWhiteboard,
                                            sheet: item.isWhiteboard ? nil : sheet,
                                            highlighterStacking: settings.highlighterStacking,
                                            highlighterBlendMode: settings.highlighterBlendMode) else {
            showGestureToast(L10n("截图失败"))
            return
        }
        UIPasteboard.general.image = image
        showGestureToast(L10n("已拷贝高清截图"))
    }

    // A direct object tap expands to its editable group. Clipboard items already
    // contain the exact set to select, even when the destination layer changes.
    func selectObjects(in items: PageContent, page: Int, id: UUID? = nil,
                       group: UUID? = nil, showTools: Bool = true,
                       isFreshlyInserted: Bool = false) {
        if isFreshlyInserted {
            let freshImages = Set(items.images.map(\.id))
            let freshShapes = Set(items.strokes.filter { $0.tool == .shape || $0.shapeKind != nil }.map(\.id))
            newlyInsertedSelectionIDs = freshImages.union(freshShapes)
        } else {
            newlyInsertedSelectionIDs.removeAll()
        }
        func matches(_ itemID: UUID, _ groupID: UUID?, _ layer: UUID?) -> Bool {
            id == nil || ((id == itemID || (group != nil && group == groupID)) && ink.isEditable(layerID: layer))
        }
        var target = LassoSelection(pageIndex: page, bounds: .null)
        for stroke in items.strokes where matches(stroke.id, stroke.groupID, stroke.layerID) {
            target.strokeIDs.insert(stroke.id)
            target.bounds = target.bounds.union(InkGeometry.strokeBounds(stroke))
        }
        for image in items.images where matches(image.id, image.groupID, image.layerID) {
            target.imageIDs.insert(image.id)
            let rect = CGRect(x: image.x, y: image.y, width: image.width, height: image.height)
            target.bounds = target.bounds.union(StrokeRenderer.rotatedBounds(rect, image.rotation))
        }
        for text in items.texts where matches(text.id, text.groupID, text.layerID) {
            target.textIDs.insert(text.id)
            target.bounds = target.bounds.union(StrokeRenderer.actualTextRect(text))
        }
        for tape in items.tapes where matches(tape.id, tape.groupID, tape.layerID) {
            target.tapeIDs.insert(tape.id)
            target.bounds = target.bounds.union(InkGeometry.bounds(of: tape.points.map(\.cgPoint))
                .insetBy(dx: -tape.width/2, dy: -tape.width/2))
        }
        guard !target.isEmpty, !target.bounds.isNull else { return }
        if settings.selectedTool != .lasso { settings.selectedTool = .lasso }
        selection = target
        if let canvas = selectionCanvas, canvas.pageIndex == page {
            if isFreshlyInserted {
                let captured = canvas.captureStaticBackdropIfReady(forFreshSelection: target)
                canvas.appliedContentRevision = pageRevision(for: page)
                canvas.content = ink.content(for: page)
                canvas.adoptSelection(
                    target,
                    preserveExcludedBackdrop: captured,
                    presentFreshPreview: !target.imageIDs.isEmpty,
                    skipInvalidate: true
                )
            } else {
                canvas.adoptSelection(target)
            }
        }
        isSelectionToolbarVisible = showTools
    }

    /// Selects a specific set of strokes on `page` (e.g., a multi-stroke fill region together with its outer contour strokes).
    func selectStrokes(ids: Set<UUID>, in items: PageContent, page: Int, showTools: Bool = true) {
        newlyInsertedSelectionIDs.removeAll()
        var target = LassoSelection(pageIndex: page, bounds: .null)
        var groupIDs: Set<UUID> = []
        for stroke in items.strokes where ids.contains(stroke.id) && ink.isEditable(layerID: stroke.layerID) {
            target.strokeIDs.insert(stroke.id)
            target.bounds = target.bounds.union(InkGeometry.strokeBounds(stroke))
            if let g = stroke.groupID { groupIDs.insert(g) }
        }
        if !groupIDs.isEmpty {
            for stroke in items.strokes where !target.strokeIDs.contains(stroke.id) && ink.isEditable(layerID: stroke.layerID) {
                if let g = stroke.groupID, groupIDs.contains(g) {
                    target.strokeIDs.insert(stroke.id)
                    target.bounds = target.bounds.union(InkGeometry.strokeBounds(stroke))
                }
            }
            for image in items.images where ink.isEditable(layerID: image.layerID) {
                if let g = image.groupID, groupIDs.contains(g) {
                    target.imageIDs.insert(image.id)
                    let rect = CGRect(x: image.x, y: image.y, width: image.width, height: image.height)
                    target.bounds = target.bounds.union(StrokeRenderer.rotatedBounds(rect, image.rotation))
                }
            }
            for text in items.texts where ink.isEditable(layerID: text.layerID) {
                if let g = text.groupID, groupIDs.contains(g) {
                    target.textIDs.insert(text.id)
                    target.bounds = target.bounds.union(StrokeRenderer.actualTextRect(text))
                }
            }
            for tape in items.tapes where ink.isEditable(layerID: tape.layerID) {
                if let g = tape.groupID, groupIDs.contains(g) {
                    target.tapeIDs.insert(tape.id)
                    target.bounds = target.bounds.union(InkGeometry.bounds(of: tape.points.map(\.cgPoint))
                        .insetBy(dx: -tape.width / 2, dy: -tape.width / 2))
                }
            }
        }
        guard !target.isEmpty, !target.bounds.isNull else { return }
        if settings.selectedTool != .lasso { settings.selectedTool = .lasso }
        selection = target
        if selectionCanvas?.pageIndex == page { selectionCanvas?.adoptSelection(target) }
        isSelectionToolbarVisible = showTools
    }

    func insertTextAnnotation(_ rawText: String, at point: CGPoint, page: Int) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, ink.isEditable(layerID: ink.activeLayer.id) else { return }
        let label = TextAnnotation(
            text: trimmed,
            x: point.x,
            y: point.y,
            width: 320,
            fontSize: settings.width(for: .text),
            colorHex: settings.colorHex(for: .text),
            bold: settings.textBold,
            layerID: ink.activeLayer.id
        )
        mutateContent(page: page) { $0.texts.append(label) }
        selectObjects(in: PageContent(texts: [label]), page: page, showTools: false)
    }

    func pasteInk(at point: CGPoint? = nil, page: Int? = nil) {
        isSelectionToolbarVisible = false
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard ink.isEditable(layerID: ink.activeLayer.id) else { return }
        let destination = page ?? selection?.pageIndex ?? currentPage
        let fallback = item.isWhiteboard ? CGPoint(x: whiteboardViewportRect.midX,y: whiteboardViewportRect.midY) : CGPoint(x: 80,y: 80)
        let target = point ?? selection?.bounds.origin ?? fallback
        let decodedClip: ClipboardInk? = {
            if let cached = Self.cachedInProcessClip,
               cached.changeCount == UIPasteboard.general.changeCount {
                return cached.clip
            }
            if let data = UIPasteboard.general.data(forPasteboardType: Self.clipType),
               let clip = try? JSONDecoder().decode(ClipboardInk.self, from: data) {
                return clip
            }
            return nil
        }()
        guard let clip = decodedClip else {
            // Fall back to pasting a clipboard image as an image annotation.
            if let image = UIPasteboard.general.image {
                let origin = target
                let width = min(360.0, image.size.width / 2)
                let height = width * image.size.height / max(image.size.width, 1)
                prepareAndInsertImage(image, targetPage: destination, origin: origin, width: width, height: height, showTools: false)
            } else if let text = UIPasteboard.general.string, !text.isEmpty {
                insertTextAnnotation(text, at: target, page: destination)
            }
            return
        }
        let layer = ink.activeLayer.id
        var items = clip.content
        var bounds = CGRect.null
        for image in items.images {
            let rect = CGRect(x: image.x,y: image.y,width: image.width,height: image.height)
            bounds = bounds.union(StrokeRenderer.rotatedBounds(rect,image.rotation))
        }
        for text in items.texts { bounds = bounds.union(StrokeRenderer.actualTextRect(text)) }
        for stroke in items.strokes { bounds = bounds.union(InkGeometry.strokeBounds(stroke)) }
        for tape in items.tapes { bounds = bounds.union(InkGeometry.bounds(of: tape.points.map(\.cgPoint))) }
        let origin = bounds.isNull ? clip.origin : bounds.origin
        items.transformAll(by: CGAffineTransform(translationX: target.x-origin.x,
                                                  y: target.y-origin.y), scale: 1, angle: 0)
        items.renewIDs(layer: layer)
        mutateContent(page: destination) { content in
            content.strokes += items.strokes
            content.images += items.images
            content.texts += items.texts
            content.tapes += items.tapes
        }
        selectObjects(in: items, page: destination, showTools: false, isFreshlyInserted: true)
    }

    enum StackMove { case front, up, down, back }

    func reorderSelection(_ action: StackMove) {
        guard let sel = selection, !sel.isEmpty else { return }
        let page = sel.pageIndex
        var content = ink.content(for: page)
        let original = content
        let chosen = sel.imageIDs.union(sel.strokeIDs).union(sel.textIDs).union(sel.tapeIDs)
        for layer in ink.layers where ink.isEditable(layerID:layer.id) {
            var ids = content.stackOrder { ink.layer(for:$0)?.id == layer.id }
            guard ids.count > 1, ids.contains(where: chosen.contains) else { continue }
            switch action {
            case .front, .back:
                let picked = ids.filter(chosen.contains)
                ids.removeAll(where:chosen.contains)
                ids.insert(contentsOf:picked,at:action == .front ? ids.count : 0)
            case .up:
                for i in (1..<ids.count).reversed() where chosen.contains(ids[i-1]) && !chosen.contains(ids[i]) { ids.swapAt(i-1,i) }
            case .down:
                for i in 1..<ids.count where chosen.contains(ids[i]) && !chosen.contains(ids[i-1]) { ids.swapAt(i-1,i) }
            }
            var ranks: [UUID:Int] = [:]
            for (i,id) in ids.enumerated() { ranks[id] = i }
            for i in content.images.indices { if let rank = ranks[content.images[i].id] { content.images[i].stackRank = rank } }
            for i in content.texts.indices { if let rank = ranks[content.texts[i].id] { content.texts[i].stackRank = rank } }
            for i in content.strokes.indices { if let rank = ranks[content.strokes[i].id] { content.strokes[i].stackRank = rank } }
            for i in content.tapes.indices { if let rank = ranks[content.tapes[i].id] { content.tapes[i].stackRank = rank } }
        }
        guard content != original else { return }
        mutateContent(page: page) { $0 = content }
        isSelectionToolbarVisible = true
        trace.add("stack",String(describing: action),page)
    }

    // Legacy objects without an explicit owner belong to the original bottom layer.
    private func preserveBottomLayer() {
        guard let id = ink.layers.first?.id else { return }
        func pin<T>(_ pages: inout [String:[T]], _ key: WritableKeyPath<T,UUID?>) {
            for page in Array(pages.keys) {
                guard var rows = pages[page], rows.contains(where: { $0[keyPath:key] == nil }) else { continue }
                for i in rows.indices where rows[i][keyPath:key] == nil { rows[i][keyPath:key] = id }
                pages[page] = rows
            }
        }
        var data = ink
        pin(&data.pages, \.layerID)
        pin(&data.imagePages, \.layerID)
        pin(&data.textPages, \.layerID)
        pin(&data.tapePages, \.layerID)
        pin(&data.markupPages, \.layerID)
        ink = data
        bumpAllPageRevisions()
    }

    func moveSelectedObjects(to destination: InkLayer? = nil) {
        guard let sel = selection, !sel.isEmpty else { return }
        let layer = destination ?? InkLayer(name: L10nFormat("图层 %d", ink.layers.count + 1))
        guard layer.visible, !layer.locked else { errorMessage = L10n("请先显示并解锁目标图层"); return }
        var content = ink.content(for: sel.pageIndex)
        func move(_ id: UUID?, selected: Bool) -> UUID? {
            selected && ink.isEditable(layerID: id) ? layer.id : id
        }
        let original = content
        for i in content.images.indices {
            content.images[i].layerID = move(original.images[i].layerID, selected: sel.imageIDs.contains(original.images[i].id))
        }
        for i in content.texts.indices {
            content.texts[i].layerID = move(original.texts[i].layerID, selected: sel.textIDs.contains(original.texts[i].id))
        }
        for i in content.strokes.indices {
            content.strokes[i].layerID = move(original.strokes[i].layerID, selected: sel.strokeIDs.contains(original.strokes[i].id))
        }
        for i in content.tapes.indices {
            content.tapes[i].layerID = move(original.tapes[i].layerID, selected: sel.tapeIDs.contains(original.tapes[i].id))
        }
        guard content != original else { isSelectionToolbarVisible = false; return }
        snapshotForUndo()
        ink.setContent(content,for: sel.pageIndex)
        if destination == nil { ink.layers.append(layer) }
        _ = bumpPageRevision(sel.pageIndex)
        inkVersion += 1
        isSelectionToolbarVisible = false
        trace.add("moveSelectionToLayer",layer.name,sel.pageIndex)
        scheduleSave()
    }

    func groupSelection(_ grouped: Bool) {
        isSelectionToolbarVisible = false
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let sel = selection else { return }
        let id: UUID? = grouped ? UUID() : nil
        mutateContent(page: sel.pageIndex) { content in
            for i in content.strokes.indices where sel.strokeIDs.contains(content.strokes[i].id) { content.strokes[i].groupID = id }
            for i in content.texts.indices where sel.textIDs.contains(content.texts[i].id) { content.texts[i].groupID = id }
            for i in content.images.indices where sel.imageIDs.contains(content.images[i].id) { content.images[i].groupID = id }
            for i in content.tapes.indices where sel.tapeIDs.contains(content.tapes[i].id) { content.tapes[i].groupID = id }
        }
        let updatedPage = ink.content(for: sel.pageIndex)
        if let canvas = selectionCanvas, canvas.pageIndex == sel.pageIndex {
            canvas.appliedContentRevision = pageRevision(for: sel.pageIndex)
            canvas.content = updatedPage
        }
        if let id, let anchor = sel.strokeIDs.first ?? sel.imageIDs.first ?? sel.textIDs.first ?? sel.tapeIDs.first {
            selectObjects(in: updatedPage, page: sel.pageIndex, id: anchor, group: id, showTools: false)
        } else {
            selectionCanvas?.adoptSelection(sel)
        }
    }

    func transformSelection(_ sel: LassoSelection, by transform: CGAffineTransform, scale: Double, angle: Double) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let editableLayers = editableLayerIDSet
        mutateContent(page: sel.pageIndex) { content in
            let effective = self.shouldSuppressOverlaidCompanions(for: sel) ? sel : content.selectionWithOverlaidContent(for: sel, editableLayerIDs: editableLayers, defaultLayerID: ink.layers.first?.id)
            content.transformAll(by: transform, scale: scale, angle: angle, selection: effective)
        }
        selection = sel
    }

    func duplicateSelection() {
        isSelectionToolbarVisible = false
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let sel = selection else { return }
        var duplicated: PageContent?
        mutateContent(page: sel.pageIndex) { page in
            var items = PageContent(strokes: page.strokes.filter { sel.strokeIDs.contains($0.id) },
                                    texts: page.texts.filter { sel.textIDs.contains($0.id) },
                                    images: page.images.filter { sel.imageIDs.contains($0.id) },
                                    tapes: page.tapes.filter { sel.tapeIDs.contains($0.id) })
            items.transformAll(by: CGAffineTransform(translationX: 18, y: 18), scale: 1, angle: 0)
            items.renewIDs(layer: nil)
            page.strokes += items.strokes
            page.texts += items.texts
            page.images += items.images
            page.tapes += items.tapes
            duplicated = items
        }
        if let duplicated, !duplicated.isEmpty {
            selection = LassoSelection(pageIndex: sel.pageIndex,
                strokeIDs: Set(duplicated.strokes.map(\.id)),
                textIDs: Set(duplicated.texts.map(\.id)),
                imageIDs: Set(duplicated.images.map(\.id)),
                tapeIDs: Set(duplicated.tapes.map(\.id)),
                bounds: sel.bounds.offsetBy(dx: 18, dy: 18))
            isSelectionToolbarVisible = false
            selectionCanvas?.adoptSelection(selection)
        } else {
            clearSelection()
        }
    }

    func recolorSelection(hex: String) {
        isSelectionToolbarVisible = false
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let selection else { return }
        mutateContent(page: selection.pageIndex) { content in
            let hasOutlineStrokes = content.strokes.contains {
                selection.strokeIDs.contains($0.id) && $0.isFillOnlyRegion != true
            }
            content.strokes = content.strokes.map { stroke in
                guard selection.strokeIDs.contains(stroke.id),
                      stroke.tool != .highlighter else { return stroke }
                if hasOutlineStrokes && stroke.isFillOnlyRegion == true { return stroke }
                var copy = stroke; copy.colorHex = hex; return copy
            }
            content.texts = content.texts.map { text in
                guard selection.textIDs.contains(text.id) else { return text }
                var copy = text
                copy.colorHex = hex
                copy.runs = text.runs?.map { run in var updated = run; updated.color = hex; return updated }
                return copy
            }
            content.tapes = content.tapes.map { tape in
                guard selection.tapeIDs.contains(tape.id) else { return tape }
                var copy = tape
                copy.colorHex = hex
                return copy
            }
        }
    }

    var selectedPrimaryStroke: InkStroke? {
        guard let selection, !selection.strokeIDs.isEmpty else { return nil }
        return ink.content(for: selection.pageIndex).strokes.first {
            selection.strokeIDs.contains($0.id) && $0.isFillOnlyRegion != true
        } ?? ink.content(for: selection.pageIndex).strokes.first { selection.strokeIDs.contains($0.id) }
    }

    var selectedStrokeLineStyle: StrokeLineStyle? {
        guard let s = selectedPrimaryStroke else { return nil }
        if let explicit = s.lineStyle { return explicit }
        return (s.tool == .highlighter || s.tool == .ballpoint || s.tool == .shape || s.shapeKind != nil) ? .uniform : .variable
    }

    /// Notability Lasso → Style: change selected strokes' line style (uniform / variable / dashed / dotted).
    func restyleSelection(lineStyle: StrokeLineStyle) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let selection, !selection.strokeIDs.isEmpty else { return }
        mutateContent(page: selection.pageIndex) { content in
            content.strokes = content.strokes.map { stroke in
                guard selection.strokeIDs.contains(stroke.id), stroke.isFillOnlyRegion != true else { return stroke }
                var copy = stroke
                copy.lineStyle = lineStyle
                return copy
            }
        }
    }

    /// Notability Lasso → Style: adjust selected strokes' thickness without scaling geometry.
    func adjustSelectionStrokeWidth(factor: Double) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let selection, !selection.strokeIDs.isEmpty, factor > 0 else { return }
        mutateContent(page: selection.pageIndex) { content in
            content.strokes = content.strokes.map { stroke in
                guard selection.strokeIDs.contains(stroke.id), stroke.isFillOnlyRegion != true else { return stroke }
                var copy = stroke
                let range = stroke.tool.widthRange
                let newBase = min(max(stroke.baseWidth * factor, range.lowerBound), range.upperBound)
                let appliedRatio = stroke.baseWidth > 1e-6 ? (newBase / stroke.baseWidth) : factor
                copy.baseWidth = newBase
                if let spine = stroke.bakedSpine {
                    copy.bakedSpine = spine.map {
                        BakedInkNode(x: $0.x, y: $0.y, w: $0.w * appliedRatio, a: $0.a)
                    }
                }
                return copy
            }
        }
    }

    /// Scales selection around its bounds center while keeping the lasso selection active.
    func scaleSelection(factor: Double) {
        isSelectionToolbarVisible = false
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard var currentSelection = selection, factor > 0, abs(factor - 1) > 0.01 else { return }
        let centerX = currentSelection.bounds.midX
        let centerY = currentSelection.bounds.midY
        func scaled(_ value: Double, center: Double) -> Double {
            center + (value - center) * factor
        }
        let editableLayers = editableLayerIDSet
        mutateContent(page: currentSelection.pageIndex) { content in
            let effective = self.shouldSuppressOverlaidCompanions(for: currentSelection) ? currentSelection : content.selectionWithOverlaidContent(for: currentSelection, editableLayerIDs: editableLayers, defaultLayerID: ink.layers.first?.id)
            content.strokes = content.strokes.map { stroke in
                guard effective.strokeIDs.contains(stroke.id) else { return stroke }
                var copy = stroke
                copy.baseWidth = stroke.baseWidth * factor
                copy.points = stroke.points.map {
                    var point = $0
                    point.x = scaled(point.x, center: centerX)
                    point.y = scaled(point.y, center: centerY)
                    return point
                }
                if let spine = stroke.bakedSpine {
                    copy.bakedSpine = spine.map {
                        BakedInkNode(x: scaled($0.x, center: centerX), y: scaled($0.y, center: centerY), w: $0.w * factor, a: $0.a)
                    }
                }
                return copy
            }
            content.texts = content.texts.map { text in
                guard effective.textIDs.contains(text.id) else { return text }
                var copy = text
                copy.x = scaled(text.x, center: centerX)
                copy.y = scaled(text.y, center: centerY)
                copy.width = text.width * factor
                copy.fontSize = text.fontSize * factor
                copy.minimumHeight = text.minimumHeight.map { $0*factor }
                return copy
            }
            content.images = content.images.map { image in
                guard effective.imageIDs.contains(image.id) else { return image }
                var copy = image
                copy.x = scaled(image.x, center: centerX)
                copy.y = scaled(image.y, center: centerY)
                copy.width = image.width * factor
                copy.height = image.height * factor
                return copy
            }
            content.tapes = content.tapes.map { tape in
                guard effective.tapeIDs.contains(tape.id) else { return tape }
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
        let newW = currentSelection.bounds.width * factor
        let newH = currentSelection.bounds.height * factor
        currentSelection.bounds = CGRect(x: centerX - newW / 2, y: centerY - newH / 2,
                                         width: newW, height: newH)
        selection = currentSelection
        scaleTokenCounter += 1
        selectionScaleEvent = SelectionScaleEvent(
            token: scaleTokenCounter,
            factor: factor,
            center: CGPoint(x: centerX, y: centerY)
        )
    }

    // MARK: Text annotations

    func textTap(page: Int, point: CGPoint, target: UUID? = nil, create: Bool = false) {
        let texts = ink.texts(for: page)
        if !create, let target {
            guard let hit = texts.last(where: { $0.id == target }),
                  ink.isEditable(layerID: hit.layerID) else { return }
            editingText = hit
            pendingTextPoint = nil
        } else if !create, let hit = texts.last(where: { text in
            ink.isEditable(layerID: text.layerID)
                && StrokeRenderer.actualTextRect(text).insetBy(dx: -8, dy: -6).contains(point)
        }) {
            editingText = hit
            pendingTextPoint = nil
        } else {
            guard ink.isEditable(layerID: ink.activeLayer.id) else { return }
            editingText = nil
            pendingTextPoint = point
        }
        editingTextPage = page
        showTextEditor = true
    }

    @discardableResult
    func toggleTextCheckbox(page: Int, textID: UUID, checkboxLocation: Int) -> Bool {
        let texts = ink.texts(for: page)
        guard let target = texts.first(where: { $0.id == textID }),
              ink.isEditable(layerID: target.layerID),
              target.locked != true else { return false }
        let styled = NSMutableAttributedString(attributedString: StrokeRenderer.styledText(target))
        let ns = styled.string as NSString
        guard checkboxLocation >= 0, checkboxLocation + 2 <= ns.length else { return false }
        let prefix = ns.substring(with: NSRange(location: checkboxLocation, length: 2))
        guard prefix == "☐ " || prefix == "☑ " else { return false }
        let willCheck = (prefix == "☐ ")
        let para = ns.paragraphRange(for: NSRange(location: checkboxLocation, length: 0))

        var glyphAttrs = styled.attributes(at: checkboxLocation, effectiveRange: nil)
        glyphAttrs.removeValue(forKey: .strikethroughStyle)
        styled.replaceCharacters(
            in: NSRange(location: checkboxLocation, length: 1),
            with: NSAttributedString(string: willCheck ? "☑" : "☐", attributes: glyphAttrs)
        )
        let bodyStart = checkboxLocation + 2
        let rawPara = (styled.string as NSString).substring(with: para)
        let bodyEnd = NSMaxRange(para) - (rawPara.hasSuffix("\n") ? 1 : 0)
        if bodyEnd > bodyStart {
            let bodyRange = NSRange(location: bodyStart, length: bodyEnd - bodyStart)
            let snap = NSAttributedString(attributedString: styled.attributedSubstring(from: bodyRange))
            snap.enumerateAttributes(in: NSRange(location: 0, length: snap.length)) { attrs, sub, _ in
                var next = attrs
                let absRange = NSRange(location: bodyStart + sub.location, length: sub.length)
                let curColor = (attrs[.foregroundColor] as? UIColor) ?? (target.paper?.isDarkBackground == true ? .white : UIColor(hex: target.colorHex))
                if willCheck {
                    next[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                    next[.foregroundColor] = curColor.withAlphaComponent(0.48)
                } else {
                    next.removeValue(forKey: .strikethroughStyle)
                    next[.foregroundColor] = curColor.withAlphaComponent(1.0)
                }
                styled.setAttributes(next, range: absRange)
            }
        }
        let updatedRuns = BoxRun.capture(styled, base: target.fontSize)
        let updatedText = styled.string
        mutateContent(page: page) { content in
            guard let idx = content.texts.firstIndex(where: { $0.id == textID }) else { return }
            content.texts[idx].text = updatedText
            content.texts[idx].runs = updatedRuns
        }
        return true
    }

    @discardableResult
    func saveText(_ text: String, origin: CGPoint? = nil, width: Double? = nil, rotation: Double? = nil,
                  runs: [BoxRun], paper: BoxPaper?, minimumHeight: Double,
                  locked: Bool = false, preserveEmpty: Bool = false) -> UUID? {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldKeep = !trimmed.isEmpty || preserveEmpty
        var savedID: UUID? = nil
        if let editing = editingText {
            mutateContent(page: editingTextPage) { content in
                if !shouldKeep {
                    content.texts.removeAll { $0.id == editing.id }
                } else if let index = content.texts.firstIndex(where: { $0.id == editing.id }) {
                    if let origin { content.texts[index].x = origin.x; content.texts[index].y = origin.y }
                    if let width { content.texts[index].width = width }
                    if let rotation { content.texts[index].rotation = rotation }
                    content.texts[index].text = text
                    content.texts[index].fontSize = settings.width(for: .text)
                    content.texts[index].colorHex = settings.colorHex(for: .text)
                    content.texts[index].bold = settings.textBold
                    content.texts[index].runs = runs
                    content.texts[index].paper = paper
                    content.texts[index].minimumHeight = minimumHeight
                    content.texts[index].locked = locked ? true : nil
                    savedID = editing.id
                }
            }
        } else if let point = pendingTextPoint, shouldKeep {
            let annotation = TextAnnotation(
                rotation: rotation, text: text,
                x: Double((origin ?? point).x), y: Double((origin ?? point).y),
                width: width ?? 320,
                fontSize: settings.width(for: .text),
                colorHex: settings.colorHex(for: .text),
                bold: settings.textBold, runs: runs, paper: paper, minimumHeight: minimumHeight,
                locked: locked ? true : nil,
                layerID: ink.activeLayer.id)
            mutateContent(page: editingTextPage) { content in
                content.texts.append(annotation)
            }
            savedID = annotation.id
        }
        editingText = nil
        pendingTextPoint = nil
        showTextEditor = false
        return savedID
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
        let finishTrace = traceMutation()
        defer { finishTrace() }
        var tape = tape
        if tape.layerID == nil { tape.layerID = ink.activeLayer.id }
        mutateContent(page: page) { content in
            content.tapes.append(tape)
        }
    }

    func addTapesAcrossPages(_ entries: [(Int, TapeAnnotation)]) {
        guard !entries.isEmpty else { return }
        let finishTrace = traceMutation()
        defer { finishTrace() }
        snapshotForUndo()
        for (page, rawTape) in entries {
            var tape = rawTape
            if tape.layerID == nil { tape.layerID = ink.activeLayer.id }
            var content = ink.content(for: page)
            content.tapes.append(tape)
            ink.setContent(content, for: page)
            _ = bumpPageRevision(page)
        }
        inkVersion += 1
        scheduleSave()
    }

    func toggleTape(page: Int, tapeID: UUID) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        mutateContent(page: page) { content in
            if let index = content.tapes.firstIndex(where: { $0.id == tapeID }),
               ink.isEditable(layerID: content.tapes[index].layerID) {
                content.tapes[index].revealed.toggle()
            }
        }
    }

    var currentPageHasTapes: Bool {
        !ink.tapes(for: currentPage).isEmpty
    }

    var allCurrentTapesRevealed: Bool {
        let tapes = ink.tapes(for: currentPage)
        return !tapes.isEmpty && tapes.allSatisfy(\.revealed)
    }

    /// Notability Tape Active Recall: reveal or re-cover all tape strips on the current page.
    func revealAllTapes(revealed: Bool) {
        guard currentPageHasTapes else { return }
        let finishTrace = traceMutation()
        defer { finishTrace() }
        mutateContent(page: currentPage) { content in
            for idx in content.tapes.indices where ink.isEditable(layerID: content.tapes[idx].layerID) {
                content.tapes[idx].revealed = revealed
            }
        }
    }



    // MARK: Image insert

    enum ImageAction { case front, back, flipX, flipY, fit }
    var selectedImageAnnotation: ImageAnnotation? {
        guard let selection, selection.count == 1, let id = selection.imageIDs.first else { return nil }
        let images = ink.images(for: selection.pageIndex)
        guard let image = images.first(where: { $0.id == id }),
              ink.isEditable(layerID: image.layerID) else { return nil }
        return image
    }

    func cropSelectedImage(cropRect: NormalizedCropRect?, cropMaskPoints: [NormalizedCropPoint]?) {
        guard let selection, selection.count == 1, let id = selection.imageIDs.first else { return }
        let page = selection.pageIndex
        let images = ink.images(for: page)
        guard let index = images.firstIndex(where: { $0.id == id }),
              ink.isEditable(layerID: images[index].layerID) else { return }
        var image = images[index]
        let oldCrop = image.cropRect?.clamped() ?? .full
        let newCrop = cropRect?.clamped() ?? .full
        let cleanMask: [NormalizedCropPoint]? = (cropMaskPoints?.count ?? 0) >= 3 ? cropMaskPoints : nil

        let fullW = image.width / max(oldCrop.width, 0.0001)
        let fullH = image.height / max(oldCrop.height, 0.0001)
        let newW = fullW * newCrop.width
        let newH = fullH * newCrop.height

        let mx = image.mirroredX == true
        let my = image.mirroredY == true
        let oldVisMinX = mx ? (1.0 - (oldCrop.x + oldCrop.width)) : oldCrop.x
        let newVisMinX = mx ? (1.0 - (newCrop.x + newCrop.width)) : newCrop.x
        let oldVisMinY = my ? (1.0 - (oldCrop.y + oldCrop.height)) : oldCrop.y
        let newVisMinY = my ? (1.0 - (newCrop.y + newCrop.height)) : newCrop.y

        let localDX = (newVisMinX - oldVisMinX) * fullW
        let localDY = (newVisMinY - oldVisMinY) * fullH
        let angle = image.rotation ?? 0
        let worldDX = localDX * cos(angle) - localDY * sin(angle)
        let worldDY = localDX * sin(angle) + localDY * cos(angle)

        image.x += worldDX
        image.y += worldDY
        image.width = newW
        image.height = newH
        image.cropRect = (newCrop.isFull && cleanMask == nil) ? nil : newCrop
        image.cropMaskPoints = cleanMask

        mutateContent(page: page) { content in
            if let idx = content.images.firstIndex(where: { $0.id == id }) {
                content.images[idx] = image
            }
        }
        var updated = selection
        updated.bounds = StrokeRenderer.rotatedBounds(
            CGRect(x: image.x, y: image.y, width: image.width, height: image.height),
            image.rotation
        )
        self.selection = updated
        selectionCanvas?.adoptSelection(updated)
    }

    func resetSelectedImageCrop() {
        cropSelectedImage(cropRect: nil, cropMaskPoints: nil)
    }

    @Published var isConvertingImageToInk = false

    private final class ImageToInkCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private var activeImageToInkTaskID: UUID?
    private var activeImageToInkCancelFlag: ImageToInkCancelFlag?

    private static func imageMatchesConversionSnapshot(_ lhs: ImageAnnotation, _ rhs: ImageAnnotation) -> Bool {
        lhs.id == rhs.id
            && lhs.imageBase64 == rhs.imageBase64
            && lhs.sourceImageFilename == rhs.sourceImageFilename
            && lhs.layerID == rhs.layerID
            && abs(lhs.x - rhs.x) < 1e-4
            && abs(lhs.y - rhs.y) < 1e-4
            && abs(lhs.width - rhs.width) < 1e-4
            && abs(lhs.height - rhs.height) < 1e-4
            && abs((lhs.rotation ?? 0) - (rhs.rotation ?? 0)) < 1e-4
            && (lhs.mirroredX ?? false) == (rhs.mirroredX ?? false)
            && (lhs.mirroredY ?? false) == (rhs.mirroredY ?? false)
            && lhs.cropRect == rhs.cropRect
            && lhs.cropMaskPoints == rhs.cropMaskPoints
    }

    /// Atomically replaces the selected image with editable vector ink strokes in a single `mutateContent` transaction.
    /// Single undo restores the original image and removes all generated strokes; redo restores the strokes.
    /// Aborts safely (keeping the original image untouched) if conversion fails, overflows stroke cap, or state changes mid-flight.
    func convertSelectedImageToInk() {
        guard !isConvertingImageToInk,
              let selection, selection.count == 1, let id = selection.imageIDs.first,
              let snapshot = selectedImageAnnotation else { return }
        guard ink.isEditable(layerID: snapshot.layerID) else {
            showGestureToast(L10n("该图片所在图层已锁定"))
            return
        }

        // Internal lifecycle guard for any stale in-flight conversion.
        activeImageToInkCancelFlag?.cancel()
        let taskID = UUID()
        let cancelFlag = ImageToInkCancelFlag()
        activeImageToInkTaskID = taskID
        activeImageToInkCancelFlag = cancelFlag

        let isWhiteboard = item.isWhiteboard
        let targetDocumentID = item.id
        let targetPageIndex = selection.pageIndex
        let targetPageID = isWhiteboard ? nil : pageID(for: targetPageIndex)

        let sourceImageURL = store.highResImageURL(for: snapshot, in: item)
        isConvertingImageToInk = true
        showGestureToast(L10n("正在转为墨水…"))

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var lastReportedPct = -1
            let result = ImageToInkConverter.convertDetailed(
                snapshot,
                sourceImageURL: sourceImageURL,
                isCancelled: { cancelFlag.isCancelled },
                onProgress: { progress in
                    let pct = max(1, min(99, Int((progress * 100.0).rounded())))
                    guard pct >= lastReportedPct + 8 || pct == 99 else { return }
                    lastReportedPct = pct
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.activeImageToInkTaskID == taskID, !cancelFlag.isCancelled else { return }
                        self.showGestureToast(L10nFormat("正在转为墨水 %d%%", pct))
                    }
                }
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.activeImageToInkTaskID == taskID, !cancelFlag.isCancelled else { return }
                self.activeImageToInkTaskID = nil
                self.activeImageToInkCancelFlag = nil
                self.isConvertingImageToInk = false

                guard !result.wasCancelled, self.item.id == targetDocumentID else { return }
                guard !result.strokes.isEmpty else {
                    self.showGestureToast(L10n("未识别到可转换的笔迹"))
                    return
                }

                // Re-resolve page by stable UUID (handles page insert/delete/reorder during conversion).
                let resolvedPage: Int?
                if isWhiteboard {
                    resolvedPage = 0
                } else if let targetPageID {
                    resolvedPage = self.pageIndex(for: targetPageID)
                } else {
                    resolvedPage = targetPageIndex
                }
                guard let page = resolvedPage else {
                    self.showGestureToast(L10n("目标页面已不存在，已取消转换"))
                    return
                }

                // Re-validate image presence, unmodified geometry/crop, and editable layer status.
                guard let currentImage = self.ink.images(for: page).first(where: { $0.id == id }),
                      self.ink.isEditable(layerID: currentImage.layerID),
                      Self.imageMatchesConversionSnapshot(currentImage, snapshot) else {
                    self.showGestureToast(L10n("图片已修改或图层已锁定，已取消本次转换"))
                    return
                }

                // Atomic transaction: remove original image & insert vector strokes together for 1-step undo/redo.
                self.mutateContent(page: page) { content in
                    content.images.removeAll { $0.id == id }
                    content.strokes.append(contentsOf: result.strokes)
                }

                // Only update active selection when the user is still viewing the target page.
                let isViewingTargetPage = isWhiteboard
                    || (self.currentPage == page && (self.selectionCanvas == nil || self.selectionCanvas?.pageIndex == page))
                if isViewingTargetPage {
                    let updatedPage = self.ink.content(for: page)
                    let unionBounds = result.strokes.reduce(CGRect.null) { acc, s in
                        acc.union(InkGeometry.strokeBounds(s))
                    }
                    var newSelection = LassoSelection(pageIndex: page)
                    newSelection.strokeIDs = Set(result.strokes.map(\.id))
                    newSelection.bounds = unionBounds.isNull
                        ? StrokeRenderer.rotatedBounds(CGRect(x: snapshot.x, y: snapshot.y, width: snapshot.width, height: snapshot.height), snapshot.rotation)
                        : unionBounds
                    self.selection = newSelection
                    if let canvas = self.selectionCanvas, canvas.pageIndex == page {
                        canvas.appliedContentRevision = self.pageRevision(for: page)
                        canvas.content = updatedPage
                        canvas.adoptSelection(newSelection)
                        canvas.refresh()
                    }
                }
                self.showGestureToast(L10nFormat("已转为 %d 条墨水笔迹", result.strokes.count))
            }
        }
    }

    func editSelectedImage(_ action: ImageAction) {
        guard let selection, selection.count == 1, let id = selection.imageIDs.first else { return }
        let page = selection.pageIndex
        let images = ink.images(for: page)
        guard let index = images.firstIndex(where: { $0.id == id }),
              ink.isEditable(layerID: images[index].layerID) else { return }
        let oldImage = images[index]
        var image = oldImage
        var fitFactor: Double = 1.0
        switch action {
        case .flipX: image.mirroredX = !(image.mirroredX ?? false)
        case .flipY: image.mirroredY = !(image.mirroredY ?? false)
        case .fit:
            let area = item.isWhiteboard ? whiteboardViewportRect : CGRect(origin: .zero, size: pageSize(page))
            guard !area.isEmpty, image.width > 0, image.height > 0 else { return }
            let factor = min(area.width/image.width, area.height/image.height) * 0.94
            fitFactor = factor
            image.width *= factor
            image.height *= factor
            image.rotation = nil
            image.x = area.midX - image.width/2
            image.y = area.midY - image.height/2
        case .front, .back: break
        }
        let editableLayers = editableLayerIDSet
        mutateContent(page: page) { content in
            let companions = self.shouldSuppressOverlaidCompanions(for: selection) ? LassoSelection(pageIndex: page) : content.overlaidCompanions(for: selection, editableLayerIDs: editableLayers, defaultLayerID: ink.layers.first?.id)
            content.images.remove(at: index)
            switch action {
            case .front: content.images.append(image)
            case .back: content.images.insert(image, at: 0)
            default: content.images.insert(image, at: index)
            }
            if !companions.isEmpty {
                switch action {
                case .flipX:
                    let flip = PageContent.imageFlipTransform(for: oldImage, horizontal: true)
                    content.transformAll(by: flip, scale: 1.0, angle: 0, selection: companions)
                case .flipY:
                    let flip = PageContent.imageFlipTransform(for: oldImage, horizontal: false)
                    content.transformAll(by: flip, scale: 1.0, angle: 0, selection: companions)
                case .fit:
                    let oldRot = oldImage.rotation ?? 0
                    let oldToWorld = CGAffineTransform(translationX: oldImage.x, y: oldImage.y).rotated(by: oldRot)
                    let newToWorld = CGAffineTransform(translationX: image.x, y: image.y)
                        .scaledBy(x: fitFactor, y: fitFactor)
                    let fitTransform = oldToWorld.inverted().concatenating(newToWorld)
                    content.transformAll(by: fitTransform, scale: fitFactor, angle: -oldRot, selection: companions)
                case .front, .back:
                    break
                }
            }
        }
        selectObjects(in: PageContent(images: [image]), page: page, showTools: false)
    }

    func insertImage(_ image: UIImage) {
        guard ink.isEditable(layerID: ink.activeLayer.id) else { errorMessage = L10n("请先选择可编辑图层"); return }
        let aspect = image.size.height / max(image.size.width, 1)
        let targetX: CGFloat
        let targetY: CGFloat
        let width: CGFloat
        var insertPage = currentPage

        if item.isWhiteboard {
            width = min(whiteboardViewportRect.width * 0.58, whiteboardViewportRect.height * 0.6 / max(aspect, 0.01))
            let height = width * aspect
            targetX = whiteboardViewportRect.midX - width / 2
            targetY = whiteboardViewportRect.midY - height / 2
        } else if let pdfView = linkedPDFs.allObjects.first(where: { $0.window != nil && !$0.bounds.isEmpty }),
                  let doc = pdfView.document,
                  let centerPage = pdfView.page(for: CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY), nearest: true) ?? pdfView.currentPage {
            let pageIdx = doc.index(for: centerPage)
            if pageIdx != NSNotFound && pageIdx >= 0 && pageIdx < pageCount {
                insertPage = pageIdx
            }
            let crop = centerPage.bounds(for: .cropBox)
            let pSize = crop.size
            let visibleInPDF = pdfView.convert(pdfView.bounds, to: centerPage)
            let visW = min(pSize.width, max(80, visibleInPDF.width))
            let visH = min(pSize.height, max(80, visibleInPDF.height))
            width = min(visW * 0.62, visH * 0.56 / max(aspect, 0.01), pSize.width * 0.68)
            let height = width * aspect
            let centerPDF = pdfView.convert(CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY), to: centerPage)
            let centerPageX = centerPDF.x - crop.minX
            let centerPageY = crop.height - (centerPDF.y - crop.minY)
            // Keep center inside the visible page bounds while honoring exact viewport center!
            let clampedCenterX = min(max(centerPageX, width * 0.5), max(width * 0.5, pSize.width - width * 0.5))
            let clampedCenterY = min(max(centerPageY, height * 0.5), max(height * 0.5, pSize.height - height * 0.5))
            targetX = clampedCenterX - width / 2
            targetY = clampedCenterY - height / 2
        } else {
            let pSize = pageSize(insertPage)
            width = min(pSize.width * 0.58, pSize.height * 0.6 / max(aspect, 0.01))
            let height = width * aspect
            targetX = (pSize.width - width) / 2
            targetY = (pSize.height - height) / 2
        }

        prepareAndInsertImage(
            image,
            targetPage: insertPage,
            origin: CGPoint(x: targetX, y: targetY),
            width: width,
            height: width * aspect,
            showTools: true
        )
    }

    /// Resizes, pre-decodes, and Base64-encodes an image off the main thread so picker dismissal and canvas drag never stall;
    /// persists the full high-resolution source copy asynchronously in the background without triggering a canvas redraw.
    private func prepareAndInsertImage(
        _ image: UIImage,
        targetPage: Int,
        origin: CGPoint,
        width: CGFloat,
        height: CGFloat,
        showTools: Bool
    ) {
        let activeLayerID = ink.activeLayer.id
        let roundedMedia = !UserDefaults.standard.bool(forKey: "sharpMedia")
        let annotationID = UUID()
        let itemSnapshot = item
        let storeRef = store

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let maxDimension: CGFloat = 1600
            let scale = min(1, maxDimension / max(image.size.width, image.size.height, 1))
            let resized: UIImage
            if scale < 1 || image.imageOrientation != .up || image.scale != 1 {
                let size = CGSize(width: max(1, floor(image.size.width * scale)),
                                  height: max(1, floor(image.size.height * scale)))
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    image.draw(in: CGRect(origin: .zero, size: size))
                }
            } else {
                resized = image
            }
            guard let data = resized.jpegData(compressionQuality: 0.84) else {
                DispatchQueue.main.async {
                    self?.errorMessage = L10n("图片处理失败。")
                }
                return
            }
            let base64 = data.base64EncodedString()
            let decoded = resized.preparingForDisplay() ?? resized
            StrokeRenderer.cacheImage(decoded, for: annotationID)

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let finishTrace = self.traceMutation()
                defer { finishTrace() }
                let annotation = ImageAnnotation(
                    roundedMedia: roundedMedia,
                    id: annotationID,
                    imageBase64: base64,
                    sourceImageFilename: nil,
                    x: origin.x,
                    y: origin.y,
                    width: width,
                    height: height,
                    layerID: activeLayerID
                )
                self.mutateContent(page: targetPage) { content in
                    content.images.append(annotation)
                }
                self.selectObjects(
                    in: PageContent(images: [annotation]),
                    page: targetPage,
                    showTools: showTools,
                    isFreshlyInserted: true
                )

                // Persist the high-resolution copy asynchronously without blocking UI or invalidating the canvas.
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    guard let hdFilename = storeRef.saveHighResImage(image, for: itemSnapshot, id: annotationID) else { return }
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        // Locate the annotation (it may have been dragged to another page in the meantime).
                        var pageContent = self.ink.content(for: targetPage)
                        if let idx = pageContent.images.firstIndex(where: { $0.id == annotationID }) {
                            pageContent.images[idx].sourceImageFilename = hdFilename
                            self.ink.setContent(pageContent, for: targetPage)
                            self.scheduleSave()
                            return
                        }
                        for key in self.ink.imagePages.keys {
                            guard let pIdx = Int(key), pIdx != targetPage else { continue }
                            var other = self.ink.content(for: pIdx)
                            if let idx = other.images.firstIndex(where: { $0.id == annotationID }) {
                                other.images[idx].sourceImageFilename = hdFilename
                                self.ink.setContent(other, for: pIdx)
                                self.scheduleSave()
                                return
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Layers

    private func clearActiveLayerInteraction() {
        if showTextEditor {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        if selection != nil {
            clearSelection()
        }
        if selectedPDFMarkup != nil {
            selectedPDFMarkup = nil
        }
    }

    private func syncLayerLocksForActiveLayer(_ activeID: UUID?) {
        guard let activeID else { return }
        for i in ink.layers.indices {
            ink.layers[i].locked = (ink.layers[i].id != activeID)
        }
    }

    func selectLayer(_ layer: InkLayer) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        if ink.activeLayerID != layer.id {
            clearActiveLayerInteraction()
        }
        ink.activeLayerID = layer.id
        syncLayerLocksForActiveLayer(layer.id)
        bumpAllPageRevisions()
        inkVersion += 1
        scheduleSave()
    }

    func addLayer() {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        clearActiveLayerInteraction()
        snapshotForUndo()
        let layer = InkLayer(name: L10nFormat("图层 %d", ink.layers.count + 1))
        ink.layers.append(layer)
        ink.activeLayerID = layer.id
        syncLayerLocksForActiveLayer(layer.id)
        bumpAllPageRevisions()
        inkVersion += 1
        persistInk()
    }

    func updateLayer(_ layer: InkLayer) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let index = ink.layers.firstIndex(where: { $0.id == layer.id }) else { return }
        if layer.id == ink.activeLayer.id && (!layer.visible || layer.locked) {
            clearActiveLayerInteraction()
        }
        ink.layers[index] = layer
        bumpAllPageRevisions()
        inkVersion += 1
        scheduleSave()
    }

    func moveLayer(_ layer: InkLayer, up: Bool) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let index = ink.layers.firstIndex(where: { $0.id == layer.id }) else { return }
        let target = up ? index + 1 : index - 1
        guard ink.layers.indices.contains(target) else { return }
        snapshotForUndo()
        if min(index,target) == 0 { preserveBottomLayer() }
        ink.layers.swapAt(index, target)
        bumpAllPageRevisions()
        inkVersion += 1
        scheduleSave()
    }

    func moveLayers(fromReversedOffsets source: IndexSet, toReversedOffset destination: Int) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard ink.layers.count > 1 else { return }
        snapshotForUndo()
        preserveBottomLayer()
        var reversed = Array(ink.layers.reversed())
        reversed.move(fromOffsets: source, toOffset: destination)
        ink.layers = Array(reversed.reversed())
        bumpAllPageRevisions()
        inkVersion += 1
        scheduleSave()
    }

    private func allExistingPageIndices() -> [Int] {
        var indices = Set(0..<max(pageCount, 1))
        for key in ink.pages.keys { if let p = Int(key) { indices.insert(p) } }
        for key in ink.textPages.keys { if let p = Int(key) { indices.insert(p) } }
        for key in ink.imagePages.keys { if let p = Int(key) { indices.insert(p) } }
        for key in ink.tapePages.keys { if let p = Int(key) { indices.insert(p) } }
        for key in ink.markupPages.keys { if let p = Int(key) { indices.insert(p) } }
        return indices.sorted()
    }

    func clearLayerOnCurrentPage(_ layer: InkLayer) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let page = currentPage
        let bottomID = ink.layers.first?.id
        var content = ink.content(for: page)
        let original = content
        content.strokes.removeAll { ($0.layerID ?? bottomID) == layer.id }
        content.texts.removeAll { ($0.layerID ?? bottomID) == layer.id }
        content.images.removeAll { ($0.layerID ?? bottomID) == layer.id }
        content.tapes.removeAll { ($0.layerID ?? bottomID) == layer.id }
        content.pdfMarkups.removeAll { ($0.layerID ?? bottomID) == layer.id }
        guard content != original else { return }
        if layer.id == ink.activeLayer.id {
            clearActiveLayerInteraction()
        }
        snapshotForUndo()
        ink.setContent(content, for: page)
        _ = bumpPageRevision(page)
        inkVersion += 1
        persistInk()
    }

    func clearLayerOnAllPages(_ layer: InkLayer) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let bottomID = ink.layers.first?.id
        var anyChanged = false
        for page in allExistingPageIndices() {
            let content = ink.content(for: page)
            let hasMatch = content.strokes.contains { ($0.layerID ?? bottomID) == layer.id }
                || content.texts.contains { ($0.layerID ?? bottomID) == layer.id }
                || content.images.contains { ($0.layerID ?? bottomID) == layer.id }
                || content.tapes.contains { ($0.layerID ?? bottomID) == layer.id }
                || content.pdfMarkups.contains { ($0.layerID ?? bottomID) == layer.id }
            if hasMatch { anyChanged = true; break }
        }
        guard anyChanged else { return }
        if layer.id == ink.activeLayer.id {
            clearActiveLayerInteraction()
        }
        snapshotForUndo()
        for page in allExistingPageIndices() {
            var content = ink.content(for: page)
            content.strokes.removeAll { ($0.layerID ?? bottomID) == layer.id }
            content.texts.removeAll { ($0.layerID ?? bottomID) == layer.id }
            content.images.removeAll { ($0.layerID ?? bottomID) == layer.id }
            content.tapes.removeAll { ($0.layerID ?? bottomID) == layer.id }
            content.pdfMarkups.removeAll { ($0.layerID ?? bottomID) == layer.id }
            ink.setContent(content, for: page)
        }
        bumpAllPageRevisions()
        inkVersion += 1
        persistInk()
    }

    func duplicateLayer(_ layer: InkLayer) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        guard let index = ink.layers.firstIndex(where: { $0.id == layer.id }) else { return }
        clearActiveLayerInteraction()
        snapshotForUndo()
        preserveBottomLayer()
        let copiedLayer = InkLayer(
            name: L10nFormat("%@ 副本", layer.name),
            visible: layer.visible,
            locked: false,
            opacity: layer.opacity
        )
        ink.layers.insert(copiedLayer, at: index + 1)
        for page in allExistingPageIndices() {
            var content = ink.content(for: page)
            var groupMap: [UUID: UUID] = [:]
            func mappedGroup(_ gid: UUID?) -> UUID? {
                guard let gid else { return nil }
                if let existing = groupMap[gid] { return existing }
                let fresh = UUID()
                groupMap[gid] = fresh
                return fresh
            }
            var newStrokes: [InkStroke] = []
            for s in content.strokes where s.layerID == layer.id {
                var c = s; c.id = UUID(); c.layerID = copiedLayer.id; c.groupID = mappedGroup(s.groupID)
                newStrokes.append(c)
            }
            var newTexts: [TextAnnotation] = []
            for t in content.texts where t.layerID == layer.id {
                var c = t; c.id = UUID(); c.layerID = copiedLayer.id; c.groupID = mappedGroup(t.groupID)
                newTexts.append(c)
            }
            var newImages: [ImageAnnotation] = []
            for img in content.images where img.layerID == layer.id {
                var c = img; c.id = UUID(); c.layerID = copiedLayer.id; c.groupID = mappedGroup(img.groupID)
                newImages.append(c)
            }
            var newTapes: [TapeAnnotation] = []
            for tape in content.tapes where tape.layerID == layer.id {
                var c = tape; c.id = UUID(); c.layerID = copiedLayer.id; c.groupID = mappedGroup(tape.groupID)
                newTapes.append(c)
            }
            var newMarkups: [PDFTextMarkup] = []
            for m in content.pdfMarkups where m.layerID == layer.id {
                var c = m; c.id = UUID(); c.layerID = copiedLayer.id
                newMarkups.append(c)
            }
            if !newStrokes.isEmpty || !newTexts.isEmpty || !newImages.isEmpty || !newTapes.isEmpty || !newMarkups.isEmpty {
                content.strokes.append(contentsOf: newStrokes)
                content.texts.append(contentsOf: newTexts)
                content.images.append(contentsOf: newImages)
                content.tapes.append(contentsOf: newTapes)
                content.pdfMarkups.append(contentsOf: newMarkups)
                ink.setContent(content, for: page)
            }
        }
        ink.activeLayerID = copiedLayer.id
        syncLayerLocksForActiveLayer(copiedLayer.id)
        bumpAllPageRevisions()
        inkVersion += 1
        persistInk()
    }

    func mergeLayers(_ layerIDs: Set<UUID>) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let orderedSelected = ink.layers.filter { layerIDs.contains($0.id) }
        guard orderedSelected.count >= 2, let target = orderedSelected.first else { return }
        let mergedSet = Set(orderedSelected.map(\.id))
        let layerOrder: [UUID: Int] = Dictionary(uniqueKeysWithValues: orderedSelected.enumerated().map { ($0.element.id, $0.offset) })
        let opacityByLayerID: [UUID: Double] = Dictionary(
            uniqueKeysWithValues: orderedSelected.map { ($0.id, BrushMath.clamp($0.opacity, 0.01, 1.0)) }
        )

        clearActiveLayerInteraction()
        snapshotForUndo()
        preserveBottomLayer()

        // Single fast pass: identify which pages & selected layers actually hold elements.
        let existingPages = allExistingPageIndices()
        var nonEmptySelectedIDs: Set<UUID> = []
        var affectedPages: [Int] = []
        affectedPages.reserveCapacity(existingPages.count)
        for page in existingPages {
            let key = String(page)
            var pageHit = false
            if let arr = ink.pages[key] {
                for s in arr {
                    if let lid = s.layerID, mergedSet.contains(lid) {
                        nonEmptySelectedIDs.insert(lid)
                        pageHit = true
                    }
                }
            }
            if let arr = ink.textPages[key] {
                for t in arr {
                    if let lid = t.layerID, mergedSet.contains(lid) {
                        nonEmptySelectedIDs.insert(lid)
                        pageHit = true
                    }
                }
            }
            if let arr = ink.imagePages[key] {
                for img in arr {
                    if let lid = img.layerID, mergedSet.contains(lid) {
                        nonEmptySelectedIDs.insert(lid)
                        pageHit = true
                    }
                }
            }
            if let arr = ink.tapePages[key] {
                for tp in arr {
                    if let lid = tp.layerID, mergedSet.contains(lid) {
                        nonEmptySelectedIDs.insert(lid)
                        pageHit = true
                    }
                }
            }
            if let arr = ink.markupPages[key] {
                for m in arr {
                    if let lid = m.layerID, mergedSet.contains(lid) {
                        nonEmptySelectedIDs.insert(lid)
                        pageHit = true
                    }
                }
            }
            if pageHit {
                affectedPages.append(page)
            }
        }

        // Preserve layer opacity faithfully:
        // - If all non-empty merged layers share one opacity, keep that exact opacity on `target` (slider stays accurate).
        // - If non-empty merged layers have different opacities, set `target.opacity = 1.0` and bake each source layer's
        //   opacity into its elements' per-object `opacity` so every element keeps its exact rendered translucency.
        let opacityCandidates = nonEmptySelectedIDs.isEmpty
            ? orderedSelected.map { opacityByLayerID[$0.id] ?? 1.0 }
            : nonEmptySelectedIDs.compactMap { opacityByLayerID[$0] }
        let minOp = opacityCandidates.min() ?? 1.0
        let maxOp = opacityCandidates.max() ?? 1.0
        let shouldBakePerElementOpacity = (maxOp - minOp) >= 0.005
        let finalTargetOpacity = shouldBakePerElementOpacity ? 1.0 : maxOp

        func mergedOpacity(_ existing: Double?, from layerID: UUID) -> Double? {
            guard shouldBakePerElementOpacity else { return existing }
            let layerOp = opacityByLayerID[layerID] ?? 1.0
            let combined = BrushMath.clamp((existing ?? 1.0) * layerOp, 0.01, 1.0)
            return combined >= 0.999 ? nil : combined
        }

        // O(N) layer-order stable partition for an array when `content.ranked == false`.
        func reorderByLayerOrder<T>(_ array: inout [T], layerIDOf: (T) -> UUID?) {
            guard orderedSelected.count >= 2 else { return }
            var mergedIndices: [Int] = []
            var buckets = Array(repeating: [T](), count: orderedSelected.count)
            for (idx, item) in array.enumerated() {
                if let lid = layerIDOf(item), let order = layerOrder[lid] {
                    mergedIndices.append(idx)
                    buckets[order].append(item)
                }
            }
            guard mergedIndices.count >= 2 else { return }
            var writeCursor = 0
            for bucket in buckets {
                for item in bucket {
                    array[mergedIndices[writeCursor]] = item
                    writeCursor += 1
                }
            }
        }

        for page in affectedPages {
            var content = ink.content(for: page)
            // Only fall back to `stackRank` if this page is ALREADY ranked OR has genuine cross-category overlap
            // (a lower merged layer holds text/tape/above-image while a higher merged layer holds strokes/under-image).
            var lowestHighCategoryOrder = Int.max
            var highestLowCategoryOrder = -1
            if !content.ranked {
                for t in content.texts {
                    if let lid = t.layerID, let o = layerOrder[lid] { lowestHighCategoryOrder = min(lowestHighCategoryOrder, o) }
                }
                for tp in content.tapes {
                    if let lid = tp.layerID, let o = layerOrder[lid] { lowestHighCategoryOrder = min(lowestHighCategoryOrder, o) }
                }
                for img in content.images where img.aboveContent == true {
                    if let lid = img.layerID, let o = layerOrder[lid] { lowestHighCategoryOrder = min(lowestHighCategoryOrder, o) }
                }
                for s in content.strokes {
                    if let lid = s.layerID, let o = layerOrder[lid] { highestLowCategoryOrder = max(highestLowCategoryOrder, o) }
                }
                for img in content.images where img.aboveContent != true {
                    if let lid = img.layerID, let o = layerOrder[lid] { highestLowCategoryOrder = max(highestLowCategoryOrder, o) }
                }
            }
            let needsStackRank = content.ranked || (lowestHighCategoryOrder < highestLowCategoryOrder)

            if needsStackRank {
                var nextRank = 0
                var rankByID: [UUID: Int] = [:]
                for layer in orderedSelected {
                    let ids = content.stackOrder { $0 == layer.id }
                    for id in ids {
                        rankByID[id] = nextRank
                        nextRank += 1
                    }
                }
                for i in content.strokes.indices {
                    guard let lid = content.strokes[i].layerID, mergedSet.contains(lid) else { continue }
                    content.strokes[i].opacity = mergedOpacity(content.strokes[i].opacity, from: lid)
                    content.strokes[i].layerID = target.id
                    if let r = rankByID[content.strokes[i].id] { content.strokes[i].stackRank = r }
                }
                for i in content.texts.indices {
                    guard let lid = content.texts[i].layerID, mergedSet.contains(lid) else { continue }
                    content.texts[i].opacity = mergedOpacity(content.texts[i].opacity, from: lid)
                    content.texts[i].layerID = target.id
                    if let r = rankByID[content.texts[i].id] { content.texts[i].stackRank = r }
                }
                for i in content.images.indices {
                    guard let lid = content.images[i].layerID, mergedSet.contains(lid) else { continue }
                    content.images[i].opacity = mergedOpacity(content.images[i].opacity, from: lid)
                    content.images[i].layerID = target.id
                    if let r = rankByID[content.images[i].id] { content.images[i].stackRank = r }
                }
                for i in content.tapes.indices {
                    guard let lid = content.tapes[i].layerID, mergedSet.contains(lid) else { continue }
                    content.tapes[i].opacity = mergedOpacity(content.tapes[i].opacity, from: lid)
                    content.tapes[i].layerID = target.id
                    if let r = rankByID[content.tapes[i].id] { content.tapes[i].stackRank = r }
                }
            } else {
                // Fast O(N) path: keeps `content.ranked == false` so GPU/CG batching stays 100% enabled!
                reorderByLayerOrder(&content.strokes) { $0.layerID }
                reorderByLayerOrder(&content.texts) { $0.layerID }
                reorderByLayerOrder(&content.images) { $0.layerID }
                reorderByLayerOrder(&content.tapes) { $0.layerID }
                for i in content.strokes.indices {
                    guard let lid = content.strokes[i].layerID, mergedSet.contains(lid) else { continue }
                    content.strokes[i].opacity = mergedOpacity(content.strokes[i].opacity, from: lid)
                    content.strokes[i].layerID = target.id
                }
                for i in content.texts.indices {
                    guard let lid = content.texts[i].layerID, mergedSet.contains(lid) else { continue }
                    content.texts[i].opacity = mergedOpacity(content.texts[i].opacity, from: lid)
                    content.texts[i].layerID = target.id
                }
                for i in content.images.indices {
                    guard let lid = content.images[i].layerID, mergedSet.contains(lid) else { continue }
                    content.images[i].opacity = mergedOpacity(content.images[i].opacity, from: lid)
                    content.images[i].layerID = target.id
                }
                for i in content.tapes.indices {
                    guard let lid = content.tapes[i].layerID, mergedSet.contains(lid) else { continue }
                    content.tapes[i].opacity = mergedOpacity(content.tapes[i].opacity, from: lid)
                    content.tapes[i].layerID = target.id
                }
            }
            for i in content.pdfMarkups.indices {
                guard let lid = content.pdfMarkups[i].layerID, mergedSet.contains(lid) else { continue }
                if shouldBakePerElementOpacity {
                    let layerOp = opacityByLayerID[lid] ?? 1.0
                    content.pdfMarkups[i].opacity = BrushMath.clamp(content.pdfMarkups[i].opacity * layerOp, 0.05, 1.0)
                }
                content.pdfMarkups[i].layerID = target.id
            }
            ink.setContent(content, for: page)
        }

        if let targetIdx = ink.layers.firstIndex(where: { $0.id == target.id }) {
            ink.layers[targetIdx].opacity = finalTargetOpacity
        }
        ink.layers.removeAll { mergedSet.contains($0.id) && $0.id != target.id }
        ink.activeLayerID = target.id
        syncLayerLocksForActiveLayer(target.id)
        for page in affectedPages {
            _ = bumpPageRevision(page)
        }
        inkVersion += 1
        scheduleSave()
    }

    func deleteLayers(_ layerIDs: Set<UUID>) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let removable = layerIDs.intersection(Set(ink.layers.map(\.id)))
        guard !removable.isEmpty, ink.layers.count - removable.count >= 1 else { return }
        clearActiveLayerInteraction()
        snapshotForUndo()
        preserveBottomLayer()
        ink.layers.removeAll { removable.contains($0.id) }
        for page in allExistingPageIndices() {
            var content = ink.content(for: page)
            content.strokes.removeAll { $0.layerID.map(removable.contains) == true }
            content.texts.removeAll { $0.layerID.map(removable.contains) == true }
            content.images.removeAll { $0.layerID.map(removable.contains) == true }
            content.tapes.removeAll { $0.layerID.map(removable.contains) == true }
            content.pdfMarkups.removeAll { $0.layerID.map(removable.contains) == true }
            ink.setContent(content, for: page)
        }
        if let activeID = ink.activeLayerID, removable.contains(activeID) {
            ink.activeLayerID = ink.layers.last?.id
        }
        syncLayerLocksForActiveLayer(ink.activeLayer.id)
        bumpAllPageRevisions()
        inkVersion += 1
        persistInk()
    }

    func deleteLayer(_ layer: InkLayer) {
        deleteLayers([layer.id])
    }

    func layerContentCount(_ layer: InkLayer) -> Int {
        if counts == nil {
            var result: [UUID: Int] = [:]
            let first = ink.layers.first?.id
            func add(_ id: UUID?) {
                if let key = id ?? first { result[key, default: 0] += 1 }
            }
            for page in ink.pages.values { for element in page { add(element.layerID) } }
            for page in ink.textPages.values { for element in page { add(element.layerID) } }
            for page in ink.imagePages.values { for element in page { add(element.layerID) } }
            for page in ink.tapePages.values { for element in page { add(element.layerID) } }
            for page in ink.markupPages.values { for element in page { add(element.layerID) } }
            counts = result
        }
        return counts?[layer.id] ?? 0
    }

    // MARK: Search (PDF text + TextAnnotation boxes + Handwriting OCR & region locating)

    struct SearchHit: Identifiable {
        var id = UUID()
        var page: Int
        var snippet: String
        var source: String
        var rects: [CGRect] = []
    }

    struct OverviewJump {
        let page:Int
        let keyword:String
        let hits:[SearchHit]
        let complete:Bool
        let session:UUID
    }
    var pendingOverview: OverviewJump?
    @Published var searchHighlights: [Int: [CGRect]] = [:]

    func showSearchHit(_ hit: SearchHit) {
        searchHighlights = [hit.page: hit.rects]
        requestedFocusPage = hit.page
        requestedFocusRect = hit.rects.first
        inkVersion += 1
        goToPage(hit.page)
    }

    func clearSearchHighlights() {
        guard !searchHighlights.isEmpty else { return }
        searchHighlights = [:]
        requestedFocusPage = nil
        requestedFocusRect = nil
        inkVersion += 1
    }

    func searchText(_ query: String) -> [SearchHit] {
        guard !query.isEmpty else { return [] }
        var results: [SearchHit] = []

        // 1) TextAnnotation boxes across all pages / infinite whiteboard.
        for key in ink.textPages.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
            guard let page = Int(key) else { continue }
            for text in ink.texts(for: page)
            where text.text.localizedCaseInsensitiveContains(query) {
                let rect = StrokeRenderer.actualTextRect(text)
                results.append(SearchHit(
                    page: page,
                    snippet: text.text,
                    source: L10n("文本框"),
                    rects: [rect]
                ))
            }
        }

        for (key, images) in ink.imagePages {
            guard let page = Int(key) else { continue }
            for image in images {
                guard let latex = image.latex, latex.localizedCaseInsensitiveContains(query) else { continue }
                results.append(SearchHit(page: page, snippet: latex, source: "LaTeX",
                    rects: [CGRect(x: image.x,y: image.y,width: image.width,height: image.height)]))
            }
        }
        return results
    }

    @MainActor func pdfMatches(_ query: String) async -> [SearchHit] {
        guard !item.isWhiteboard, document != nil else { return [] }
        let url = store.pdfURL(for: item)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let worker = Task.detached(priority: .userInitiated) { () -> [SearchHit] in
            guard let document = PDFDocument(url: url) else { return [] }
            var pdfHits: [SearchHit] = []
            let engine = PDFTextLayoutEngine.shared
            for index in 0..<document.pageCount {
                if Task.isCancelled { return [] }
                guard let page = document.page(at: index) else { continue }
                let engineMatches: [PDFTextLayoutEngine.SearchMatch] = autoreleasepool {
                    engine.searchMatches(query: trimmed, on: page, allowVisionIfNeeded: true)
                }
                if !engineMatches.isEmpty {
                    let allRects = engineMatches.flatMap(\.rects)
                    let snippet = engineMatches.first?.snippet ?? trimmed
                    let source = engineMatches.contains(where: \.usedVisionOCR) ? "PDF OCR" : L10n("PDF 文本")
                    pdfHits.append(SearchHit(page: index, snippet: snippet, source: source, rects: allRects))
                    continue
                }
                // Secondary fallback via PDFKit native selection if layout engine produced no hit
                guard let string = page.string else { continue }
                let text = string as NSString
                var start = 0
                while start < text.length && !Task.isCancelled {
                    let range = text.range(of: trimmed, options: .caseInsensitive, range: NSRange(location: start, length: text.length - start))
                    guard range.location != NSNotFound, range.length > 0 else { break }
                    start = NSMaxRange(range)
                    guard let selection = page.selection(for: range) else { continue }
                    let pageBounds = page.bounds(for: .cropBox)
                    let rect = selection.bounds(for: page)
                    let highlight = CGRect(
                        x: rect.minX - pageBounds.minX,
                        y: pageBounds.height - (rect.maxY - pageBounds.minY),
                        width: rect.width, height: rect.height)
                    if pdfHits.last?.page == index {
                        let last = pdfHits.count - 1
                        pdfHits[last].rects.append(highlight)
                        continue
                    }
                    pdfHits.append(SearchHit(page: index,
                                 snippet: selection.string ?? trimmed,
                                 source: L10n("PDF 文本"),
                                 rects: [highlight]))
                }
            }
            return pdfHits
        }
        return await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
    }

    /// Resolves highlight bounding rects for a single search hit on-demand (e.g. hits reused from
    /// Home global search) without re-running a full-document search across all pages.
    @MainActor func resolveSearchHitRects(_ hit: SearchHit, keyword: String) async -> SearchHit {
        if !hit.rects.isEmpty { return hit }
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return hit }

        // 1) Instant single-page text box / LaTeX match (< 0.5 ms).
        let textRects = searchText(trimmed)
            .filter { $0.page == hit.page && !$0.rects.isEmpty }
            .flatMap(\.rects)
        if !textRects.isEmpty {
            var resolved = hit
            resolved.rects = textRects
            return resolved
        }

        // 2) Single-page PDF layout / OCR / native PDFKit match (only touches `hit.page`).
        if !item.isWhiteboard, document != nil {
            let url = store.pdfURL(for: item)
            let targetPage = hit.page
            let worker = Task.detached(priority: .userInitiated) { () -> [CGRect] in
                guard let doc = PDFDocument(url: url),
                      targetPage >= 0, targetPage < doc.pageCount,
                      let page = doc.page(at: targetPage) else { return [] }
                let engineMatches: [PDFTextLayoutEngine.SearchMatch] = autoreleasepool {
                    PDFTextLayoutEngine.shared.searchMatches(query: trimmed, on: page, allowVisionIfNeeded: true)
                }
                if !engineMatches.isEmpty {
                    return engineMatches.flatMap(\.rects)
                }
                guard let string = page.string else { return [] }
                let text = string as NSString
                let pageBounds = page.bounds(for: .cropBox)
                var rects: [CGRect] = []
                var start = 0
                while start < text.length && !Task.isCancelled {
                    let range = text.range(of: trimmed, options: .caseInsensitive, range: NSRange(location: start, length: text.length - start))
                    guard range.location != NSNotFound, range.length > 0 else { break }
                    start = NSMaxRange(range)
                    guard let selection = page.selection(for: range) else { continue }
                    let rect = selection.bounds(for: page)
                    rects.append(CGRect(
                        x: rect.minX - pageBounds.minX,
                        y: pageBounds.height - (rect.maxY - pageBounds.minY),
                        width: rect.width,
                        height: rect.height
                    ))
                }
                return rects
            }
            let pdfRects = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            if !pdfRects.isEmpty {
                var resolved = hit
                resolved.rects = pdfRects
                return resolved
            }
        }

        // 3) Single-page cached handwriting / Vision OCR match, or single-page OCR fallback.
        if let cachedML = recognizedPages[hit.page] {
            let rects = cachedML
                .filter { $0.snippet.localizedCaseInsensitiveContains(trimmed) }
                .flatMap(\.rects)
            if !rects.isEmpty {
                var resolved = hit
                resolved.rects = rects
                return resolved
            }
        }
        if let cachedVision = visionPages[hit.page] {
            let rects = cachedVision
                .filter { $0.snippet.localizedCaseInsensitiveContains(trimmed) }
                .flatMap(\.rects)
            if !rects.isEmpty {
                var resolved = hit
                resolved.rects = rects
                return resolved
            }
        }
        if !ink.strokes(for: hit.page).isEmpty || !ink.images(for: hit.page).isEmpty {
            if let (image, worldRect) = await renderRegionForOCR(page: hit.page),
               let cgImage = image.cgImage,
               !Task.isCancelled {
                let observations = await SearchView.recognizeObservations(in: cgImage)
                if !Task.isCancelled {
                    let ocrHits = observations.map { obs -> SearchHit in
                        let box = obs.boundingBox
                        let rect = CGRect(
                            x: worldRect.minX + box.minX * worldRect.width,
                            y: worldRect.minY + (1 - box.maxY) * worldRect.height,
                            width: box.width * worldRect.width,
                            height: box.height * worldRect.height
                        )
                        return SearchHit(page: hit.page, snippet: obs.text, source: L10n("手写识别"), rects: [rect])
                    }
                    visionPages[hit.page] = ocrHits
                    let rects = ocrHits
                        .filter { $0.snippet.localizedCaseInsensitiveContains(trimmed) }
                        .flatMap(\.rects)
                    if !rects.isEmpty {
                        var resolved = hit
                        resolved.rects = rects
                        return resolved
                    }
                }
            }
        }
        return hit
    }

    /// Search handwriting with ML Kit Digital Ink, line/cluster by line/cluster.
    @MainActor func searchHandwritingMLKit(_ keyword: String) async -> [SearchHit] {
        let generation = searchGeneration
        var hits: [SearchHit] = []
        for page in 0..<pageCount {
            guard !Task.isCancelled, generation == searchGeneration else { return [] }
            if recognizedPages[page] == nil {
                let strokes = ink.strokes(for: page)
                guard !strokes.isEmpty else { continue }
                let lines = await Task.detached(priority: .utility) {
                    DigitalInkService.lines(from: strokes.filter { $0.tool != .highlighter && $0.tool != .shape })
                }.value
                guard !Task.isCancelled, generation == searchGeneration else { return [] }
                var rows: [SearchHit] = []
                var complete = true
                for line in lines {
                    let text = await (UserDefaults.standard.bool(forKey:"englishInk") ? DigitalInkService.english : DigitalInkService.shared).recognizeLine(line)
                    guard !Task.isCancelled, generation == searchGeneration else { return [] }
                    guard let text else { complete = false; continue }
                    rows.append(SearchHit(page: page, snippet: text, source: L10n("手写识别"),
                                          rects: [DigitalInkService.lineBounds(line)]))
                }
                if complete { recognizedPages[page] = rows }
                hits += rows.filter { $0.snippet.localizedCaseInsensitiveContains(keyword) }
            } else {
                hits += (recognizedPages[page] ?? []).filter { $0.snippet.localizedCaseInsensitiveContains(keyword) }
            }
        }
        return hits
    }

    // Search runs independently of PDFView. Open a worker-local Core Graphics
    // document so page drawing never goes through a live PDFKit view or its delegates.
    private static func renderRegion(url: URL, source: DocumentInkData, page: Int,
                                         region: CGRect, scale: CGFloat, board: Bool, sheet: CGRect? = nil,
                                         highlighterStacking: Bool = true,
                                         highlighterBlendMode: HighlighterBlendMode = .auto) -> UIImage? {
        guard region.width > 0, region.height > 0, scale > 0 else { return nil }
        let document = board ? nil : PDFThumbnailDocumentCache.shared.document(for: url)
        let pdfPage = document?.page(at: page + 1)
        guard board || pdfPage != nil else { return nil }
        let pStyle = source.effectivePaperStyle(for: page)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: ceil(region.width * scale), height: ceil(region.height * scale))
        return UIGraphicsImageRenderer(size: size, format: format).image { output in
            let cg = output.cgContext
            cg.interpolationQuality = .high
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)
            let bgColor: UIColor = (pdfPage == nil && !pStyle.isDefaultWhiteBackground)
                ? UIColor(hex: pStyle.backgroundHex)
                : .white
            cg.setFillColor(bgColor.cgColor)
            cg.fill(CGRect(origin: .zero, size: size))
            cg.scaleBy(x: scale, y: scale)
            cg.translateBy(x: -region.minX, y: -region.minY)
            let pageRect = sheet ?? region
            if let pdfPage {
                cg.saveGState()
                cg.translateBy(x: 0, y: pageRect.height)
                cg.scaleBy(x: 1, y: -1)
                cg.concatenate(pdfPage.getDrawingTransform(.cropBox, rect: pageRect, rotate: 0, preserveAspectRatio: true))
                cg.drawPDFPage(pdfPage)
                cg.restoreGState()
            }
            StrokeRenderer.drawPage(template: pStyle.template, content: source.content(for: page),
                                    layers: source.layers, in: pageRect, cullRect: region, context: cg,
                                    infiniteBoard: board,
                                    paperStyle: pStyle,
                                    preferSprites: true,
                                    highlighterStacking: highlighterStacking,
                                    highlighterBlendMode: highlighterBlendMode)
        }
    }

    /// Renders either a PDF page or the infinite whiteboard's stroke world bounds for Vision OCR fallback.
    @MainActor func renderRegionForOCR(page: Int) async -> (UIImage, CGRect)? {
        let source = ink, board = item.isWhiteboard, url = store.pdfURL(for: item)
        let size = pageSize(page)
        return await Task.detached(priority: .utility) { () -> (UIImage, CGRect)? in
            let rect = board ? DocumentStore.whiteboardWorldRect(ink: source) : CGRect(origin: .zero, size: size)
            let scale = min(2, 2200 / max(1, rect.width, rect.height))
            let image = Self.renderRegion(url: url, source: source, page: page, region: rect, scale: scale, board: board)
            return image.map { ($0, rect) }
        }.value
    }

    func pageSize(_ page: Int) -> CGSize {
        document?.page(at: page)?.bounds(for: .cropBox).size
            ?? CGSize(width: 595, height: 842)
    }

    func previewArea(_ page:Int) -> CGRect {
        if item.isWhiteboard { return DocumentStore.whiteboardWorldRect(ink:ink) }
        var size = pageSize(page)
        if let sheet = document?.page(at:page), abs(sheet.rotation % 180) == 90 {
            size = CGSize(width:size.height,height:size.width)
        }
        return CGRect(origin:.zero,size:size)
    }

    private func previewCacheKey(pageID: UUID, maxDimension: CGFloat) -> NSString {
        "\(pageID.uuidString)-\(Int(maxDimension.rounded()))" as NSString
    }

    private static func whiteboardPreviewCacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("WhiteboardPagePreviews", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func whiteboardPreviewSignature() -> String {
        let c = ink.content(for: 0)
        let ps = ink.effectivePaperStyle(for: 0)
        let layerSig = ink.layers.map { "\($0.id.uuidString.prefix(6)):\($0.visible ? 1 : 0):\(Int(($0.opacity * 100).rounded()))" }.joined(separator: ",")
        let lastStroke = c.strokes.last?.id.uuidString.prefix(8) ?? "0"
        let lastImg = c.images.last?.id.uuidString.prefix(8) ?? "0"
        let lastTxt = c.texts.last?.id.uuidString.prefix(8) ?? "0"
        return "v1_\(c.strokes.count)_\(c.images.count)_\(c.texts.count)_\(c.tapes.count)_\(lastStroke)_\(lastImg)_\(lastTxt)_\(ps.template.rawValue)_\(ps.backgroundHex)_\(layerSig)"
    }

    private func whiteboardSharedKey(maxDimension: CGFloat) -> NSString {
        "\(item.id.uuidString)-\(Int(maxDimension.rounded()))" as NSString
    }

    private func loadWhiteboardDiskPreview(expectedSignature: String?) -> (image: UIImage, matched: Bool)? {
        let dir = Self.whiteboardPreviewCacheDirectory()
        let imgURL = dir.appendingPathComponent("\(item.id.uuidString).png")
        let sigURL = dir.appendingPathComponent("\(item.id.uuidString).sig")
        guard let data = try? Data(contentsOf: imgURL), let img = UIImage(data: data) else { return nil }
        let savedSig = (try? String(contentsOf: sigURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = (expectedSignature != nil && savedSig == expectedSignature)
        return (img, matched)
    }

    private static func saveWhiteboardDiskPreview(_ image: UIImage, itemID: UUID, signature: String) {
        DispatchQueue.global(qos: .utility).async {
            let dir = Self.whiteboardPreviewCacheDirectory()
            let imgURL = dir.appendingPathComponent("\(itemID.uuidString).png")
            let sigURL = dir.appendingPathComponent("\(itemID.uuidString).sig")
            if let data = image.pngData() {
                try? data.write(to: imgURL, options: .atomic)
                try? signature.write(to: sigURL, atomically: true, encoding: .utf8)
            }
        }
    }

    func cachedPreview(_ page: Int, maxDimension: CGFloat = 520) -> UIImage? {
        let id = pageID(for: page)
        let rev = previewRevision(for: page)
        let key = previewCacheKey(pageID: id, maxDimension: maxDimension)
        if let entry = pagePreviews.object(forKey: key), entry.revision == rev {
            return entry.image
        }
        // Fallback to any alternate resolution bucket cached for this pageID to avoid blank flashes.
        let altBucket: CGFloat = maxDimension <= 540 ? 640 : 520
        if let alt = pagePreviews.object(forKey: previewCacheKey(pageID: id, maxDimension: altBucket)),
           alt.revision == rev {
            return alt.image
        }
        if item.isWhiteboard && page == 0 {
            let sig = whiteboardPreviewSignature()
            let sharedKey = whiteboardSharedKey(maxDimension: maxDimension)
            if let shared = Self.sharedWhiteboardPreviews.object(forKey: sharedKey), shared.signature == sig {
                pagePreviews.setObject(PreviewEntry(shared.image, revision: rev), forKey: key,
                                       cost: Int(shared.image.size.width * shared.image.size.height * 4))
                return shared.image
            }
            if let disk = loadWhiteboardDiskPreview(expectedSignature: sig), disk.matched {
                let cost = Int(disk.image.size.width * disk.image.size.height * 4)
                Self.sharedWhiteboardPreviews.setObject(WhiteboardDiskEntry(disk.image, signature: sig), forKey: sharedKey, cost: cost)
                pagePreviews.setObject(PreviewEntry(disk.image, revision: rev), forKey: key, cost: cost)
                return disk.image
            }
        }
        return nil
    }

    /// Returns the most recently cached preview for this page (even if a stroke was just added)
    /// so Page Manager never flashes a blank gray placeholder while the updated preview renders in the background.
    func latestAvailablePreview(_ page: Int, maxDimension: CGFloat = 520) -> UIImage? {
        let id = pageID(for: page)
        if let entry = pagePreviews.object(forKey: previewCacheKey(pageID: id, maxDimension: maxDimension)) {
            return entry.image
        }
        let altBucket: CGFloat = maxDimension <= 540 ? 640 : 520
        if let alt = pagePreviews.object(forKey: previewCacheKey(pageID: id, maxDimension: altBucket)) {
            return alt.image
        }
        if item.isWhiteboard && page == 0 {
            if let shared = Self.sharedWhiteboardPreviews.object(forKey: whiteboardSharedKey(maxDimension: maxDimension)) {
                return shared.image
            }
            if let disk = loadWhiteboardDiskPreview(expectedSignature: nil) {
                return disk.image
            }
        }
        return nil
    }

    @MainActor func searchPreview(page: Int, maxDimension: CGFloat = 520) async -> UIImage? {
        if let image = cachedPreview(page, maxDimension: maxDimension) { return image }
        let targetID = pageID(for: page)
        let rev = previewRevision(for: page)
        let region = previewArea(page)
        let source = ink, board = item.isWhiteboard, url = store.pdfURL(for: item)
        let wbSignature = (board && page == 0) ? whiteboardPreviewSignature() : nil
        let wbItemID = item.id
        let scale = maxDimension / max(1, region.width, region.height)
        let op = BlockOperation()
        let image: UIImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var resumed = false
                let resumeLock = NSLock()
                func finish(_ img: UIImage?) {
                    resumeLock.lock()
                    defer { resumeLock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: img)
                }
                op.addExecutionBlock { [weak op] in
                    if op?.isCancelled == true {
                        finish(nil)
                        return
                    }
                    let rendered = autoreleasepool {
                        Self.renderRegion(url: url, source: source, page: page, region: region, scale: scale, board: board)
                    }
                    finish(rendered)
                }
                op.completionBlock = {
                    finish(nil)
                }
                thumbnailQueue.addOperation(op)
            }
        } onCancel: {
            op.cancel()
        }
        guard !Task.isCancelled, let image else { return nil }
        let key = previewCacheKey(pageID: targetID, maxDimension: maxDimension)
        let cost = Int(image.size.width * image.size.height * 4)
        pagePreviews.setObject(PreviewEntry(image, revision: rev), forKey: key, cost: cost)
        if board && page == 0, let sig = wbSignature {
            Self.sharedWhiteboardPreviews.setObject(WhiteboardDiskEntry(image, signature: sig),
                                                    forKey: whiteboardSharedKey(maxDimension: maxDimension),
                                                    cost: cost)
            Self.saveWhiteboardDiskPreview(image, itemID: wbItemID, signature: sig)
        }
        return image
    }

    // MARK: - Cached Layer Thumbnails (viewport-scoped, off-main-thread rendering, zero UI stalls)

    @MainActor func currentVisibleRect(for page: Int) -> CGRect {
        if item.isWhiteboard {
            if whiteboardViewportRect.width > 1 && whiteboardViewportRect.height > 1 {
                return whiteboardViewportRect
            }
            return CGRect(x: -400, y: -300, width: 800, height: 600)
        }
        let fullPage = CGRect(origin: .zero, size: pageSize(page))
        if let pdfView = linkedPDFs.allObjects.first(where: { $0.window != nil && !$0.bounds.isEmpty }),
           let doc = pdfView.document,
           let pdfPage = doc.page(at: page) {
            let crop = pdfPage.bounds(for: .cropBox)
            let visPDF = pdfView.convert(pdfView.bounds, to: pdfPage)
            let visTopLeft = CGRect(
                x: visPDF.minX - crop.minX,
                y: crop.height - (visPDF.maxY - crop.minY),
                width: visPDF.width,
                height: visPDF.height
            )
            let clipped = visTopLeft.intersection(CGRect(origin: .zero, size: crop.size))
            if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                return clipped
            }
        }
        return fullPage
    }

    func layerViewportSignature(for rect: CGRect) -> String {
        let q: (CGFloat) -> Int = { Int(($0 / 4.0).rounded()) }
        return "\(q(rect.minX))_\(q(rect.minY))_\(q(rect.width))_\(q(rect.height))"
    }

    private func layerThumbCacheKey(pageID: UUID, layerID: UUID, viewportSig: String) -> NSString {
        "\(item.id.uuidString)-\(pageID.uuidString)-\(layerID.uuidString)-\(viewportSig)" as NSString
    }

    private func layerThumbLatestKey(pageID: UUID, layerID: UUID) -> NSString {
        "\(item.id.uuidString)-\(pageID.uuidString)-\(layerID.uuidString)-latest" as NSString
    }

    @MainActor func cachedLayerThumbnail(page: Int, layerID: UUID, viewportRect: CGRect? = nil) -> UIImage? {
        let vp = viewportRect ?? currentVisibleRect(for: page)
        let key = layerThumbCacheKey(pageID: pageID(for: page), layerID: layerID, viewportSig: layerViewportSignature(for: vp))
        let rev = previewRevision(for: page)
        if let entry = layerThumbnails.object(forKey: key), entry.revision == rev {
            return entry.image
        }
        if let shared = Self.sharedLayerThumbnails.object(forKey: key), shared.revision == rev {
            layerThumbnails.setObject(shared, forKey: key, cost: Int(shared.image.size.width * shared.image.size.height * 4))
            return shared.image
        }
        return nil
    }

    func latestLayerThumbnail(page: Int, layerID: UUID) -> UIImage? {
        let key = layerThumbLatestKey(pageID: pageID(for: page), layerID: layerID)
        if let entry = layerThumbnails.object(forKey: key) { return entry.image }
        if let shared = Self.sharedLayerThumbnails.object(forKey: key) { return shared.image }
        return nil
    }

    @MainActor func renderLayerThumbnail(page: Int, layerID: UUID, viewportRect: CGRect? = nil) async -> UIImage? {
        let vp = viewportRect ?? currentVisibleRect(for: page)
        let vpSig = layerViewportSignature(for: vp)
        if let cached = cachedLayerThumbnail(page: page, layerID: layerID, viewportRect: vp) { return cached }
        let targetPageID = pageID(for: page)
        let rev = previewRevision(for: page)
        let pageContent = ink.content(for: page)
        let firstLayerID = ink.layers.first?.id
        let isFirst = (layerID == firstLayerID)

        let ownedStrokes = pageContent.strokes.filter { ($0.layerID ?? firstLayerID) == layerID || (isFirst && $0.layerID == nil) }
        let ownedImages = pageContent.images.filter { ($0.layerID ?? firstLayerID) == layerID || (isFirst && $0.layerID == nil) }
        let ownedTexts = pageContent.texts.filter { ($0.layerID ?? firstLayerID) == layerID || (isFirst && $0.layerID == nil) }
        let ownedTapes = pageContent.tapes.filter { ($0.layerID ?? firstLayerID) == layerID || (isFirst && $0.layerID == nil) }
        let ownedMarkups = pageContent.pdfMarkups.filter { ($0.layerID ?? firstLayerID) == layerID || (isFirst && $0.layerID == nil) }

        let op = BlockOperation()
        let image: UIImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var resumed = false
                let resumeLock = NSLock()
                func finish(_ img: UIImage?) {
                    resumeLock.lock()
                    defer { resumeLock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: img)
                }
                op.addExecutionBlock { [weak op] in
                    if op?.isCancelled == true {
                        finish(nil)
                        return
                    }
                    let rendered = autoreleasepool {
                        Self.drawLayerThumbnailImage(
                            strokes: ownedStrokes,
                            images: ownedImages,
                            texts: ownedTexts,
                            tapes: ownedTapes,
                            pdfMarkups: ownedMarkups,
                            viewportRect: vp
                        )
                    }
                    finish(rendered)
                }
                op.completionBlock = { finish(nil) }
                thumbnailQueue.addOperation(op)
            }
        } onCancel: {
            op.cancel()
        }
        guard !Task.isCancelled, let image else { return nil }
        let key = layerThumbCacheKey(pageID: targetPageID, layerID: layerID, viewportSig: vpSig)
        let latestKey = layerThumbLatestKey(pageID: targetPageID, layerID: layerID)
        let entry = PreviewEntry(image, revision: rev)
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        layerThumbnails.setObject(entry, forKey: key, cost: cost)
        layerThumbnails.setObject(entry, forKey: latestKey, cost: cost)
        Self.sharedLayerThumbnails.setObject(entry, forKey: key, cost: cost)
        Self.sharedLayerThumbnails.setObject(entry, forKey: latestKey, cost: cost)
        return image
    }

    private static func drawLayerThumbnailImage(
        strokes: [InkStroke],
        images: [ImageAnnotation],
        texts: [TextAnnotation],
        tapes: [TapeAnnotation],
        pdfMarkups: [PDFTextMarkup],
        viewportRect: CGRect
    ) -> UIImage {
        let thumbSize = CGSize(width: 54, height: 42)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        return UIGraphicsImageRenderer(size: thumbSize, format: format).image { rc in
            let cg = rc.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: thumbSize))

            let baseViewport = (viewportRect.width > 1 && viewportRect.height > 1)
                ? viewportRect
                : CGRect(x: 0, y: 0, width: 600, height: 460)

            var visibleImages: [(ImageAnnotation, CGRect)] = []
            for im in images {
                let r = StrokeRenderer.rotatedBounds(CGRect(x: im.x, y: im.y, width: im.width, height: im.height), im.rotation)
                if r.intersects(baseViewport) { visibleImages.append((im, r)) }
            }
            var visibleTexts: [(TextAnnotation, CGRect)] = []
            for tx in texts {
                let r = StrokeRenderer.actualTextRect(tx)
                if r.intersects(baseViewport) { visibleTexts.append((tx, r)) }
            }
            var visibleTapes: [(TapeAnnotation, CGRect)] = []
            for tp in tapes where tp.points.count >= 2 {
                let r = InkGeometry.bounds(of: tp.points.map(\.cgPoint)).insetBy(dx: -CGFloat(tp.width) * 0.5, dy: -CGFloat(tp.width) * 0.5)
                if r.intersects(baseViewport) { visibleTapes.append((tp, r)) }
            }
            var visibleMarkups: [(PDFTextMarkup, CGRect)] = []
            for m in pdfMarkups where !m.rects.isEmpty {
                let r = m.unionBounds
                if !r.isNull && !r.isEmpty && r.intersects(baseViewport) { visibleMarkups.append((m, r)) }
            }
            var visibleStrokes: [(InkStroke, CGRect)] = []
            for s in strokes where !s.points.isEmpty {
                let r = InkGeometry.strokeBounds(s)
                if r.intersects(baseViewport) { visibleStrokes.append((s, r)) }
            }

            guard !visibleStrokes.isEmpty || !visibleImages.isEmpty || !visibleTexts.isEmpty || !visibleTapes.isEmpty || !visibleMarkups.isEmpty else {
                // Subtle empty-in-viewport diagonal hairline cue
                cg.setStrokeColor(UIColor.systemGray5.cgColor)
                cg.setLineWidth(0.75)
                cg.move(to: CGPoint(x: 10, y: thumbSize.height - 10))
                cg.addLine(to: CGPoint(x: thumbSize.width - 10, y: 10))
                cg.strokePath()
                return
            }

            // Frame tightly around visible layer items (within viewport) so strokes stay crisp & legible instead of muddying into a blob.
            var contentBox = CGRect.null
            for (_, r) in visibleImages { contentBox = contentBox.union(r.intersection(baseViewport)) }
            for (_, r) in visibleTexts { contentBox = contentBox.union(r.intersection(baseViewport)) }
            for (_, r) in visibleTapes { contentBox = contentBox.union(r.intersection(baseViewport)) }
            for (_, r) in visibleMarkups { contentBox = contentBox.union(r.intersection(baseViewport)) }
            for (_, r) in visibleStrokes { contentBox = contentBox.union(r.intersection(baseViewport)) }
            let sourceRect: CGRect = {
                guard !contentBox.isNull, contentBox.width > 1, contentBox.height > 1 else { return baseViewport }
                let minSpanW = max(140.0, baseViewport.width * 0.28)
                let minSpanH = max(110.0, baseViewport.height * 0.28)
                let w = max(minSpanW, contentBox.width * 1.16)
                let h = max(minSpanH, contentBox.height * 1.16)
                return CGRect(x: contentBox.midX - w * 0.5, y: contentBox.midY - h * 0.5, width: w, height: h)
            }()

            let padPx: CGFloat = 3.0
            let availW = max(1, thumbSize.width - padPx * 2)
            let availH = max(1, thumbSize.height - padPx * 2)
            let scale = min(availW / max(1, sourceRect.width), availH / max(1, sourceRect.height))
            let ox = padPx + (availW - sourceRect.width * scale) * 0.5 - sourceRect.minX * scale
            let oy = padPx + (availH - sourceRect.height * scale) * 0.5 - sourceRect.minY * scale

            cg.clip(to: CGRect(origin: .zero, size: thumbSize))
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)

            for (im, _) in visibleImages {
                let r = CGRect(x: ox + CGFloat(im.x) * scale, y: oy + CGFloat(im.y) * scale,
                               width: max(2, CGFloat(im.width) * scale), height: max(2, CGFloat(im.height) * scale))
                if let raw = Data(base64Encoded: im.imageBase64), let uiImg = UIImage(data: raw) {
                    cg.saveGState()
                    let clip = UIBezierPath(roundedRect: r, cornerRadius: 1.2).cgPath
                    cg.addPath(clip)
                    cg.clip()
                    uiImg.draw(in: r)
                    cg.restoreGState()
                } else {
                    cg.setFillColor(UIColor.systemBlue.withAlphaComponent(0.22).cgColor)
                    cg.fill(r)
                }
            }

            // Draw highlighters & tapes first so crisp dark ink sits clearly above them.
            func drawThumbStroke(_ s: InkStroke) {
                var strokeTransform = CGAffineTransform(translationX: ox, y: oy).scaledBy(x: scale, y: scale)
                let cgPath: CGPath
                if s.tool == .shape || s.shapeKind != nil {
                    let raw = StrokeRenderer.shapeCGPath(for: s)
                    cgPath = raw.copy(using: &strokeTransform) ?? raw
                } else {
                    let step = max(1, s.points.count / 48)
                    let mut = CGMutablePath()
                    let first = s.points[0]
                    mut.move(to: CGPoint(x: ox + CGFloat(first.x) * scale, y: oy + CGFloat(first.y) * scale))
                    if s.points.count == 1 {
                        mut.addLine(to: CGPoint(x: ox + CGFloat(first.x) * scale + 0.35, y: oy + CGFloat(first.y) * scale))
                    } else {
                        var idx = step
                        while idx < s.points.count {
                            let pt = s.points[idx]
                            mut.addLine(to: CGPoint(x: ox + CGFloat(pt.x) * scale, y: oy + CGFloat(pt.y) * scale))
                            idx += step
                        }
                        if let last = s.points.last {
                            mut.addLine(to: CGPoint(x: ox + CGFloat(last.x) * scale, y: oy + CGFloat(last.y) * scale))
                        }
                    }
                    if s.isFillOnlyRegion == true { mut.closeSubpath() }
                    cgPath = mut
                }
                if s.shapeFilled == true {
                    cg.saveGState()
                    cg.addPath(cgPath)
                    if s.isFillOnlyRegion != true { cg.closePath() }
                    cg.setFillColor(UIColor(hex: s.effectiveFillColorHex).withAlphaComponent(0.28).cgColor)
                    cg.fillPath()
                    cg.restoreGState()
                }
                if s.isFillOnlyRegion == true { return }
                let baseAlpha: CGFloat = s.tool == .highlighter ? 0.28 : (s.tool == .pencil ? 0.62 : 0.90)
                let minLW: CGFloat = s.tool == .highlighter ? 0.45 : 0.18
                let rawLW = CGFloat(s.baseWidth) * scale
                let drawLW = max(minLW, min(1.8, rawLW))
                let alphaScale: CGFloat = rawLW < minLW ? max(0.24, rawLW / minLW) : 1.0
                cg.setStrokeColor(UIColor(hex: s.colorHex).withAlphaComponent(baseAlpha * alphaScale).cgColor)
                cg.setLineWidth(drawLW)
                cg.addPath(cgPath)
                cg.strokePath()
            }

            for (m, _) in visibleMarkups where m.hasHighlight {
                let fillColor = UIColor(hex: m.colorHex).withAlphaComponent(max(0.28, min(0.72, CGFloat(m.opacity) * 0.85)))
                cg.setFillColor(fillColor.cgColor)
                for rect in m.rects where !rect.isEmpty {
                    let r = CGRect(
                        x: ox + rect.minX * scale,
                        y: oy + rect.minY * scale,
                        width: max(2.0, rect.width * scale),
                        height: max(1.6, rect.height * scale)
                    )
                    cg.addPath(UIBezierPath(roundedRect: r, cornerRadius: min(1.0, r.height * 0.25)).cgPath)
                    cg.fillPath()
                }
            }
            for (s, _) in visibleStrokes where s.tool == .highlighter {
                drawThumbStroke(s)
            }
            for (m, _) in visibleMarkups where m.hasUnderline || m.hasStrikethrough {
                cg.setStrokeColor(UIColor(hex: m.colorHex).withAlphaComponent(0.90).cgColor)
                for rect in m.rects where !rect.isEmpty {
                    let x0 = ox + rect.minX * scale
                    let x1 = max(x0 + 2.0, ox + rect.maxX * scale)
                    let lw = max(0.55, min(1.3, rect.height * scale * 0.16))
                    cg.setLineWidth(lw)
                    if m.hasUnderline {
                        let y = oy + rect.maxY * scale
                        cg.beginPath()
                        cg.move(to: CGPoint(x: x0, y: y))
                        cg.addLine(to: CGPoint(x: x1, y: y))
                        cg.strokePath()
                    }
                    if m.hasStrikethrough {
                        let y = oy + rect.midY * scale
                        cg.beginPath()
                        cg.move(to: CGPoint(x: x0, y: y))
                        cg.addLine(to: CGPoint(x: x1, y: y))
                        cg.strokePath()
                    }
                }
            }
            for (tp, _) in visibleTapes {
                cg.beginPath()
                cg.move(to: CGPoint(x: ox + CGFloat(tp.points[0].x) * scale, y: oy + CGFloat(tp.points[0].y) * scale))
                for pt in tp.points.dropFirst() {
                    cg.addLine(to: CGPoint(x: ox + CGFloat(pt.x) * scale, y: oy + CGFloat(pt.y) * scale))
                }
                cg.setStrokeColor(UIColor(hex: tp.colorHex).withAlphaComponent(0.65).cgColor)
                cg.setLineWidth(max(0.85, min(2.6, CGFloat(tp.width) * scale)))
                cg.strokePath()
            }
            for (s, _) in visibleStrokes where s.tool != .highlighter {
                drawThumbStroke(s)
            }
            for (tx, tr) in visibleTexts {
                let r = CGRect(x: ox + tr.minX * scale, y: oy + tr.minY * scale,
                               width: max(3, tr.width * scale),
                               height: max(1.6, tr.height * scale))
                cg.setStrokeColor(UIColor(hex: tx.colorHex).withAlphaComponent(0.55).cgColor)
                cg.setLineWidth(0.45)
                cg.stroke(r)
            }
        }
    }

    @MainActor func searchPreview(page: Int, region: CGRect) async -> UIImage? {
        let key = "\(page)-\(region)" as NSString
        if let cached = searchThumbnails.object(forKey: key) { return cached }
        let version = searchGeneration
        let source = ink, board = item.isWhiteboard, url = store.pdfURL(for: item)
        let op = BlockOperation()
        let image: UIImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var resumed = false
                let resumeLock = NSLock()
                func finish(_ img: UIImage?) {
                    resumeLock.lock()
                    defer { resumeLock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: img)
                }
                op.addExecutionBlock { [weak op] in
                    if op?.isCancelled == true {
                        finish(nil)
                        return
                    }
                    let rendered = autoreleasepool {
                        Self.renderRegion(url: url, source: source, page: page, region: region,
                                          scale: 420 / max(1, region.width, region.height), board: board)
                    }
                    finish(rendered)
                }
                op.completionBlock = {
                    finish(nil)
                }
                thumbnailQueue.addOperation(op)
            }
        } onCancel: {
            op.cancel()
        }
        guard !Task.isCancelled, version == searchGeneration else { return nil }
        if let image {
            searchThumbnails.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
        }
        return image
    }

    func thumbnail(page: Int) -> UIImage? {
        store.pageThumbnail(for: item, page: page, ink: ink)
    }

    var audioFolder: URL { store.audioFolderURL(for: item) }

    var audioRecordingCount: Int {
        store.audioRecordingFiles(for: item).count
    }

    // MARK: Handwriting recognition (Chinese)

    func conversionStrokes() -> [InkStroke] {
        guard let selection else { return [] }
        return ink.content(for: selection.pageIndex).strokes.filter {
            selection.strokeIDs.contains($0.id) && [.fountainPen, .aeroPen, .calligraphyBrush, .inkFeather, .ballpoint, .pencil].contains($0.tool)
                && $0.shapeKind == nil && !$0.points.isEmpty && ink.isEditable(layerID: $0.layerID)
        }
    }

    func replaceWriting(_ original: [InkStroke], page: Int, value: String, formula: UIImage?) -> Bool {
        guard selection?.pageIndex == page, !value.isEmpty, let first = original.first,
              original == conversionStrokes(), original.allSatisfy({ $0.layerID == first.layerID }) else { return false }
        let box = MathInk.bounds(original).insetBy(dx: -2,dy: -2)
        let ids = Set(original.map(\.id))
        let data = formula?.pngData()
        guard formula == nil || data != nil else { return false }
        mutateContent(page: page) { content in
            content.strokes.removeAll { ids.contains($0.id) }
            if let formula, let data {
                let ratio = min(box.width/max(1,formula.size.width), box.height/max(1,formula.size.height))
                let w = formula.size.width*ratio, h = formula.size.height*ratio
                content.images.append(ImageAnnotation(latex: value, imageBase64: data.base64EncodedString(),
                    x: box.midX-w/2, y: box.midY-h/2, width: w, height: h, layerID: first.layerID))
            } else {
                let size = min(96,max(8,box.height / CGFloat(value.components(separatedBy: "\n").count) * 0.78))
                content.texts.append(TextAnnotation(text: value,x: box.minX,y: box.minY,width: max(48,box.width+12),
                    fontSize: size,colorHex: first.colorHex,layerID: first.layerID))
            }
        }
        clearSelection()
        return true
    }

    static func recognizeWriting(
        _ strokes: [InkStroke],
        language: InkRecognitionLanguage = .auto,
        math: Bool = false
    ) async -> String {
        let useEnglishModel = math || language == .english
        let useChineseModel = !math && (language == .auto || language == .zhHans)
        if useEnglishModel || useChineseModel {
            let service = useEnglishModel ? DigitalInkService.english : DigitalInkService.shared
            // If offline and the English MLKit model isn't downloaded yet, kick off background download
            // and immediately use Apple's on-device Neural Engine Vision recognizer with zero delay!
            if service.isModelReady {
                let value: String?
                if math { value = await service.recognizeLine(strokes, math: true) }
                else { value = await service.recognize(strokes: strokes) }
                if let value, !value.isEmpty { return value }
            } else if useEnglishModel {
                Task { @MainActor in _ = await service.ensureModelDownloaded() }
            } else if language == .auto || language == .zhHans {
                if let value = await service.recognize(strokes: strokes), !value.isEmpty { return value }
            }
        }
        guard !Task.isCancelled else { return "" }
        let bounds = MathInk.bounds(strokes).insetBy(dx: -24, dy: -24)
        let scale: CGFloat = min(3.2, 2000 / max(1, max(bounds.width, bounds.height)))
        let size = CGSize(width: max(24, bounds.width * scale), height: max(24, bounds.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let optimalWidth = Double(max(1.8, min(4.2, max(bounds.height * 0.068, 2.2))))
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            cg.scaleBy(x: scale, y: scale)
            cg.translateBy(x: -bounds.minX, y: -bounds.minY)
            for var stroke in strokes {
                stroke.colorHex = "#000000"
                // Normalize brush width & grain so Vision OCR sees crisp, high-contrast strokes
                if stroke.shapeKind == nil {
                    stroke.tool = .ballpoint
                    stroke.lineStyle = .uniform
                    stroke.baseWidth = min(max(stroke.baseWidth, 1.8), optimalWidth * 1.35)
                }
                StrokeRenderer.draw(stroke, context: cg, includeGrain: false, cacheGeometry: false)
            }
        }
        guard let cgImage = image.cgImage else { return "" }
        return await Self.recognizeHandwriting(in: cgImage, language: language, math: math)
    }

    static func recognizeHandwriting(
        in cgImage: CGImage,
        language: InkRecognitionLanguage = .auto,
        math: Bool = false
    ) async -> String {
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
            if math {
                request.recognitionLanguages = ["en-US"]
                request.usesLanguageCorrection = false
                if #available(iOS 16.0, *) {
                    request.automaticallyDetectsLanguage = false
                }
            } else {
                request.recognitionLanguages = language.visionLanguages
                request.usesLanguageCorrection = true
                if #available(iOS 16.0, *) {
                    request.automaticallyDetectsLanguage = (language == .auto)
                }
            }
            request.minimumTextHeight = 0.01
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do { try handler.perform([request]) } catch { finish("") }
            }
        }
    }

    // MARK: - Reload from disk (after Version History in-place restore) & PDF Native Text Markups

    func reloadFromDisk() {
        clearSelection()
        activePDFTextSelection = nil
        selectedPDFMarkup = nil
        if let refreshed = store.items.first(where: { $0.id == item.id }) {
            item = refreshed
        }
        ink = store.loadInk(for: item)
        if !item.isWhiteboard, let reloadedDoc = PDFDocument(url: store.pdfURL(for: item)) {
            document = reloadedDoc
            pageCount = reloadedDoc.pageCount
            item.pageCount = reloadedDoc.pageCount
            pageIDs = (0..<max(1, reloadedDoc.pageCount)).map { _ in UUID() }
            pageSession = UUID()
            currentPage = min(currentPage, max(0, pageCount - 1))
        }
        undoStack.removeAll()
        redoStack.removeAll()
        updateUndoFlags()
        bumpAllPageRevisions()
        inkVersion += 1
    }

    func clearPDFTextOverlays() {
        if activePDFTextSelection != nil { activePDFTextSelection = nil }
        if selectedPDFMarkup != nil { selectedPDFMarkup = nil }
    }

    func addPDFMarkup(page: Int, kind: PDFMarkupKind, rects: [CGRect], text: String) {
        addPDFMarkupsAcrossPages([(page, kind, rects, text)])
    }

    func addPDFMarkupsAcrossPages(_ entries: [(Int, PDFMarkupKind, [CGRect], String)]) {
        let validEntries = entries.compactMap { entry -> (Int, PDFMarkupKind, [CGRect], String)? in
            let validRects = entry.2.filter { !$0.isNull && !$0.isEmpty }
            return validRects.isEmpty ? nil : (entry.0, entry.1, validRects, entry.3)
        }
        guard !validEntries.isEmpty else { return }
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let activeLayer = ink.activeLayer
        guard activeLayer.visible && !activeLayer.locked else {
            showGestureToast("当前图层已锁定或隐藏")
            return
        }
        // Highlighter color & opacity always follow the Highlighter brush!
        let colorHex = settings.colorHex(for: .highlighter)
        let activeLayerID = activeLayer.id
        let bottomLayerID = ink.layers.first?.id
        snapshotForUndo()
        for (page, kind, validRects, text) in validEntries {
            let opacity = kind == .highlight ? settings.highlighterOpacity : 0.92
            var content = ink.content(for: page)
            var adjustedRects = validRects
            if kind == .highlight {
                // 1) Subtract overlapping ink on the same baseline AND enforce a clean vertical whitespace gap
                //    against separately highlighted adjacent lines so dark overlap strips NEVER appear!
                for bandIdx in adjustedRects.indices {
                    var band = adjustedRects[bandIdx]
                    for index in content.pdfMarkups.indices {
                        let previous = content.pdfMarkups[index]
                        guard previous.hasHighlight, (previous.layerID ?? bottomLayerID) == activeLayerID else { continue }
                        var pieces: [CGRect] = []
                        for var old in previous.rects {
                            let sameLine = abs(old.midY - band.midY) < min(old.height, band.height) * 0.42
                            if sameLine && old.intersects(band) {
                                if old.minX < band.minX { pieces.append(CGRect(x: old.minX, y: old.minY, width: band.minX - old.minX, height: old.height)) }
                                if old.maxX > band.maxX { pieces.append(CGRect(x: band.maxX, y: old.minY, width: old.maxX - band.maxX, height: old.height)) }
                                continue
                            }
                            // Adjacent lines with horizontal overlap: resolve only actual overlap without clipping text height
                            let horizOverlap = min(old.maxX, band.maxX) - max(old.minX, band.minX)
                            if !sameLine && horizOverlap > -2 {
                                let minGap: CGFloat = 0.4
                                if old.midY < band.midY {
                                    let gap = band.minY - old.maxY
                                    if gap < minGap {
                                        let trim = (minGap - gap) * 0.5
                                        let tOld = min(trim, max(0, (old.height - 4.0) * 0.12))
                                        let tNew = min(trim, max(0, (band.height - 4.0) * 0.12))
                                        old.size.height = max(4.0, old.height - tOld)
                                        band.origin.y += tNew
                                        band.size.height = max(4.0, band.height - tNew)
                                    }
                                } else {
                                    let gap = old.minY - band.maxY
                                    if gap < minGap {
                                        let trim = (minGap - gap) * 0.5
                                        let tNew = min(trim, max(0, (band.height - 4.0) * 0.12))
                                        let tOld = min(trim, max(0, (old.height - 4.0) * 0.12))
                                        band.size.height = max(4.0, band.height - tNew)
                                        old.origin.y += tOld
                                        old.size.height = max(4.0, old.height - tOld)
                                    }
                                }
                            }
                            pieces.append(old)
                        }
                        content.pdfMarkups[index].rects = pieces
                    }
                    adjustedRects[bandIdx] = band
                }
                content.pdfMarkups.removeAll { $0.rects.isEmpty }
                // Store each continuous line band as an independently erasable PDFTextMarkup
                // (all inside this single `snapshotForUndo()` transaction so Undo reverts the whole gesture at once,
                // while whole-stroke eraser erases ONLY the touched continuous segment!).
                for band in adjustedRects where !band.isEmpty {
                    let segmentMarkup = PDFTextMarkup(
                        kind: kind,
                        rects: [band],
                        colorHex: colorHex,
                        opacity: opacity,
                        text: text,
                        layerID: activeLayerID
                    )
                    content.pdfMarkups.append(segmentMarkup)
                }
            } else {
                let markup = PDFTextMarkup(
                    kind: kind,
                    rects: adjustedRects,
                    colorHex: colorHex,
                    opacity: opacity,
                    text: text,
                    layerID: activeLayerID
                )
                content.pdfMarkups.append(markup)
            }
            ink.setContent(content, for: page)
            _ = bumpPageRevision(page)
        }
        inkVersion += 1
        activePDFTextSelection = nil
        scheduleSave()
    }

    func currentSelectedMarkup() -> PDFTextMarkup? {
        guard let sel = selectedPDFMarkup else { return nil }
        return ink.content(for: sel.pageIndex).pdfMarkups.first { $0.id == sel.markupID }
    }

    func moveSelectedPDFMarkup(to destination: InkLayer? = nil) {
        guard let sel = selectedPDFMarkup else { return }
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let targetLayer = destination ?? InkLayer(name: L10nFormat("图层 %d", ink.layers.count + 1))
        guard targetLayer.visible else {
            showGestureToast("当前图层已锁定或隐藏")
            return
        }
        var content = ink.content(for: sel.pageIndex)
        guard let idx = content.pdfMarkups.firstIndex(where: { $0.id == sel.markupID }),
              ink.isEditable(layerID: content.pdfMarkups[idx].layerID) else { return }
        let currentLayerID = content.pdfMarkups[idx].layerID ?? ink.layers.first?.id
        if destination != nil && currentLayerID == targetLayer.id { return }
        snapshotForUndo()
        if destination == nil {
            ink.layers.append(targetLayer)
            ink.activeLayerID = targetLayer.id
            syncLayerLocksForActiveLayer(targetLayer.id)
        }
        content.pdfMarkups[idx].layerID = targetLayer.id
        ink.setContent(content, for: sel.pageIndex)
        if targetLayer.id != ink.activeLayer.id {
            selectedPDFMarkup = nil
        }
        _ = bumpPageRevision(sel.pageIndex)
        inkVersion += 1
        scheduleSave()
    }

    func recolorSelectedPDFMarkup(colorHex: String) {
        guard let sel = selectedPDFMarkup else { return }
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let opacity = settings.highlighterOpacity
        mutateContent(page: sel.pageIndex) { content in
            guard let idx = content.pdfMarkups.firstIndex(where: { $0.id == sel.markupID }),
                  ink.isEditable(layerID: content.pdfMarkups[idx].layerID) else { return }
            content.pdfMarkups[idx].colorHex = colorHex
            if content.pdfMarkups[idx].hasHighlight {
                content.pdfMarkups[idx].opacity = opacity
            }
        }
    }

    func restyleSelectedPDFMarkup(kind: PDFMarkupKind) {
        guard let sel = selectedPDFMarkup else { return }
        let finishTrace = traceMutation()
        defer { finishTrace() }
        let highlightOpacity = settings.highlighterOpacity
        mutateContent(page: sel.pageIndex) { content in
            guard let idx = content.pdfMarkups.firstIndex(where: { $0.id == sel.markupID }),
                  ink.isEditable(layerID: content.pdfMarkups[idx].layerID) else { return }
            var nextStyles = content.pdfMarkups[idx].effectiveStyles
            if nextStyles.contains(kind) {
                // Keep at least one active style so the markup doesn't become invisible; delete uses the trash button.
                if nextStyles.count > 1 {
                    nextStyles.remove(kind)
                }
            } else {
                nextStyles.insert(kind)
            }
            content.pdfMarkups[idx].styles = nextStyles
            content.pdfMarkups[idx].kind = nextStyles.contains(.highlight)
                ? .highlight
                : (nextStyles.contains(.underline) ? .underline : .strikethrough)
            if nextStyles.contains(.highlight) {
                if content.pdfMarkups[idx].opacity > 0.85 {
                    content.pdfMarkups[idx].opacity = highlightOpacity
                }
            } else {
                content.pdfMarkups[idx].opacity = 0.92
            }
        }
    }

    func duplicateSelectedPDFMarkup() {
        guard let sel = selectedPDFMarkup else { return }
        let finishTrace = traceMutation()
        defer { finishTrace() }
        var createdID: UUID?
        mutateContent(page: sel.pageIndex) { content in
            guard let idx = content.pdfMarkups.firstIndex(where: { $0.id == sel.markupID }),
                  ink.isEditable(layerID: content.pdfMarkups[idx].layerID) else { return }
            var copy = content.pdfMarkups[idx]
            copy.id = UUID()
            content.pdfMarkups.insert(copy, at: idx + 1)
            createdID = copy.id
        }
        if let newID = createdID {
            selectedPDFMarkup = SelectedPDFMarkupState(
                pageIndex: sel.pageIndex,
                markupID: newID,
                screenBounds: sel.screenBounds
            )
        }
    }

    func deleteSelectedPDFMarkup() {
        guard let sel = selectedPDFMarkup else { return }
        let finishTrace = traceMutation()
        defer { finishTrace() }
        mutateContent(page: sel.pageIndex) { content in
            content.pdfMarkups.removeAll { $0.id == sel.markupID && ink.isEditable(layerID: $0.layerID) }
        }
        selectedPDFMarkup = nil
    }

    // MARK: Favorites (apply / save / delete on long press)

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
              settings.selectedTool.usesColorAndWidth else { return }
        var updated = settings
        updated.favorites[slot] = FavoritePreset(
            tool: settings.selectedTool,
            colorHex: settings.colorHex(for: settings.selectedTool),
            width: settings.width(for: settings.selectedTool)
        )
        settings = updated
    }

    func removeFavorite(slot: Int) {
        guard settings.favorites.indices.contains(slot) else { return }
        var updated = settings
        updated.favorites[slot] = nil
        settings = updated
    }

    // MARK: Toolbar ordering & visibility customization

    func moveToolbarTools(from source: IndexSet, to destination: Int) {
        var order = settings.normalizedToolbarOrder
        order.move(fromOffsets: source, toOffset: destination)
        settings.toolbarOrder = order
    }

    func moveToolbarTool(_ kind: ToolKind, up: Bool) {
        var order = settings.normalizedToolbarOrder
        guard let idx = order.firstIndex(of: kind) else { return }
        let dest = up ? idx - 1 : idx + 1
        guard order.indices.contains(dest) else { return }
        order.swapAt(idx, dest)
        settings.toolbarOrder = order
    }

    func setToolbarToolVisible(_ kind: ToolKind, visible: Bool) {
        var updated = settings
        if visible {
            updated.hiddenTools.remove(kind)
        } else {
            // Keep at least one tool visible on the toolbar!
            let remaining = updated.normalizedToolbarOrder.filter {
                $0 != kind && !updated.hiddenTools.contains($0)
            }
            guard !remaining.isEmpty else { return }
            updated.hiddenTools.insert(kind)
            if updated.selectedTool == kind, let firstVisible = remaining.first {
                updated.selectedTool = firstVisible
            }
        }
        settings = updated
    }

    func resetToolbarCustomization() {
        var updated = settings
        updated.toolbarOrder = ToolKind.allCases
        updated.hiddenTools = []
        settings = updated
    }

    // MARK: Apple Pencil gestures

    func pencilDoubleTap() {
        if settings.selectedTool == .eraser {
            settings.selectedTool = toolBeforeEraser ?? .aeroPen
            toolBeforeEraser = nil
        } else {
            toolBeforeEraser = settings.selectedTool
            settings.selectedTool = .eraser
        }
    }

    /// Pencil Pro squeeze: hold for eraser, release to return.
    /// If the Pencil tip is still touching the screen erasing when squeeze is released,
    /// stay in eraser mode until the Pencil tip lifts from the canvas!
    func pencilSqueeze(began: Bool) {
        if began {
            pendingSqueezeRestore = false
            if settings.selectedTool != .eraser {
                toolBeforeSqueeze = settings.selectedTool
                settings.selectedTool = .eraser
            }
        } else {
            if isCanvasTouchActive {
                pendingSqueezeRestore = true
            } else if let previous = toolBeforeSqueeze {
                settings.selectedTool = previous
                toolBeforeSqueeze = nil
            }
        }
    }

    // MARK: Export

    func exportPDF() -> URL? {
        export(kind: .annotatedPDFAllPages)
    }

    func exportCustomURLs(_ options: DocumentStore.ExportOptions) -> [URL] {
        let urls = store.exportCustomURLs(item: item, ink: ink, options: options)
        if urls.isEmpty { errorMessage = store.errorMessage ?? L10n("导出失败。") }
        return urls
    }

    func exportInBackground(itemSnapshot: LibraryItem,
                            inkSnapshot: DocumentInkData,
                            options: DocumentStore.ExportOptions,
                            progress: ((Double, String) -> Void)? = nil) -> [URL] {
        let urls = store.exportCustomURLs(
            item: itemSnapshot, ink: inkSnapshot, options: options, progress: progress)
        if urls.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.errorMessage = self?.store.errorMessage ?? L10n("导出失败。")
            }
        }
        return urls
    }

    func exportCustom(_ options: DocumentStore.ExportOptions) -> URL? {
        exportCustomURLs(options).first
    }

    func export(kind: DocumentStore.ExportKind) -> URL? {
        let url = store.export(item: item, ink: ink, kind: kind, currentPage: currentPage)
        if url == nil {
            errorMessage = store.errorMessage ?? L10n("导出失败。")
        }
        return url
    }

    // MARK: Bookmarks & outline

    func toggleBookmarkCurrentPage() {
        toggleBookmark(page: currentPage)
    }

    func toggleBookmark(page: Int) {
        let finishTrace = traceMutation()
        defer { finishTrace() }
        if let index = ink.bookmarks.firstIndex(where: { $0.page == page }) {
            ink.bookmarks.remove(at: index)
        } else {
            ink.bookmarks.append(PageBookmark(
                page: page, title: L10nFormat("第 %d 页", page + 1)))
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
}
