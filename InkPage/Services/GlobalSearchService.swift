import CoreGraphics
import Foundation
import PDFKit
import UIKit
import Vision

/// Persistent cross-notebook full-text search index (Titles + PDF text + TextBoxes +
/// cached Handwriting OCR + Audio Transcripts + Page `#Tags`).
final class GlobalSearchService: ObservableObject {
    static let shared = GlobalSearchService()

    enum MatchKind: String, Codable, Equatable {
        case title = "标题"
        case tag = "标签"
        case handwriting = "手写"
        case pdf = "PDF"
        case textBox = "文本框"
        case transcript = "转写"

        var systemImage: String {
            switch self {
            case .title: return "doc.text"
            case .tag: return "number"
            case .handwriting: return "pencil.and.outline"
            case .pdf: return "doc.richtext"
            case .textBox: return "textformat"
            case .transcript: return "waveform.badge.magnifyingglass"
            }
        }
    }

    struct IndexedPage: Codable, Equatable {
        var pageIndex: Int
        var strokeHash: Int
        var pdfText: String
        var boxText: String
        var handwritingOCR: String
        var tags: [String]
        var pdfOCRVersion: Int? = nil
    }

    private static let currentPDFOCRVersion = 1

    struct IndexedNote: Codable, Equatable {
        var noteID: UUID
        var modifiedAt: Date
        var pages: [IndexedPage]
        var transcriptText: String
    }

    struct SearchHit: Identifiable, Equatable {
        var id: String { "\(item.id.uuidString)#\(pageIndex)#\(kind.rawValue)" }
        let item: LibraryItem
        let pageIndex: Int
        let kind: MatchKind
        let snippet: String
    }

    struct TagSummary: Identifiable, Equatable {
        var id: String { tag }
        let tag: String
        let pageCount: Int
    }

    struct TaggedPageRef: Identifiable, Equatable {
        var id: String { "\(item.id.uuidString)#\(pageIndex)" }
        let item: LibraryItem
        let pageIndex: Int
        let tags: [String]
    }

    @Published private(set) var indexByNoteID: [UUID: IndexedNote] = [:]
    @Published private(set) var isIndexingOCR = false
    @Published private(set) var ocrProgressText: String?

    private let indexURL: URL
    private let workQueue = DispatchQueue(label: "com.lou.inkpage.globalsearch", qos: .utility)
    private var ocrTask: Task<Void, Never>?

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("InkPage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        indexURL = dir.appendingPathComponent("global_search_index.json")
        loadFromDisk()
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([IndexedNote].self, from: data) else {
            return
        }
        var map: [UUID: IndexedNote] = [:]
        for entry in decoded {
            map[entry.noteID] = entry
        }
        indexByNoteID = map
    }

