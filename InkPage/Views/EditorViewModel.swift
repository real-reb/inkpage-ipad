import Foundation
import PDFKit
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

    private let store: DocumentStore
    private var undoStack: [DocumentInkData] = []
    private var redoStack: [DocumentInkData] = []
    private var toolBeforeEraser: ToolKind?
    private var toolBeforeSqueeze: ToolKind?

    private static let settingsKey = "inkpage.toolSettings.v1"

    init(item: LibraryItem, store: DocumentStore) {
        self.item = item
        self.store = store
        self.document = store.loadDocument(for: item)
        self.ink = store.loadInk(for: item)
        self.pageCount = document?.pageCount ?? item.pageCount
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
        ink.setStrokes([], for: currentPage)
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
        let url = store.exportFlattenedPDF(item: item, ink: ink)
        if url == nil {
            errorMessage = store.errorMessage ?? "导出失败。"
        }
        return url
    }
}
