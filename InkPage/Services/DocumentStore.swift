import Foundation
import PDFKit
import UIKit

/// Local-first library: each document is a folder containing the original
/// `document.pdf` plus a vector-ink sidecar `ink.json`. Nothing leaves the
/// device; export produces a flattened PDF for sharing.
final class DocumentStore: ObservableObject {
    @Published var items: [LibraryItem] = []
    @Published var folders: [String] = []
    @Published var errorMessage: String?

    private let fileManager = FileManager.default
    private var libraryURL: URL {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("InkPageLibrary", isDirectory: true)
    }
    private var indexURL: URL { libraryURL.appendingPathComponent("library.json") }

    init() {
        try? fileManager.createDirectory(at: libraryURL, withIntermediateDirectories: true)
        loadIndex()
        loadFolders()
    }

    // MARK: Subject folders

    private var foldersURL: URL { libraryURL.appendingPathComponent("folders.json") }

    private func loadFolders() {
        if let data = try? Data(contentsOf: foldersURL),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            folders = decoded
        } else {
            folders = ["课堂笔记", "教材及资料", "试卷与练习"]
            saveFolders()
        }
        // Folders referenced by items always exist.
        for item in items where !folders.contains(item.folder) {
            folders.append(item.folder)
        }
    }

    private func saveFolders() {
        if let data = try? JSONEncoder().encode(folders) {
            try? data.write(to: foldersURL, options: .atomic)
        }
    }

    func addFolder(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !folders.contains(trimmed) else { return }
        folders.append(trimmed)
        saveFolders()
    }

    func deleteFolder(_ name: String) {
        folders.removeAll { $0 == name || $0.hasPrefix(name + "/") }
        for index in items.indices
        where items[index].folder == name || items[index].folder.hasPrefix(name + "/") {
            items[index].folder = "未分类"
        }
        if !folders.contains("未分类") { folders.append("未分类") }
        saveFolders()
        saveIndex()
    }

    func move(_ item: LibraryItem, to folder: String) {
        var copy = item
        copy.folder = folder
        copy.modifiedAt = Date()
        addFolder(folder)
        upsert(copy)
    }

    func count(in folder: String) -> Int {
        items.filter { $0.folder == folder || $0.folder.hasPrefix(folder + "/") }.count
    }

    // MARK: Paths

    func folderURL(for item: LibraryItem) -> URL {
        libraryURL.appendingPathComponent(item.id.uuidString, isDirectory: true)
    }
    func pdfURL(for item: LibraryItem) -> URL {
        folderURL(for: item).appendingPathComponent("document.pdf")
    }
    func inkURL(for item: LibraryItem) -> URL {
        folderURL(for: item).appendingPathComponent("ink.json")
    }

    // MARK: Index

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([LibraryItem].self, from: data) else {
            items = []
            return
        }
        items = decoded.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    private func upsert(_ item: LibraryItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
        } else {
            items.insert(item, at: 0)
        }
        items.sort { $0.modifiedAt > $1.modifiedAt }
        saveIndex()
    }

    // MARK: Create / import / delete

    @discardableResult
    func importPDF(from url: URL, folder: String = "未分类") -> LibraryItem? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let document = PDFDocument(url: url), document.pageCount > 0 else {
            errorMessage = "无法打开这个 PDF 文件。"
            return nil
        }
        var item = LibraryItem(
            title: url.deletingPathExtension().lastPathComponent,
            pageCount: document.pageCount,
            isNotebook: false,
            folder: folder
        )
        do {
            try fileManager.createDirectory(at: folderURL(for: item), withIntermediateDirectories: true)
            let destination = pdfURL(for: item)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.copyItem(at: url, to: destination)
            try saveInk(DocumentInkData(), for: item)
        } catch {
            errorMessage = "导入失败：\(error.localizedDescription)"
            return nil
        }
        item.modifiedAt = Date()
        upsert(item)
        return item
    }

    @discardableResult
    func importScannedImages(_ images: [UIImage],
                             folder: String = "未分类") -> LibraryItem? {
        guard !images.isEmpty else { return nil }
        let pageSize = CGSize(width: 595, height: 842)
        let renderer = UIGraphicsPDFRenderer(
            bounds: CGRect(origin: .zero, size: pageSize))
        let data = renderer.pdfData { context in
            for image in images {
                context.beginPage()
                let scale = min(pageSize.width / image.size.width,
                                pageSize.height / image.size.height)
                let size = CGSize(width: image.size.width * scale,
                                  height: image.size.height * scale)
                image.draw(in: CGRect(
                    x: (pageSize.width - size.width) / 2,
                    y: (pageSize.height - size.height) / 2,
                    width: size.width, height: size.height))
            }
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        var item = LibraryItem(
            title: "扫描 \(formatter.string(from: Date()))",
            pageCount: images.count, isNotebook: false, folder: folder)
        do {
            try fileManager.createDirectory(
                at: folderURL(for: item), withIntermediateDirectories: true)
            try data.write(to: pdfURL(for: item), options: .atomic)
            try saveInk(DocumentInkData(), for: item)
            items.insert(item, at: 0)
            persistLibrary()
            return item
        } catch {
            errorMessage = "保存扫描失败：\(error.localizedDescription)"
            return nil
        }
    }

    func createNotebook(template: PageTemplate, folder: String = "未分类") -> LibraryItem? {
        let pageSize = CGSize(width: 595, height: 842) // A4
        let data = Self.blankPDFData(pageSize: pageSize, pages: 1)
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        var item = LibraryItem(
            title: "笔记 \(formatter.string(from: Date()))",
            pageCount: 1,
            isNotebook: true,
            folder: folder
        )
        do {
            try fileManager.createDirectory(at: folderURL(for: item), withIntermediateDirectories: true)
            try data.write(to: pdfURL(for: item), options: .atomic)
            try saveInk(DocumentInkData(template: template), for: item)
        } catch {
            errorMessage = "新建笔记失败：\(error.localizedDescription)"
            return nil
        }
        item.modifiedAt = Date()
        upsert(item)
        return item
    }

    func delete(_ item: LibraryItem) {
        try? fileManager.removeItem(at: folderURL(for: item))
        items.removeAll { $0.id == item.id }
        saveIndex()
    }

    func rename(_ item: LibraryItem, to title: String) {
        var copy = item
        copy.title = title
        copy.modifiedAt = Date()
        upsert(copy)
    }

    // MARK: Ink sidecar

    func loadInk(for item: LibraryItem) -> DocumentInkData {
        guard let data = try? Data(contentsOf: inkURL(for: item)),
              let decoded = try? JSONDecoder().decode(DocumentInkData.self, from: data) else {
            return DocumentInkData()
        }
        return decoded
    }

    func saveInk(_ ink: DocumentInkData, for item: LibraryItem) throws {
        let data = try JSONEncoder().encode(ink)
        try data.write(to: inkURL(for: item), options: .atomic)
    }

    func touch(_ item: LibraryItem, pageCount: Int) {
        var copy = item
        copy.modifiedAt = Date()
        copy.pageCount = pageCount
        upsert(copy)
    }

    // MARK: PDF helpers

    func loadDocument(for item: LibraryItem) -> PDFDocument? {
        PDFDocument(url: pdfURL(for: item))
    }

    func thumbnail(for item: LibraryItem) -> UIImage? {
        guard let document = loadDocument(for: item),
              let page = document.page(at: 0) else { return nil }
        return page.thumbnail(of: CGSize(width: 240, height: 340), for: .cropBox)
    }

    static func blankPDFData(pageSize: CGSize, pages: Int) -> Data {
        let bounds = CGRect(origin: .zero, size: pageSize)
        let renderer = UIGraphicsPDFRenderer(bounds: bounds)
        return renderer.pdfData { context in
            for _ in 0..<max(pages, 1) {
                context.beginPage()
                UIColor.white.setFill()
                context.fill(bounds)
            }
        }
    }

    /// Inserts a blank page (same size as the current page) after `index`.
    /// Returns the reloaded document, or nil on failure.
    func insertBlankPage(in item: LibraryItem, after index: Int) -> PDFDocument? {
        guard let document = loadDocument(for: item),
              let current = document.page(at: index) else { return nil }
        let size = current.bounds(for: .cropBox).size
        let blank = PDFDocument(data: Self.blankPDFData(pageSize: size, pages: 1))
        guard let blankPage = blank?.page(at: 0) else { return nil }
        document.insert(blankPage, at: min(index + 1, document.pageCount))
        guard write(document, for: item) else { return nil }
        return loadDocument(for: item)
    }

    func deletePage(in item: LibraryItem, at index: Int) -> PDFDocument? {
        guard let document = loadDocument(for: item), document.pageCount > 1 else { return nil }
        document.removePage(at: index)
        guard write(document, for: item) else { return nil }
        return loadDocument(for: item)
    }

    private func write(_ document: PDFDocument, for item: LibraryItem) -> Bool {
        guard let data = document.dataRepresentation() else { return false }
        do {
            try data.write(to: pdfURL(for: item), options: .atomic)
            return true
        } catch {
            errorMessage = "保存 PDF 失败：\(error.localizedDescription)"
            return false
        }
    }

    // MARK: Export (flattened: original page + template + vector ink)

    func exportFlattenedPDF(item: LibraryItem, ink: DocumentInkData) -> URL? {
        guard let document = loadDocument(for: item), document.pageCount > 0,
              let firstPage = document.page(at: 0) else { return nil }
        let firstBounds = firstPage.bounds(for: .cropBox)
        let renderer = UIGraphicsPDFRenderer(bounds: firstBounds)
        let data = renderer.pdfData { context in
            for index in 0..<document.pageCount {
                guard let page = document.page(at: index) else { continue }
                let bounds = page.bounds(for: .cropBox)
                context.beginPage(withBounds: CGRect(origin: .zero, size: bounds.size), pageInfo: [:])
                let cg = context.cgContext
                // PDFPage.draw expects a bottom-left origin context.
                cg.saveGState()
                cg.translateBy(x: 0, y: bounds.height)
                cg.scaleBy(x: 1, y: -1)
                cg.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
                page.draw(with: .cropBox, to: cg)
                cg.restoreGState()
                // Ink is stored in top-left page coordinates.
                StrokeRenderer.drawPage(
                    template: ink.template,
                    content: ink.content(for: index),
                    layers: ink.layers,
                    in: CGRect(origin: .zero, size: bounds.size),
                    context: cg
                )
            }
        }
        let safeTitle = item.title.replacingOccurrences(of: "/", with: "-")
        let url = fileManager.temporaryDirectory
            .appendingPathComponent("\(safeTitle)-批注.pdf")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            errorMessage = "导出失败：\(error.localizedDescription)"
            return nil
        }
    }

    // MARK: v2 — pages, export variants, audio, OCR rendering

    func duplicatePage(in item: LibraryItem, at index: Int) -> PDFDocument? {
        guard let document = loadDocument(for: item),
              let page = document.page(at: index),
              let copy = page.copy() as? PDFPage else { return nil }
        document.insert(copy, at: min(index + 1, document.pageCount))
        guard write(document, for: item) else { return nil }
        return loadDocument(for: item)
    }

    func pageThumbnail(for item: LibraryItem, page index: Int,
                       ink: DocumentInkData) -> UIImage? {
        renderPageImage(item: item, ink: ink, page: index, scale: 0.35)
    }

    /// Renders one page (PDF + template + ink/content) to an image.
    func renderPageImage(item: LibraryItem, ink: DocumentInkData,
                         page index: Int, scale: CGFloat,
                         includeBackground: Bool = true) -> UIImage? {
        guard let document = loadDocument(for: item),
              let page = document.page(at: index) else { return nil }
        let bounds = page.bounds(for: .cropBox)
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { rendererContext in
            let cg = rendererContext.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            if includeBackground {
                cg.saveGState()
                cg.scaleBy(x: scale, y: scale)
                cg.translateBy(x: 0, y: bounds.height)
                cg.scaleBy(x: 1, y: -1)
                cg.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
                page.draw(with: .cropBox, to: cg)
                cg.restoreGState()
            }
            cg.saveGState()
            cg.scaleBy(x: scale, y: scale)
            StrokeRenderer.drawPage(
                template: ink.template,
                content: ink.content(for: index),
                    layers: ink.layers,
                in: CGRect(origin: .zero, size: bounds.size),
                context: cg
            )
            cg.restoreGState()
        }
    }

    struct ExportOptions {
        var pages: [Int]
        var includeNotes = true
        var includeTape = true
        var includeBackground = true
        var asPNG = false
    }

    /// Custom export: chosen pages, with/without notes, tape, background.
    func exportCustom(item: LibraryItem, ink: DocumentInkData,
                      options: ExportOptions) -> URL? {
        guard let document = loadDocument(for: item) else { return nil }
        var filtered = ink
        if !options.includeNotes {
            filtered.pages = [:]; filtered.textPages = [:]; filtered.imagePages = [:]
        }
        if !options.includeTape { filtered.tapePages = [:] }
        if !options.includeBackground { filtered.template = .none }
        let pages = options.pages.filter { $0 >= 0 && $0 < document.pageCount }
        guard !pages.isEmpty else { return nil }
        let safeTitle = item.title.replacingOccurrences(of: "/", with: "-")
        if options.asPNG {
            guard let image = renderPageImage(
                item: item, ink: filtered, page: pages[0], scale: 2,
                includeBackground: options.includeBackground),
                  let data = image.pngData() else { return nil }
            let url = fileManager.temporaryDirectory
                .appendingPathComponent("\(safeTitle)-第\(pages[0] + 1)页.png")
            do { try data.write(to: url, options: .atomic); return url }
            catch { errorMessage = "导出失败：\(error.localizedDescription)"; return nil }
        }
        guard let firstPage = document.page(at: pages[0]) else { return nil }
        let renderer = UIGraphicsPDFRenderer(
            bounds: CGRect(origin: .zero,
                           size: firstPage.bounds(for: .cropBox).size))
        let data = renderer.pdfData { context in
            for index in pages {
                guard let page = document.page(at: index) else { continue }
                let bounds = page.bounds(for: .cropBox)
                context.beginPage(
                    withBounds: CGRect(origin: .zero, size: bounds.size),
                    pageInfo: [:])
                let cg = context.cgContext
                if options.includeBackground {
                    cg.saveGState()
                    cg.translateBy(x: 0, y: bounds.height)
                    cg.scaleBy(x: 1, y: -1)
                    cg.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
                    page.draw(with: .cropBox, to: cg)
                    cg.restoreGState()
                }
                StrokeRenderer.drawPage(
                    template: filtered.template,
                    content: filtered.content(for: index),
                    layers: filtered.layers,
                    in: CGRect(origin: .zero, size: bounds.size),
                    context: cg)
            }
        }
        let url = fileManager.temporaryDirectory
            .appendingPathComponent("\(safeTitle)-导出.pdf")
        do { try data.write(to: url, options: .atomic); return url }
        catch { errorMessage = "导出失败：\(error.localizedDescription)"; return nil }
    }

    enum ExportKind {
        case annotatedPDFAllPages
        case annotatedPDFCurrentPage
        case currentPagePNG
        case originalPDF
    }

    func export(item: LibraryItem, ink: DocumentInkData,
                kind: ExportKind, currentPage: Int) -> URL? {
        let safeTitle = item.title.replacingOccurrences(of: "/", with: "-")
        switch kind {
        case .annotatedPDFAllPages:
            return exportFlattenedPDF(item: item, ink: ink)
        case .annotatedPDFCurrentPage:
            guard let document = loadDocument(for: item),
                  let page = document.page(at: currentPage) else { return nil }
            let bounds = page.bounds(for: .cropBox)
            let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: bounds.size))
            let data = renderer.pdfData { context in
                context.beginPage()
                let cg = context.cgContext
                cg.saveGState()
                cg.translateBy(x: 0, y: bounds.height)
                cg.scaleBy(x: 1, y: -1)
                cg.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
                page.draw(with: .cropBox, to: cg)
                cg.restoreGState()
                StrokeRenderer.drawPage(
                    template: ink.template,
                    content: ink.content(for: currentPage),
                    layers: ink.layers,
                    in: CGRect(origin: .zero, size: bounds.size),
                    context: cg
                )
            }
            let url = fileManager.temporaryDirectory
                .appendingPathComponent("\(safeTitle)-第\(currentPage + 1)页.pdf")
            do {
                try data.write(to: url, options: .atomic)
                return url
            } catch {
                errorMessage = "导出失败：\(error.localizedDescription)"
                return nil
            }
        case .currentPagePNG:
            guard let image = renderPageImage(item: item, ink: ink,
                                              page: currentPage, scale: 2),
                  let data = image.pngData() else { return nil }
            let url = fileManager.temporaryDirectory
                .appendingPathComponent("\(safeTitle)-第\(currentPage + 1)页.png")
            do {
                try data.write(to: url, options: .atomic)
                return url
            } catch {
                errorMessage = "导出失败：\(error.localizedDescription)"
                return nil
            }
        case .originalPDF:
            let url = fileManager.temporaryDirectory
                .appendingPathComponent("\(safeTitle)-原文件.pdf")
            do {
                if fileManager.fileExists(atPath: url.path) {
                    try fileManager.removeItem(at: url)
                }
                try fileManager.copyItem(at: pdfURL(for: item), to: url)
                return url
            } catch {
                errorMessage = "导出失败：\(error.localizedDescription)"
                return nil
            }
        }
    }

    func audioFolderURL(for item: LibraryItem) -> URL {
        let url = folderURL(for: item).appendingPathComponent("audio", isDirectory: true)
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