    private func saveToDisk(_ snapshot: [UUID: IndexedNote]) {
        let arr = Array(snapshot.values)
        if let data = try? JSONEncoder().encode(arr) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    /// Incrementally refreshes metadata/PDF/text/tags/transcripts immediately, then runs cached
    /// background Apple Vision OCR only on pages whose strokes changed.
    func refreshIndex(for items: [LibraryItem], store: DocumentStore, runBackgroundOCR: Bool = true) {
        let snapshots: [(item: LibraryItem, pdfURL: URL, inkURL: URL, audioFolder: URL)] = items.map {
            ($0, store.pdfURL(for: $0), store.inkURL(for: $0), store.audioFolderURL(for: $0))
        }
        let existing = indexByNoteID
        workQueue.async { [weak self] in
            guard let self else { return }
            var updated = existing
            let validIDs = Set(snapshots.map(\.item.id))
            updated = updated.filter { validIDs.contains($0.key) }

            var ocrQueue: [(item: LibraryItem, pageIndex: Int, strokes: [InkStroke], strokeHash: Int)] = []
            var pdfOCRQueue: [(item: LibraryItem, pageIndex: Int, pdfURL: URL)] = []

            for entry in snapshots {
                let ink = Self.loadInkDirect(from: entry.inkURL)
                let prevNote = updated[entry.item.id]
                let prevPages = Dictionary(uniqueKeysWithValues: (prevNote?.pages ?? []).map { ($0.pageIndex, $0) })

                let pdfDoc = entry.item.isWhiteboard ? nil : PDFDocument(url: entry.pdfURL)
                let pdfCount = pdfDoc?.pageCount ?? 0
                let maxInkPage = max(
                    ink.pages.keys.compactMap(Int.init).max() ?? 0,
                    ink.textPages.keys.compactMap(Int.init).max() ?? 0,
                    ink.pageTags.keys.compactMap(Int.init).max() ?? 0
                )
                let totalPages = entry.item.isWhiteboard ? 1 : max(1, pdfCount, maxInkPage + 1)

                var indexedPages: [IndexedPage] = []
                indexedPages.reserveCapacity(totalPages)

                for p in 0..<totalPages {
                    let strokes = ink.strokes(for: p).filter { $0.tool != .highlighter && $0.tool != .laserPointer }
                    let sHash = Self.strokeFingerprint(strokes)
                    let prevPage = prevPages[p]

                    let pdfText: String
                    var pagePDFOCRVersion: Int? = nil
                    if let prev = prevPage,
                       prevNote?.modifiedAt == entry.item.modifiedAt,
                       prev.pdfOCRVersion == Self.currentPDFOCRVersion {
                        pdfText = prev.pdfText
                        pagePDFOCRVersion = Self.currentPDFOCRVersion
                    } else if let pdfPage = pdfDoc?.page(at: p) {
                        pdfText = PDFTextLayoutEngine.shared.extractVectorSearchText(for: pdfPage)
                        if runBackgroundOCR && PDFTextLayoutEngine.shared.needsSearchVisionOCR(for: pdfPage) {
                            pdfOCRQueue.append((entry.item, p, entry.pdfURL))
                        } else {
                            pagePDFOCRVersion = Self.currentPDFOCRVersion
                        }
                    } else {
                        pdfText = ""
                        pagePDFOCRVersion = Self.currentPDFOCRVersion
                    }

                    let boxText = ink.texts(for: p).map(\.text).joined(separator: "\n")
                    let tags = ink.tags(for: p)

                    let cachedOCR: String
                    if let prev = prevPage, prev.strokeHash == sHash {
                        cachedOCR = prev.handwritingOCR
                    } else {
                        cachedOCR = ""
                        if runBackgroundOCR && !strokes.isEmpty {
                            ocrQueue.append((entry.item, p, strokes, sHash))
                        }
                    }

                    indexedPages.append(IndexedPage(
                        pageIndex: p,
                        strokeHash: sHash,
                        pdfText: pdfText,
                        boxText: boxText,
                        handwritingOCR: cachedOCR,
                        tags: tags,
                        pdfOCRVersion: pagePDFOCRVersion
                    ))
                }

                let transcriptText = Self.loadTranscripts(in: entry.audioFolder)
                updated[entry.item.id] = IndexedNote(
                    noteID: entry.item.id,
                    modifiedAt: entry.item.modifiedAt,
                    pages: indexedPages,
                    transcriptText: transcriptText
                )
            }

            self.saveToDisk(updated)
            DispatchQueue.main.async {
                self.indexByNoteID = updated
            }

            if runBackgroundOCR && (!ocrQueue.isEmpty || !pdfOCRQueue.isEmpty) {
                self.scheduleBackgroundOCR(ocrQueue, pdfJobs: pdfOCRQueue)
            }
        }
    }

    /// Fast single-note incremental update invoked right after saving ink or tags.
    func updateSingleNote(_ item: LibraryItem, ink: DocumentInkData, store: DocumentStore) {
        let pdfURL = store.pdfURL(for: item)
        let audioFolder = store.audioFolderURL(for: item)
        let prevNote = indexByNoteID[item.id]
        workQueue.async { [weak self] in
            guard let self else { return }
            let prevPages = Dictionary(uniqueKeysWithValues: (prevNote?.pages ?? []).map { ($0.pageIndex, $0) })
            let pdfDoc = item.isWhiteboard ? nil : PDFDocument(url: pdfURL)
            let pdfCount = pdfDoc?.pageCount ?? 0
            let maxInkPage = max(
                ink.pages.keys.compactMap(Int.init).max() ?? 0,
                ink.textPages.keys.compactMap(Int.init).max() ?? 0,
                ink.pageTags.keys.compactMap(Int.init).max() ?? 0
            )
            let totalPages = item.isWhiteboard ? 1 : max(1, pdfCount, maxInkPage + 1)

            var indexedPages: [IndexedPage] = []
            var ocrQueue: [(item: LibraryItem, pageIndex: Int, strokes: [InkStroke], strokeHash: Int)] = []
            var pdfOCRQueue: [(item: LibraryItem, pageIndex: Int, pdfURL: URL)] = []

            for p in 0..<totalPages {
                let strokes = ink.strokes(for: p).filter { $0.tool != .highlighter && $0.tool != .laserPointer }
                let sHash = Self.strokeFingerprint(strokes)
                let prevPage = prevPages[p]
                let pdfText: String
                var pagePDFOCRVersion: Int? = nil
                if let prev = prevPage, prev.pdfOCRVersion == Self.currentPDFOCRVersion {
                    pdfText = prev.pdfText
                    pagePDFOCRVersion = Self.currentPDFOCRVersion
                } else if let pdfPage = pdfDoc?.page(at: p) {
                    pdfText = PDFTextLayoutEngine.shared.extractVectorSearchText(for: pdfPage)
                    if PDFTextLayoutEngine.shared.needsSearchVisionOCR(for: pdfPage) {
                        pdfOCRQueue.append((item, p, pdfURL))
                    } else {
                        pagePDFOCRVersion = Self.currentPDFOCRVersion
                    }
                } else {
                    pdfText = ""
                    pagePDFOCRVersion = Self.currentPDFOCRVersion
                }
                let boxText = ink.texts(for: p).map(\.text).joined(separator: "\n")
                let tags = ink.tags(for: p)

                let cachedOCR: String
                if let prev = prevPage, prev.strokeHash == sHash {
                    cachedOCR = prev.handwritingOCR
                } else {
                    cachedOCR = ""
                    if !strokes.isEmpty {
                        ocrQueue.append((item, p, strokes, sHash))
                    }
                }
                indexedPages.append(IndexedPage(
                    pageIndex: p,
                    strokeHash: sHash,
                    pdfText: pdfText,
                    boxText: boxText,
                    handwritingOCR: cachedOCR,
                    tags: tags,
                    pdfOCRVersion: pagePDFOCRVersion
                ))
            }

            let transcriptText = Self.loadTranscripts(in: audioFolder)
            let noteEntry = IndexedNote(
                noteID: item.id,
                modifiedAt: item.modifiedAt,
                pages: indexedPages,
                transcriptText: transcriptText
            )

            DispatchQueue.main.async {
                self.indexByNoteID[item.id] = noteEntry
                let snapshot = self.indexByNoteID
                self.workQueue.async { self.saveToDisk(snapshot) }
            }
            if !ocrQueue.isEmpty || !pdfOCRQueue.isEmpty {
                self.scheduleBackgroundOCR(ocrQueue, pdfJobs: pdfOCRQueue)
            }
        }
    }

    private func scheduleBackgroundOCR(
        _ jobs: [(item: LibraryItem, pageIndex: Int, strokes: [InkStroke], strokeHash: Int)],
        pdfJobs: [(item: LibraryItem, pageIndex: Int, pdfURL: URL)] = []
    ) {
        let totalCount = jobs.count + pdfJobs.count
        guard totalCount > 0 else { return }
        ocrTask?.cancel()
        ocrTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await MainActor.run {
                self.isIndexingOCR = true
                self.ocrProgressText = L10nFormat("正在后台索引手写与扫描 PDF（%d 页）…", totalCount)
            }
            var completed = 0
            for job in jobs {
                if Task.isCancelled { break }
                let recognized = Self.recognizeHandwriting(strokes: job.strokes)
                completed += 1
                await MainActor.run {
                    if var note = self.indexByNoteID[job.item.id],
                       let pIdx = note.pages.firstIndex(where: { $0.pageIndex == job.pageIndex }) {
                        if note.pages[pIdx].strokeHash == job.strokeHash {
                            note.pages[pIdx].handwritingOCR = recognized
                            self.indexByNoteID[job.item.id] = note
                        }
                    }
                    if completed == totalCount || completed % 3 == 0 {
                        let snap = self.indexByNoteID
                        self.workQueue.async { self.saveToDisk(snap) }
                    }
                }
            }

            var cachedPDFURL: URL?
            var cachedPDFDoc: PDFDocument?
            for pdfJob in pdfJobs {
                if Task.isCancelled { break }
                if cachedPDFURL != pdfJob.pdfURL {
                    cachedPDFURL = pdfJob.pdfURL
                    cachedPDFDoc = PDFDocument(url: pdfJob.pdfURL)
                }
                let recognizedPDF: String = autoreleasepool {
                    guard let page = cachedPDFDoc?.page(at: pdfJob.pageIndex) else { return "" }
                    return PDFTextLayoutEngine.shared.extractSearchableText(for: page, runVisionIfNeeded: true)
                }
                completed += 1
                await MainActor.run {
                    if var note = self.indexByNoteID[pdfJob.item.id],
                       let pIdx = note.pages.firstIndex(where: { $0.pageIndex == pdfJob.pageIndex }) {
                        note.pages[pIdx].pdfText = recognizedPDF
                        note.pages[pIdx].pdfOCRVersion = Self.currentPDFOCRVersion
                        self.indexByNoteID[pdfJob.item.id] = note
                    }
                    if completed == totalCount || completed % 3 == 0 {
                        let snap = self.indexByNoteID
                        self.workQueue.async { self.saveToDisk(snap) }
                    }
                }
            }

            await MainActor.run {
                self.isIndexingOCR = false
                self.ocrProgressText = nil
            }
        }
    }

    // MARK: - Search & Tag Aggregation Queries

    func search(query rawQuery: String, in items: [LibraryItem]) -> [SearchHit] {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let tagQuery = q.hasPrefix("#") ? String(q.dropFirst()) : q
        var hits: [SearchHit] = []
        var seen = Set<String>()

        func appendHit(_ hit: SearchHit) {
            if seen.insert(hit.id).inserted {
                hits.append(hit)
            }
        }

        for item in items {
            if let indexed = indexByNoteID[item.id] {
                for page in indexed.pages {
                    if let matchedTag = page.tags.first(where: { $0.localizedCaseInsensitiveContains(tagQuery) }) {
                        appendHit(SearchHit(item: item, pageIndex: page.pageIndex, kind: .tag, snippet: "#\(matchedTag)"))
                    }
                    if let snip = Self.extractSnippet(in: page.boxText, query: q) {
                        appendHit(SearchHit(item: item, pageIndex: page.pageIndex, kind: .textBox, snippet: snip))
                    }
                    if let snip = Self.extractSnippet(in: page.handwritingOCR, query: q) {
                        appendHit(SearchHit(item: item, pageIndex: page.pageIndex, kind: .handwriting, snippet: snip))
                    }
                    if let snip = Self.extractSnippet(in: page.pdfText, query: q) {
                        appendHit(SearchHit(item: item, pageIndex: page.pageIndex, kind: .pdf, snippet: snip))
                    }
                }
                if let snip = Self.extractSnippet(in: indexed.transcriptText, query: q) {
                    appendHit(SearchHit(item: item, pageIndex: 0, kind: .transcript, snippet: snip))
                }
            }
        }
        return hits
    }

    func allTagSummaries(for items: [LibraryItem]) -> [TagSummary] {
        let validIDs = Set(items.map(\.id))
        var counts: [String: Int] = [:]
        for (noteID, indexed) in indexByNoteID where validIDs.contains(noteID) {
            for page in indexed.pages {
                for tag in page.tags {
                    counts[tag, default: 0] += 1
                }
            }
        }
        return counts
            .map { TagSummary(tag: $0.key, pageCount: $0.value) }
            .sorted { $0.pageCount != $1.pageCount ? $0.pageCount > $1.pageCount : $0.tag < $1.tag }
    }

    func pages(withTag tag: String, in items: [LibraryItem]) -> [TaggedPageRef] {
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        var results: [TaggedPageRef] = []
        for (noteID, indexed) in indexByNoteID {
            guard let item = byID[noteID] else { continue }
            for page in indexed.pages where page.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                results.append(TaggedPageRef(item: item, pageIndex: page.pageIndex, tags: page.tags))
            }
        }
        return results.sorted {
            if $0.item.modifiedAt != $1.item.modifiedAt {
                return $0.item.modifiedAt > $1.item.modifiedAt
            }
            return $0.pageIndex < $1.pageIndex
        }
    }

    // MARK: - Helpers

    private static func loadInkDirect(from url: URL) -> DocumentInkData {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(DocumentInkData.self, from: data) else {
            return DocumentInkData()
        }
        return decoded
    }

    private static func loadTranscripts(in audioFolder: URL) -> String {
        guard let files = try? FileManager.default.contentsOfDirectory(at: audioFolder, includingPropertiesForKeys: nil) else {
            return ""
        }
        var chunks: [String] = []
        for file in files where file.lastPathComponent.hasSuffix(".meta.json") {
            if let data = try? Data(contentsOf: file),
               let meta = try? JSONDecoder().decode(AudioRecordingMeta.self, from: data) {
                let text = meta.transcript.map(\.text).joined(separator: " ")
                if !text.isEmpty { chunks.append(text) }
            }
        }
        return chunks.joined(separator: "\n")
    }

    private static func strokeFingerprint(_ strokes: [InkStroke]) -> Int {
        var hasher = Hasher()
        hasher.combine(strokes.count)
        for s in strokes {
            hasher.combine(s.id)
            hasher.combine(s.points.count)
        }
        return hasher.finalize()
    }

    private static func extractSnippet(in text: String, query: String) -> String? {
        guard !text.isEmpty,
              let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return nil
        }
        let start = text.index(range.lowerBound, offsetBy: -18, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 36, limitedBy: text.endIndex) ?? text.endIndex
        let raw = String(text[start..<end])
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        return "\(prefix)\(raw)\(suffix)"
    }

    private static func recognizeHandwriting(strokes: [InkStroke]) -> String {
        guard !strokes.isEmpty else { return "" }
        let bounds = strokes.reduce(CGRect.null) { $0.union(InkGeometry.strokeBounds($1)) }
            .insetBy(dx: -16, dy: -16)
        guard !bounds.isNull, bounds.width > 4, bounds.height > 4 else { return "" }

        let maxDim: CGFloat = 1400
        let scale = min(2.0, maxDim / max(bounds.width, bounds.height))
        let pxW = max(32, Int(ceil(bounds.width * scale)))
        let pxH = max(32, Int(ceil(bounds.height * scale)))

        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8,
                                  bytesPerRow: pxW * 4, space: space, bitmapInfo: bitmapInfo) else {
            return ""
        }
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
        UIGraphicsPushContext(ctx)
        StrokeRenderer.drawPage(
            template: .none,
            content: PageContent(strokes: strokes),
            in: bounds,
            cullRect: bounds,
            context: ctx,
            includeGrain: false,
            infiniteBoard: false
        )
        UIGraphicsPopContext()
        guard let cgImage = ctx.makeImage() else { return "" }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: " ")
    }
}
