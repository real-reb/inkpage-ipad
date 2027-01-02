import Foundation
import PDFKit
import UIKit
import WidgetKit

/// Local-first library: each document is a folder containing the original
/// `document.pdf` plus a vector-ink sidecar `ink.json`. Nothing leaves the
/// device; export produces a flattened PDF or PNGs for sharing.
final class DocumentStore: ObservableObject {
    @Published var items: [LibraryItem] = []
    @Published var folders: [String] = []
    @Published var folderColors: [String: String] = [:]

    static let folderColorPalette: [(name: String, hex: String)] = [
        ("青绿", "#14B8A6"),
        ("蔚蓝", "#3B82F6"),
        ("靛蓝", "#6366F1"),
        ("紫罗兰", "#A855F7"),
        ("玫红", "#EC4899"),
        ("珊瑚红", "#EF4444"),
        ("琥珀橙", "#F97316"),
        ("暖黄", "#EAB308"),
        ("翠绿", "#22C55E"),
        ("暖棕", "#A16207"),
        ("石板灰", "#64748B")
    ]
    @Published var errorMessage: String?
    @Published var pendingExternalImport: ImportRequest?
    @Published var pendingOpenItemID: UUID?
    @Published var pendingOpenAutoRecord = false
    @Published var externalReloadNoteID: (id: UUID, targetPage: Int, token: UUID)?
    var onLocalMutation: (() -> Void)?
    private var isReloadingFromCloud = false

    private let fileManager = FileManager.default
    var localLibraryRootURL: URL { libraryURL }
    private var libraryURL: URL {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("InkPageLibrary", isDirectory: true)
    }
    private var indexURL: URL { libraryURL.appendingPathComponent("library.json") }

    init() {
        try? fileManager.createDirectory(at: libraryURL, withIntermediateDirectories: true)
        try? AuthorInfo.authorFileContents.write(
            to: libraryURL.appendingPathComponent("AUTHOR.txt"),
            atomically: true, encoding: .utf8)
        loadIndex()
        pruneHistory()
        loadFolders()
    }

    // MARK: Subject folders

    private var foldersURL: URL { libraryURL.appendingPathComponent("folders.json") }
    private var folderColorsURL: URL { libraryURL.appendingPathComponent("folderColors.json") }

    private func loadFolders() {
        if let data = try? Data(contentsOf: foldersURL),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            folders = decoded
        } else {
            folders = []
            saveFolders()
        }
        for item in items where !folders.contains(item.folder) {
            folders.append(item.folder)
        }
        loadFolderColors()
    }

    private func saveFolders() {
        if let data = try? JSONEncoder().encode(folders) {
            try? data.write(to: foldersURL, options: .atomic)
            if !isReloadingFromCloud { onLocalMutation?() }
        }
    }

    private func loadFolderColors() {
        if let data = try? Data(contentsOf: folderColorsURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            folderColors = decoded
        } else {
            folderColors = [:]
        }
    }

    private func saveFolderColors() {
        if let data = try? JSONEncoder().encode(folderColors) {
            try? data.write(to: folderColorsURL, options: .atomic)
            if !isReloadingFromCloud { onLocalMutation?() }
        }
    }

    func folderColorHex(for path: String) -> String? {
        folderColors[path]
    }

    func setFolderColor(_ hex: String?, for path: String) {
        if let hex, !hex.isEmpty {
            folderColors[path] = hex
        } else {
            folderColors.removeValue(forKey: path)
        }
        saveFolderColors()
    }

    private func remapFolderColors(from oldName: String, to newName: String) {
        var remapped: [String: String] = [:]
        var changed = false
        for (key, value) in folderColors {
            if key == oldName {
                remapped[newName] = value
                changed = true
            } else if key.hasPrefix(oldName + "/") {
                remapped[newName + String(key.dropFirst(oldName.count))] = value
                changed = true
            } else {
                remapped[key] = value
            }
        }
        if changed {
            folderColors = remapped
            saveFolderColors()
        }
    }

    func addFolder(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty, !folders.contains(trimmed) else { return }
        folders.append(trimmed)
        saveFolders()
    }

    func renameFolder(from oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty, trimmed != oldName else { return }
        folders = folders.map { folder in
            if folder == oldName { return trimmed }
            if folder.hasPrefix(oldName + "/") {
                return trimmed + String(folder.dropFirst(oldName.count))
            }
            return folder
        }
        for idx in items.indices {
            if items[idx].folder == oldName {
                items[idx].folder = trimmed
            } else if items[idx].folder.hasPrefix(oldName + "/") {
                items[idx].folder = trimmed + String(items[idx].folder.dropFirst(oldName.count))
            }
        }
        remapFolderColors(from: oldName, to: trimmed)
        Task { @MainActor in
            PrivacyLockService.shared.handleFolderRenamed(from: oldName, to: trimmed)
        }
        saveFolders()
        saveIndex()
    }

    func deleteFolder(_ name: String) {
        folders.removeAll { $0 == name || $0.hasPrefix(name + "/") }
        let removedColors = folderColors.keys.filter { $0 == name || $0.hasPrefix(name + "/") }
        if !removedColors.isEmpty {
            for key in removedColors { folderColors.removeValue(forKey: key) }
            saveFolderColors()
        }
        for index in items.indices
        where items[index].folder == name || items[index].folder.hasPrefix(name + "/") {
            items[index].folder = "未分类"
        }
        if !folders.contains("未分类") { folders.append("未分类") }
        saveFolders()
        saveIndex()
    }

    enum FolderPlacement { case before, inside, after }

    func folderDestination(_ source:String, target:String?, placement:FolderPlacement) -> String? {
        guard !source.isEmpty, source != "未分类",
              folders.contains(where:{ $0 == source || $0.hasPrefix(source+"/") }) else { return nil }
        var parent = ""
        if let target {
            guard target != source, !target.hasPrefix(source+"/"),
                  folders.contains(where:{ $0 == target || $0.hasPrefix(target+"/") }) else { return nil }
            parent = placement == .inside ? target : target.split(separator:"/").dropLast().joined(separator:"/")
        }
        let leaf = source.components(separatedBy:"/").last ?? source
        let next = parent.isEmpty ? leaf : parent+"/"+leaf
        guard next != "未分类", next == source || !folders.contains(where:{
            $0 == next || $0.hasPrefix(next+"/")
        }) else { return nil }
        return next
    }

    @discardableResult
    func placeFolder(_ source:String, target:String?, placement:FolderPlacement) -> String? {
        guard let next = folderDestination(source,target:target,placement:placement) else { return nil }
        func within(_ path:String,_ root:String) -> Bool { path == root || path.hasPrefix(root+"/") }
        // Keep each visible subtree contiguous even when children were created later.
        var children: [String:[String]] = [:]
        var seen = Set<String>()
        for path in folders {
            var prefix = ""
            for part in path.split(separator:"/") {
                let key = prefix.isEmpty ? String(part) : prefix + "/" + String(part)
                if seen.insert(key).inserted { children[prefix,default:[]].append(key) }
                prefix = key
            }
        }
        func flattened(_ parent:String) -> [String] {
            (children[parent] ?? []).flatMap { [$0] + flattened($0) }
        }
        let ordered = flattened("")
        let branch = ordered.filter { within($0,source) }.map { next + String($0.dropFirst(source.count)) }
        var remaining = ordered.filter { !within($0,source) }
        var insertion = remaining.count
        if let target {
            if placement == .before {
                insertion = remaining.firstIndex { within($0,target) } ?? remaining.count
            } else if let last = remaining.lastIndex(where:{ within($0,target) }) {
                insertion = last+1
            }
        }
        remaining.insert(contentsOf:branch,at:insertion)
        folders = remaining
        if next != source {
            var updated = items
            for i in updated.indices where within(updated[i].folder,source) {
                updated[i].folder = next + String(updated[i].folder.dropFirst(source.count))
            }
            items = updated
            remapFolderColors(from: source, to: next)
            saveIndex()
        }
        saveFolders()
        return next
    }

    @discardableResult
    func reparentFolder(_ source:String, into parent:String?) -> String? {
        placeFolder(source,target:parent,placement:.inside)
    }

    func reorderFolder(_ source:String, before target:String) {
        placeFolder(source,target:target,placement:.before)
    }

    func fileNotes(_ ids:Set<UUID>, in folder:String) {
        guard !ids.isEmpty, folders.contains(where:{ $0 == folder || $0.hasPrefix(folder+"/") }) else { return }
        var updated = items
        for i in updated.indices where ids.contains(updated[i].id) {
            updated[i].folder = folder
        }
        items = updated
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
    func mediaFolderURL(for item: LibraryItem) -> URL {
        folderURL(for: item).appendingPathComponent("Media", isDirectory: true)
    }
    func highResImageURL(for annotation: ImageAnnotation, in item: LibraryItem) -> URL? {
        guard let filename = annotation.sourceImageFilename, !filename.isEmpty else { return nil }
        let url = mediaFolderURL(for: item).appendingPathComponent(filename)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    /// Persists an uncropped high-resolution source image in the document's `Media/` folder
    /// so Image-to-Ink can vectorize dense A4 pages at up to 5000px without thumbnail compression loss.
    /// Uses lossless PNG when `<= 12 MiB`, otherwise near-lossless JPEG (0.96).
    func saveHighResImage(_ image: UIImage, for item: LibraryItem, id: UUID) -> String? {
        let dir = mediaFolderURL(for: item)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)

        let pixelW = image.size.width * image.scale
        let pixelH = image.size.height * image.scale
        let maxSide: CGFloat = 5000
        let scale = min(1.0, maxSide / max(pixelW, pixelH, 1))
        let targetImage: UIImage
        if scale < 1.0 || image.imageOrientation != .up {
            let size = CGSize(width: max(1, floor(pixelW * scale)), height: max(1, floor(pixelH * scale)))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = false
            targetImage = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
        } else {
            targetImage = image
        }

        let pixelCount = targetImage.size.width * targetImage.scale * targetImage.size.height * targetImage.scale
        let hasAlpha: Bool = {
            guard let info = targetImage.cgImage?.alphaInfo else { return false }
            switch info {
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                return true
            default:
                return false
            }
        }()
        // Skip multi-second lossless PNG compression on large opaque camera photos; preserve PNG for small or transparent assets.
        if pixelCount <= 2_000_000 || hasAlpha {
            let maxPNGBytes = 12 * 1024 * 1024
            if let pngData = targetImage.pngData(), pngData.count <= maxPNGBytes {
                let name = "\(id.uuidString).png"
                let dst = dir.appendingPathComponent(name)
                if (try? pngData.write(to: dst, options: .atomic)) != nil {
                    return name
                }
            }
        }
        if let jpgData = targetImage.jpegData(compressionQuality: 0.94) {
            let name = "\(id.uuidString).jpg"
            let dst = dir.appendingPathComponent(name)
            if (try? jpgData.write(to: dst, options: .atomic)) != nil {
                return name
            }
        }
        return nil
    }

    struct Revision: Identifiable, Equatable {
        let id: URL
        let date: Date
        var customName: String? = nil
    }
    private struct RevisionMeta: Codable {
        var name: String?
    }
    private static let revisionMetaFilename = "revision_meta.json"
    private var historyRoot:URL { libraryURL.appendingPathComponent("History",isDirectory:true) }
    private func historyFolder(_ item:LibraryItem) -> URL {
        historyRoot.appendingPathComponent(item.id.uuidString,isDirectory:true)
    }
    private func pruneHistory() {
        let cutoff = Date().addingTimeInterval(-30*86400).timeIntervalSince1970
        for folder in (try? fileManager.contentsOfDirectory(at:historyRoot,includingPropertiesForKeys:nil)) ?? [] {
            guard UUID(uuidString:folder.lastPathComponent) != nil else { continue }
            for url in (try? fileManager.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)) ?? [] {
                if let time = Double(url.lastPathComponent), time < cutoff { try? fileManager.removeItem(at:url) }
            }
        }
    }
    func revisions(_ item:LibraryItem) -> [Revision] {
        let cutoff = Date().addingTimeInterval(-30*86400)
        return ((try? fileManager.contentsOfDirectory(at:historyFolder(item),includingPropertiesForKeys:nil)) ?? []).compactMap { url -> Revision? in
            guard let time = Double(url.lastPathComponent), Date(timeIntervalSince1970:time) >= cutoff else { return nil }
            let metaURL = url.appendingPathComponent(Self.revisionMetaFilename)
            let customName: String? = {
                guard let data = try? Data(contentsOf: metaURL),
                      let meta = try? JSONDecoder().decode(RevisionMeta.self, from: data),
                      let trimmed = meta.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty else { return nil }
                return trimmed
            }()
            return Revision(id: url, date: Date(timeIntervalSince1970: time), customName: customName)
        }.sorted { $0.date > $1.date }
    }

    func renameRevision(_ revision: Revision, to newName: String) throws {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let metaURL = revision.id.appendingPathComponent(Self.revisionMetaFilename)
        if trimmed.isEmpty {
            if fileManager.fileExists(atPath: metaURL.path) {
                try fileManager.removeItem(at: metaURL)
            }
        } else {
            let data = try JSONEncoder().encode(RevisionMeta(name: trimmed))
            try data.write(to: metaURL, options: .atomic)
        }
    }
    private static let historyIOQueue = DispatchQueue(label: "com.lou.inkpage.historyIO", qos: .utility)
    private var lastHistorySnapshotAt: [UUID: Date] = [:]

    func recordOpening(_ item: LibraryItem, force: Bool = false) {
        let now = Date()
        if !force, let last = lastHistorySnapshotAt[item.id], now.timeIntervalSince(last) < 300 {
            return
        }
        lastHistorySnapshotAt[item.id] = now
        let srcFolder = folderURL(for: item)
        let parent = historyFolder(item)
        let rootHistory = historyRoot
        let itemCopy = item
        Self.historyIOQueue.async {
            let fm = FileManager.default
            // Prune revisions older than 30 days off the main thread.
            let cutoff = Date().addingTimeInterval(-30 * 86400)
            if let notes = try? fm.contentsOfDirectory(at: rootHistory, includingPropertiesForKeys: nil) {
                for note in notes {
                    for rev in (try? fm.contentsOfDirectory(at: note, includingPropertiesForKeys: nil)) ?? [] {
                        if let time = Double(rev.lastPathComponent), Date(timeIntervalSince1970: time) < cutoff {
                            try? fm.removeItem(at: rev)
                        }
                    }
                }
            }
            guard fm.fileExists(atPath: srcFolder.path) else { return }
            let temp = parent.appendingPathComponent(UUID().uuidString)
            let destination = parent.appendingPathComponent(String(Date().timeIntervalSince1970))
            do {
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                try fm.copyItem(at: srcFolder, to: temp)
                try JSONEncoder().encode(itemCopy).write(to: temp.appendingPathComponent("revision.json"), options: .atomic)
                try fm.moveItem(at: temp, to: destination)
            } catch {
                try? fm.removeItem(at: temp)
            }
        }
    }
    func recoverRevision(_ revision:Revision) throws -> String {
        guard revision.date >= Date().addingTimeInterval(-30*86400) else { throw CocoaError(.fileNoSuchFile) }
        var copy = try JSONDecoder().decode(LibraryItem.self,from:Data(contentsOf:revision.id.appendingPathComponent("revision.json")))
        copy.id = UUID()
        if let custom = revision.customName, !custom.isEmpty {
            copy.title += "（\(custom)）"
        } else {
            copy.title += L10nFormat("（恢复 %@）", revision.date.formatted(date:.numeric,time:.standard))
        }
        copy.createdAt = Date()
        copy.modifiedAt = Date()
        if !folders.contains(copy.folder) { copy.folder = "未分类" }
        let target = folderURL(for:copy)
        do {
            try fileManager.copyItem(at:revision.id,to:target)
            try? fileManager.removeItem(at:target.appendingPathComponent("revision.json"))
            try? fileManager.removeItem(at:target.appendingPathComponent(Self.revisionMetaFilename))
            try JSONEncoder().encode([copy]+items+recentlyDeleted).write(to:indexURL,options:.atomic)
            items.insert(copy,at:0)
            return copy.title
        } catch {
            try? fileManager.removeItem(at:target)
            throw error
        }
    }

    /// Directly restores `revision` into `item` (automatically backing up the current state to Version History first).
    func restoreRevisionInPlace(_ revision: Revision, for item: LibraryItem) throws {
        guard revision.date >= Date().addingTimeInterval(-30 * 86400) else { throw CocoaError(.fileNoSuchFile) }
        // Snapshot current state into history first so restoring is 100% reversible
        recordOpening(item, force: true)
        let currentFolder = folderURL(for: item)
        let staging = libraryURL.appendingPathComponent("RestoreStaging-" + UUID().uuidString, isDirectory: true)
        do {
            try fileManager.copyItem(at: revision.id, to: staging)
            try? fileManager.removeItem(at: staging.appendingPathComponent("revision.json"))
            try? fileManager.removeItem(at: staging.appendingPathComponent(Self.revisionMetaFilename))
            var restoredMeta = (try? JSONDecoder().decode(
                LibraryItem.self,
                from: Data(contentsOf: revision.id.appendingPathComponent("revision.json"))
            )) ?? item
            restoredMeta.id = item.id
            restoredMeta.title = item.title
            restoredMeta.folder = folders.contains(item.folder) ? item.folder : "未分类"
            restoredMeta.modifiedAt = Date()
            if fileManager.fileExists(atPath: currentFolder.path) {
                try fileManager.removeItem(at: currentFolder)
            }
            try fileManager.moveItem(at: staging, to: currentFolder)
            upsert(restoredMeta)
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
    }

    // MARK: Index

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([LibraryItem].self, from: data) else {
            items = []
            return
        }
        recentlyDeleted = decoded.filter { $0.deletedAt != nil }.sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
        items = decoded.filter { $0.deletedAt == nil }.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    func reloadLibraryFromDiskSilently() {
        isReloadingFromCloud = true
        defer { isReloadingFromCloud = false }
        loadIndex()
        loadFolders()
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(items + recentlyDeleted) {
            try? data.write(to: indexURL, options: .atomic)
            if !isReloadingFromCloud { onLocalMutation?() }
        }
    }

    func registerImportedItem(_ item: LibraryItem) {
        upsert(item)
    }

    private func upsert(_ item: LibraryItem) {
        guard !recentlyDeleted.contains(where:{ $0.id == item.id }) else { return }
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
        } else {
            items.insert(item, at: 0)
        }
        items.sort { $0.modifiedAt > $1.modifiedAt }
        saveIndex()
        syncWidgetSnapshot()
    }

    // MARK: Create / import / delete

    @discardableResult
    func importPDF(from url: URL, folder: String = "未分类") -> LibraryItem? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let document = PDFDocument(url: url), document.pageCount > 0 else {
            errorMessage = L10n("无法打开这个 PDF 文件。")
            return nil
        }
        var item = LibraryItem(
            title: url.deletingPathExtension().lastPathComponent,
            pageCount: document.pageCount,
            isNotebook: false,
            isWhiteboard: false,
            folder: folder
        )
        do {
            try fileManager.createDirectory(at: folderURL(for: item), withIntermediateDirectories: true)
            let destination = pdfURL(for: item)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.copyItem(at: url, to: destination)
            var ink = DocumentInkData()
            ink.outline = Self.extractOutline(from: document)
            try saveInk(ink, for: item)
        } catch {
            errorMessage = L10nFormat("导入失败：%@", error.localizedDescription)
            return nil
        }
        item.modifiedAt = Date()
        upsert(item)
        return item
    }

    /// Import already-converted PDF data (Markdown / Office) as a new note.
    @discardableResult
    func importConvertedPDF(data: Data, title: String, folder: String = "未分类") -> LibraryItem? {
        guard let document = PDFDocument(data: data), document.pageCount > 0 else {
            errorMessage = L10n("转换后的 PDF 无法打开。")
            return nil
        }
        var item = LibraryItem(title: title, pageCount: document.pageCount,
                               isNotebook: false, isWhiteboard: false, folder: folder)
        do {
            try fileManager.createDirectory(at: folderURL(for: item), withIntermediateDirectories: true)
            try data.write(to: pdfURL(for: item), options: .atomic)
            var ink = DocumentInkData()
            ink.outline = Self.extractOutline(from: document)
            try saveInk(ink, for: item)
        } catch {
            errorMessage = L10nFormat("导入失败：%@", error.localizedDescription)
            return nil
        }
        item.modifiedAt = Date()
        upsert(item)
        return item
    }

    /// Import Markdown verbatim: original text (incl. LaTeX source) kept as
    /// editable text boxes over blank A4 pages, ~46 lines per page.
    @discardableResult
    func importRawMarkdown(text: String, title: String, folder: String = "未分类") -> LibraryItem? {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        // Paginate by estimated visual (wrapped) lines: CJK counts double,
        // ~64 units fit the 511pt text width at 13pt; 46 visual lines/page.
        func units(_ s: String) -> Int {
            s.reduce(0) { $0 + ($1.unicodeScalars.first.map { $0.value > 0x2E7F } == true ? 2 : 1) }
        }
        var pages: [[String]] = [[]]
        var used = 0
        for line in lines {
            var rest = line
            while true {
                let visual = max(1, (units(rest) + 63) / 64)
                if used + visual <= 46 {
                    pages[pages.count - 1].append(rest)
                    used += visual
                    break
                }
                if used == 0 {
                    // Single over-long line: split off one page worth.
                    var head = "", count = 0
                    for ch in rest {
                        let w = units(String(ch))
                        if count + w > 64 * 46 { break }
                        head.append(ch); count += w
                    }
                    pages[pages.count - 1].append(head)
                    rest = String(rest.dropFirst(head.count))
                    pages.append([]); used = 0
                } else {
                    pages.append([]); used = 0
                }
            }
        }
        let pageCount = pages.count
        let pageSize = CGSize(width: 595, height: 842)
        var ink = DocumentInkData()
        for page in 0..<pageCount {
            ink.textPages["\(page)"] = [TextAnnotation(
                text: pages[page].joined(separator: "\n"),
                x: 42, y: 42, width: 511, fontSize: 13)]
        }
        var item = LibraryItem(title: title, pageCount: pageCount,
                               isNotebook: true, isWhiteboard: false, folder: folder)
        do {
            try fileManager.createDirectory(at: folderURL(for: item), withIntermediateDirectories: true)
            try Self.blankPDFData(pageSize: pageSize, pages: pageCount)
                .write(to: pdfURL(for: item), options: .atomic)
            try saveInk(ink, for: item)
        } catch {
            errorMessage = L10nFormat("导入失败：%@", error.localizedDescription)
            return nil
        }
        item.modifiedAt = Date()
        upsert(item)
        return item
    }

    /// Copies incoming security-scoped or external URLs into a short-lived staging folder
    /// so user interaction inside the Import Sheet never loses file access permissions.
    static func stageIncomingURLs(_ urls: [URL]) -> [URL] {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("InkPageImportStaging/\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        var staged: [URL] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let dest = stagingDir.appendingPathComponent(url.lastPathComponent)
            let uniqueDest: URL
            if fm.fileExists(atPath: dest.path) {
                let base = url.deletingPathExtension().lastPathComponent
                let ext = url.pathExtension
                uniqueDest = stagingDir.appendingPathComponent("\(base)-\(UUID().uuidString.prefix(4)).\(ext)")
            } else {
                uniqueDest = dest
            }
            if (try? fm.copyItem(at: url, to: uniqueDest)) != nil {
                staged.append(uniqueDest)
            } else if fm.isReadableFile(atPath: url.path) {
                staged.append(url)
            }
        }
        return staged
    }

    /// Expands one or more pages inside an existing PDFDocument by custom per-page `UIEdgeInsets` (in PDF points),
    /// preserving vector PDF content, link annotations, and outline entries while optionally rendering the page's
    /// paper template/background across the expanded margin region.
    static func expandPDFPages(
        in source: PDFDocument,
        insetsByPage: [Int: UIEdgeInsets],
        paperStyleByPage: [Int: PaperStyle],
        fillMarginsWithPaperStyle: Bool
    ) -> PDFDocument? {
        let count = source.pageCount
        guard count > 0, !insetsByPage.isEmpty else { return nil }
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else { return nil }
        var fallbackBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let pdfCtx = CGContext(consumer: consumer, mediaBox: &fallbackBox, nil) else { return nil }

        for pageIdx in 0..<count {
            guard let page = source.page(at: pageIdx), let cgPage = page.pageRef else { continue }
            let crop = page.bounds(for: .cropBox)
            let ins = insetsByPage[pageIdx] ?? .zero
            let hasExpand = ins.left > 0.5 || ins.right > 0.5 || ins.top > 0.5 || ins.bottom > 0.5
            let newW = max(64, crop.width + ins.left + ins.right)
            let newH = max(64, crop.height + ins.top + ins.bottom)
            var box = CGRect(x: 0, y: 0, width: newW, height: newH)
            pdfCtx.beginPage(mediaBox: &box)
            let style = paperStyleByPage[pageIdx] ?? PaperStyle()
            if hasExpand && fillMarginsWithPaperStyle && !style.isDefaultWhiteBackground {
                pdfCtx.setFillColor(UIColor(hex: style.backgroundHex).cgColor)
            } else {
                pdfCtx.setFillColor(UIColor.white.cgColor)
            }
            pdfCtx.fill(box)

            if hasExpand && fillMarginsWithPaperStyle && style.template != .none {
                pdfCtx.saveGState()
                pdfCtx.translateBy(x: 0, y: newH)
                pdfCtx.scaleBy(x: 1, y: -1)
                StrokeRenderer.drawTemplate(
                    style,
                    in: CGRect(x: 0, y: 0, width: newW, height: newH),
                    context: pdfCtx
                )
                pdfCtx.restoreGState()
            }

            let contentRect = CGRect(x: ins.left, y: ins.bottom, width: crop.width, height: crop.height)
            pdfCtx.saveGState()
            pdfCtx.clip(to: contentRect)
            pdfCtx.concatenate(cgPage.getDrawingTransform(.cropBox, rect: contentRect, rotate: 0, preserveAspectRatio: true))
            pdfCtx.drawPDFPage(cgPage)
            pdfCtx.restoreGState()
            pdfCtx.endPage()
        }
        pdfCtx.closePDF()
        guard let outDoc = PDFDocument(data: data as Data), outDoc.pageCount == count else { return nil }

        // Preserve hyperlinks & PDF outline with per-page coordinate offsets
        for pageIdx in 0..<count {
            guard let srcPage = source.page(at: pageIdx),
                  let dstPage = outDoc.page(at: pageIdx) else { continue }
            let srcCrop = srcPage.bounds(for: .cropBox)
            let srcIns = insetsByPage[pageIdx] ?? .zero
            for ann in srcPage.annotations {
                guard let sub = ann.type, sub == "Link" || sub == "/Link" else { continue }
                let shiftedBounds = CGRect(
                    x: ann.bounds.minX - srcCrop.minX + srcIns.left,
                    y: ann.bounds.minY - srcCrop.minY + srcIns.bottom,
                    width: ann.bounds.width,
                    height: ann.bounds.height
                )
                let copy = PDFAnnotation(bounds: shiftedBounds, forType: .link, withProperties: nil)
                if let urlAction = ann.action as? PDFActionURL, let u = urlAction.url {
                    copy.action = PDFActionURL(url: u)
                } else if let url = ann.url {
                    copy.url = url
                } else if let dest = (ann.action as? PDFActionGoTo)?.destination ?? ann.destination,
                          let origDestPage = dest.page {
                    let targetIdx = source.index(for: origDestPage)
                    if targetIdx != NSNotFound, let targetDstPage = outDoc.page(at: targetIdx) {
                        let dstCrop = origDestPage.bounds(for: .cropBox)
                        let dstIns = insetsByPage[targetIdx] ?? .zero
                        let pt = CGPoint(
                            x: dest.point.x - dstCrop.minX + dstIns.left,
                            y: dest.point.y - dstCrop.minY + dstIns.bottom
                        )
                        let newDest = PDFDestination(page: targetDstPage, at: pt)
                        newDest.zoom = dest.zoom
                        copy.destination = newDest
                        copy.action = PDFActionGoTo(destination: newDest)
                    }
                }
                dstPage.addAnnotation(copy)
            }
        }
        return outDoc
    }

    static func buildPreparedPDFDocument(
        from url: URL,
        selectedPages: [Int]?,
        margin: ImportMarginPreset,
        defaultTemplate: PageTemplate
    ) -> PDFDocument? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let source = PDFDocument(url: url), source.pageCount > 0 else { return nil }
        let indices: [Int]
        if let selectedPages {
            indices = selectedPages.filter { (0..<source.pageCount).contains($0) }
        } else {
            indices = Array(0..<source.pageCount)
        }
        guard !indices.isEmpty else { return nil }

        if margin == .none && indices.count == source.pageCount && selectedPages == nil {
            return source
        }
        if margin == .none {
            let out = PDFDocument()
            for (i, pageIdx) in indices.enumerated() {
                if let page = source.page(at: pageIdx), let copy = page.copy() as? PDFPage {
                    out.insert(copy, at: i)
                }
            }
            guard out.pageCount > 0 else { return nil }
            Self.preserveLinkAnnotations(from: source, into: out, indices: indices, marginInsets: nil)
            Self.rebuildPDFOutline(from: source, into: out, indices: indices, marginInsets: nil)
            return out
        }

        // Apply layout margin (with optional subtle template lines in margin space) while keeping vector PDF quality!
        let ins = margin.insets
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else { return nil }
        var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let pdfCtx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { return nil }
        for pageIdx in indices {
            guard let page = source.page(at: pageIdx), let cgPage = page.pageRef else { continue }
            let crop = page.bounds(for: .cropBox)
            let newW = max(64, crop.width + ins.left + ins.right)
            let newH = max(64, crop.height + ins.top + ins.bottom)
            var box = CGRect(x: 0, y: 0, width: newW, height: newH)
            pdfCtx.beginPage(mediaBox: &box)
            pdfCtx.setFillColor(UIColor.white.cgColor)
            pdfCtx.fill(box)
            if defaultTemplate != .none {
                pdfCtx.saveGState()
                pdfCtx.translateBy(x: 0, y: newH)
                pdfCtx.scaleBy(x: 1, y: -1)
                StrokeRenderer.drawTemplate(defaultTemplate, in: CGRect(x: 0, y: 0, width: newW, height: newH), context: pdfCtx)
                pdfCtx.restoreGState()
            }
            let contentRect = CGRect(x: ins.left, y: ins.bottom, width: crop.width, height: crop.height)
            pdfCtx.saveGState()
            pdfCtx.setFillColor(UIColor.white.cgColor)
            pdfCtx.fill(contentRect)
            pdfCtx.clip(to: contentRect)
            pdfCtx.concatenate(cgPage.getDrawingTransform(.cropBox, rect: contentRect, rotate: 0, preserveAspectRatio: true))
            pdfCtx.drawPDFPage(cgPage)
            pdfCtx.restoreGState()
            pdfCtx.endPage()
        }
        pdfCtx.closePDF()
        guard let outDoc = PDFDocument(data: data as Data) else { return nil }
        Self.preserveLinkAnnotations(from: source, into: outDoc, indices: indices, marginInsets: ins)
        Self.rebuildPDFOutline(from: source, into: outDoc, indices: indices, marginInsets: ins)
        return outDoc
    }

    /// Recursively extracts native PDF TOC/outline entries into InkPage's hierarchical `OutlineItem` list.
    static func extractOutline(
        from document: PDFDocument,
        pageMapping: [Int: Int]? = nil,
        pageOffset: Int = 0
    ) -> [OutlineItem] {
        guard let root = document.outlineRoot else { return [] }
        var items: [OutlineItem] = []
        var visited = Set<ObjectIdentifier>()
        func walk(_ node: PDFOutline, level: Int) {
            guard level <= 16, items.count < 2000 else { return }
            guard visited.insert(ObjectIdentifier(node)).inserted else { return }
            let count = node.numberOfChildren
            guard count > 0 else { return }
            for idx in 0..<count {
                guard items.count < 2000, let child = node.child(at: idx) else { continue }
                let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let destPage = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page
                if !label.isEmpty, let destPage {
                    let srcIdx = document.index(for: destPage)
                    if srcIdx != NSNotFound, srcIdx >= 0 {
                        let mapped = pageMapping?[srcIdx] ?? (pageMapping == nil ? srcIdx : nil)
                        if let mapped {
                            items.append(OutlineItem(page: mapped + pageOffset, title: label, level: min(level, 5)))
                        }
                    }
                }
                walk(child, level: level + 1)
            }
        }
        walk(root, level: 0)
        return items
    }

    /// Preserves internal (`PDFActionGoTo` / `destination`) and external (`PDFActionURL` / `url`) hyperlink
    /// annotations when subsetting pages or adding layout margins to an imported PDF.
    private static func preserveLinkAnnotations(
        from source: PDFDocument,
        into target: PDFDocument,
        indices: [Int],
        marginInsets: UIEdgeInsets?
    ) {
        var oldToNew: [Int: Int] = [:]
        for (newIdx, oldIdx) in indices.enumerated() {
            if oldToNew[oldIdx] == nil { oldToNew[oldIdx] = newIdx }
        }

        func mapPoint(_ pt: CGPoint, oldPageIdx: Int) -> CGPoint {
            guard let ins = marginInsets, let srcPage = source.page(at: oldPageIdx) else { return pt }
            let crop = srcPage.bounds(for: .cropBox)
            return CGPoint(x: pt.x - crop.minX + ins.left, y: pt.y - crop.minY + ins.bottom)
        }

        for (newIdx, oldIdx) in indices.enumerated() {
            guard let srcPage = source.page(at: oldIdx),
                  let dstPage = target.page(at: newIdx) else { continue }

            if marginInsets == nil {
                // Pages were copied directly: remap internal link destinations from source pages -> target pages.
                for ann in dstPage.annotations {
                    let goToDest = (ann.action as? PDFActionGoTo)?.destination ?? ann.destination
                    if let dest = goToDest, let origDestPage = dest.page {
                        let targetOldIdx = source.index(for: origDestPage)
                        if targetOldIdx != NSNotFound,
                           let targetNewIdx = oldToNew[targetOldIdx],
                           let newTargetPage = target.page(at: targetNewIdx) {
                            let newDest = PDFDestination(page: newTargetPage, at: dest.point)
                            newDest.zoom = dest.zoom
                            ann.destination = newDest
                            ann.action = PDFActionGoTo(destination: newDest)
                        }
                    }
                }
            } else {
                // Pages were redrawn with CGContext (stripping annotations): clone & translate every link annotation.
                let ins = marginInsets!
                let srcCrop = srcPage.bounds(for: .cropBox)
                for ann in srcPage.annotations {
                    let isLink = (ann.type == "Link")
                        || (ann.action is PDFActionGoTo)
                        || (ann.action is PDFActionURL)
                        || (ann.destination != nil)
                        || (ann.url != nil)
                    guard isLink else { continue }

                    let mappedBounds = ann.bounds.offsetBy(dx: ins.left - srcCrop.minX, dy: ins.bottom - srcCrop.minY)
                    let newAnn = PDFAnnotation(bounds: mappedBounds, forType: .link, withProperties: nil)
                    newAnn.color = .clear
                    let border = PDFBorder()
                    border.lineWidth = 0
                    newAnn.border = border

                    if let dest = (ann.action as? PDFActionGoTo)?.destination ?? ann.destination,
                       let origDestPage = dest.page {
                        let targetOldIdx = source.index(for: origDestPage)
                        if targetOldIdx != NSNotFound,
                           let targetNewIdx = oldToNew[targetOldIdx],
                           let newTargetPage = target.page(at: targetNewIdx) {
                            let mappedPt = mapPoint(dest.point, oldPageIdx: targetOldIdx)
                            let newDest = PDFDestination(page: newTargetPage, at: mappedPt)
                            newDest.zoom = dest.zoom
                            newAnn.destination = newDest
                            newAnn.action = PDFActionGoTo(destination: newDest)
                            dstPage.addAnnotation(newAnn)
                        }
                    } else if let url = (ann.action as? PDFActionURL)?.url ?? ann.url {
                        newAnn.url = url
                        newAnn.action = PDFActionURL(url: url)
                        dstPage.addAnnotation(newAnn)
                    }
                }
            }
        }
    }

    /// Rebuilds the native `PDFOutline` tree onto a subsetted or margin-padded PDF so outlines survive on disk.
    private static func rebuildPDFOutline(
        from source: PDFDocument,
        into target: PDFDocument,
        indices: [Int],
        marginInsets: UIEdgeInsets?
    ) {
        guard let srcRoot = source.outlineRoot, srcRoot.numberOfChildren > 0 else { return }
        var oldToNew: [Int: Int] = [:]
        for (newIdx, oldIdx) in indices.enumerated() {
            if oldToNew[oldIdx] == nil { oldToNew[oldIdx] = newIdx }
        }
        let dstRoot = PDFOutline()
        var visited = Set<ObjectIdentifier>()
        func cloneChildren(from srcNode: PDFOutline, into dstNode: PDFOutline, depth: Int = 0) {
            guard depth <= 16, visited.insert(ObjectIdentifier(srcNode)).inserted else { return }
            let count = srcNode.numberOfChildren
            guard count > 0 else { return }
            for i in 0..<count {
                guard let child = srcNode.child(at: i) else { continue }
                let newChild = PDFOutline()
                newChild.label = child.label
                if let dest = child.destination ?? (child.action as? PDFActionGoTo)?.destination,
                   let origPage = dest.page {
                    let oldIdx = source.index(for: origPage)
                    if oldIdx != NSNotFound,
                       let newIdx = oldToNew[oldIdx],
                       let newPage = target.page(at: newIdx) {
                        var pt = dest.point
                        if let ins = marginInsets {
                            let crop = origPage.bounds(for: .cropBox)
                            pt = CGPoint(x: pt.x - crop.minX + ins.left, y: pt.y - crop.minY + ins.bottom)
                        }
                        let newDest = PDFDestination(page: newPage, at: pt)
                        newDest.zoom = dest.zoom
                        newChild.destination = newDest
                    }
                }
                cloneChildren(from: child, into: newChild, depth: depth + 1)
                if newChild.destination != nil || newChild.numberOfChildren > 0 {
                    dstNode.insertChild(newChild, at: dstNode.numberOfChildren)
                }
            }
        }
        cloneChildren(from: srcRoot, into: dstRoot)
        if dstRoot.numberOfChildren > 0 {
            target.outlineRoot = dstRoot
        }
    }

    @discardableResult
    func importPreparedPDF(
        url: URL,
        title: String,
        folder: String = "未分类",
        selectedPages: [Int]? = nil,
        margin: ImportMarginPreset = .none,
        defaultTemplate: PageTemplate = .none
    ) -> LibraryItem? {
        guard let document = Self.buildPreparedPDFDocument(
            from: url,
            selectedPages: selectedPages,
            margin: margin,
            defaultTemplate: defaultTemplate
        ), document.pageCount > 0 else {
            DispatchQueue.main.async { self.errorMessage = L10n("无法打开或解析这个 PDF 文件。") }
            return nil
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var item = LibraryItem(
            title: cleanTitle.isEmpty ? url.deletingPathExtension().lastPathComponent : cleanTitle,
            pageCount: document.pageCount,
            isNotebook: false,
            isWhiteboard: false,
            folder: folder.isEmpty ? "未分类" : folder
        )
        do {
            try fileManager.createDirectory(at: folderURL(for: item), withIntermediateDirectories: true)
            let destination = pdfURL(for: item)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            if margin == .none && selectedPages == nil {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try fileManager.copyItem(at: url, to: destination)
            } else if let rep = document.dataRepresentation() {
                try rep.write(to: destination, options: .atomic)
            } else {
                return nil
            }
            var ink = DocumentInkData()
            ink.outline = Self.extractOutline(from: document)
            try saveInk(ink, for: item)
        } catch {
            DispatchQueue.main.async { self.errorMessage = L10nFormat("导入失败：%@", error.localizedDescription) }
            return nil
        }
        item.modifiedAt = Date()
        if Thread.isMainThread {
            upsert(item)
        } else {
            DispatchQueue.main.sync { self.upsert(item) }
        }
        return item
    }

    /// Appends or prepends prepared PDF pages into an existing non-whiteboard note, shifting ink/bookmarks if prepended.
    /// Returns the number of inserted pages (0 on failure).
    @discardableResult
    func appendPreparedPDF(
        url: URL,
        to target: LibraryItem,
        selectedPages: [Int]? = nil,
        margin: ImportMarginPreset = .none,
        defaultTemplate: PageTemplate = .none,
        position: ImportInsertPosition = .end
    ) -> Int {
        guard !target.isWhiteboard,
              let destDoc = loadDocument(for: target),
              let srcDoc = Self.buildPreparedPDFDocument(
                  from: url,
                  selectedPages: selectedPages,
                  margin: margin,
                  defaultTemplate: defaultTemplate
              ),
              srcDoc.pageCount > 0 else { return 0 }

        let insertCount = srcDoc.pageCount
        let insertIndex = position == .beginning ? 0 : destDoc.pageCount
        for offset in 0..<insertCount {
            if let page = srcDoc.page(at: offset), let copy = page.copy() as? PDFPage {
                destDoc.insert(copy, at: insertIndex + offset)
            }
        }
        // Remap internal link annotations on the newly inserted pages so same-file hyperlinks stay intact.
        for offset in 0..<insertCount {
            guard let insertedPage = destDoc.page(at: insertIndex + offset) else { continue }
            for ann in insertedPage.annotations {
                let goToDest = (ann.action as? PDFActionGoTo)?.destination ?? ann.destination
                if let dest = goToDest, let origPage = dest.page {
                    let srcTargetIdx = srcDoc.index(for: origPage)
                    if srcTargetIdx != NSNotFound,
                       let newTargetPage = destDoc.page(at: insertIndex + srcTargetIdx) {
                        let newDest = PDFDestination(page: newTargetPage, at: dest.point)
                        newDest.zoom = dest.zoom
                        ann.destination = newDest
                        ann.action = PDFActionGoTo(destination: newDest)
                    }
                }
            }
        }
        guard write(destDoc, for: target) else { return 0 }

        let appendedOutline = Self.extractOutline(from: srcDoc, pageOffset: insertIndex)
        if position == .beginning || !appendedOutline.isEmpty {
            var ink = loadInk(for: target)
            if position == .beginning {
                for _ in 0..<insertCount {
                    ink.insertPage(at: 0)
                }
            }
            if !appendedOutline.isEmpty {
                ink.outline.append(contentsOf: appendedOutline)
                ink.outline.sort { $0.page < $1.page }
            }
            try? saveInk(ink, for: target)
        }

        let newCount = destDoc.pageCount
        let updateBlock = {
            if var updated = self.items.first(where: { $0.id == target.id }) {
                updated.pageCount = newCount
                updated.modifiedAt = Date()
                self.upsert(updated)
            }
        }
        if Thread.isMainThread { updateBlock() } else { DispatchQueue.main.sync(execute: updateBlock) }
        return insertCount
    }

    /// Computes a normalized PDF page size in points that strictly matches the image's exact aspect ratio
    /// (so imported images never get letterboxed onto fixed A4 portrait pages).
    static func pdfPageSize(matching image: UIImage) -> CGSize {
        let iw = max(1.0, image.size.width)
        let ih = max(1.0, image.size.height)
        let aspect = iw / ih
        let referenceShortSide: CGFloat = 595.0
        let maxEdge: CGFloat = 3600.0
        if iw <= ih {
            var w = referenceShortSide
            var h = w / aspect
            if h > maxEdge {
                h = maxEdge
                w = max(120.0, h * aspect)
            }
            return CGSize(width: max(120.0, w.rounded()), height: max(120.0, h.rounded()))
        } else {
            var h = referenceShortSide
            var w = h * aspect
            if w > maxEdge {
                w = maxEdge
                h = max(120.0, w / aspect)
            }
            return CGSize(width: max(120.0, w.rounded()), height: max(120.0, h.rounded()))
        }
    }

    /// Renders one or more UIImages into a PDF where each page's dimensions match its image's exact aspect ratio.
    static func makeImageAspectPDFData(from images: [UIImage], title: String = "Markable 图片") -> Data {
        guard let first = images.first else { return Data() }
        let firstSize = pdfPageSize(matching: first)
        let renderer = UIGraphicsPDFRenderer(
            bounds: CGRect(origin: .zero, size: firstSize),
            format: AuthorInfo.pdfFormat(title: title)
        )
        return renderer.pdfData { context in
            for image in images {
                let pageSize = pdfPageSize(matching: image)
                let pageRect = CGRect(origin: .zero, size: pageSize)
                context.beginPage(withBounds: pageRect, pageInfo: [:])
                UIColor.white.setFill()
                context.fill(pageRect)
                image.draw(in: pageRect)
            }
        }
    }

    @discardableResult
    func importScannedImages(_ images: [UIImage],
                             titlePrefix: String = L10n("扫描"),
                             folder: String = "未分类") -> LibraryItem? {
        guard !images.isEmpty else { return nil }
        let data = Self.makeImageAspectPDFData(from: images, title: "Markable \(titlePrefix)")
        let formatter = DateFormatter()
        formatter.locale = AppLanguageManager.shared.resolvedLocale
        formatter.setLocalizedDateFormatFromTemplate("MMMd HH:mm")
        var item = LibraryItem(
            title: "\(L10n(titlePrefix)) \(formatter.string(from: Date()))",
            pageCount: images.count, isNotebook: false, isWhiteboard: false,
            folder: folder)
        do {
            try fileManager.createDirectory(
                at: folderURL(for: item), withIntermediateDirectories: true)
            try data.write(to: pdfURL(for: item), options: .atomic)
            try saveInk(DocumentInkData(), for: item)
            item.modifiedAt = Date()
            upsert(item)
            return item
        } catch {
            errorMessage = L10nFormat("保存图片笔记失败：%@", error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    func createWhiteboard(template: PageTemplate = .dotted,
                          folder: String = "未分类") -> LibraryItem? {
        let pageSize = CGSize(width: 800, height: 600)
        let data = Self.blankPDFData(pageSize: pageSize, pages: 1)
        var item = LibraryItem(
            title: EditorDefaults.title(board:true),
            pageCount: 1,
            isNotebook: true,
            isWhiteboard: true,
            folder: folder
        )
        do {
            try fileManager.createDirectory(at: folderURL(for: item), withIntermediateDirectories: true)
            try data.write(to: pdfURL(for: item), options: .atomic)
            var style = CustomTemplateStore.defaultPaperStyle(board: true)
            if style.template != template { style.template = template; style.customTemplateID = nil }
            try saveInk(DocumentInkData(template: style.template, paperStyle: style), for: item)
        } catch {
            errorMessage = L10nFormat("新建白板失败：%@", error.localizedDescription)
            return nil
        }
        item.modifiedAt = Date()
        upsert(item)
        return item
    }

    @discardableResult
    func createNotebook(template: PageTemplate, folder: String = "未分类", paper: PaperStyle? = nil, isQuickCreated: Bool = false) -> LibraryItem? {
        var style = paper ?? CustomTemplateStore.defaultPaperStyle(board: false)
        if style.template != template { style.template = template; style.customTemplateID = nil }
        let count = style.cover == true ? 2 : 1
        let data = Self.blankPDFData(pageSize: style.pageDimensions, pages: count)
        var item = LibraryItem(
            title: EditorDefaults.title(board:false),
            pageCount: count,
            isNotebook: true,
            isWhiteboard: false,
            isQuickCreated: isQuickCreated ? true : nil,
            folder: folder
        )
        do {
            try fileManager.createDirectory(at: folderURL(for: item), withIntermediateDirectories: true)
            try data.write(to: pdfURL(for: item), options: .atomic)
            var ink = DocumentInkData(template: style.template, paperStyle: style)
            if count == 2 {
                let cStyle = style.coverStyle ?? .bright
                let cHex = style.coverColorHex ?? cStyle.defaultColorHex
                ink.pagePaperStyles["0"] = PaperStyle(
                    template: .none,
                    backgroundHex: cHex,
                    sheetSize: style.sheetSize,
                    landscape: style.landscape,
                    coverStyle: cStyle,
                    coverColorHex: cHex
                )
            }
            try saveInk(ink, for: item)
        } catch {
            errorMessage = L10nFormat("新建笔记失败：%@", error.localizedDescription)
            return nil
        }
        item.modifiedAt = Date()
        upsert(item)
        return item
    }

    @discardableResult
    func convertEmptyNoteToWhiteboard(_ item: LibraryItem) -> LibraryItem? {
        var updated = item
        updated.isWhiteboard = true
        updated.isNotebook = false
        updated.isQuickCreated = nil
        updated.pageCount = 1
        updated.title = EditorDefaults.title(board: true)
        updated.modifiedAt = Date()
        let style = CustomTemplateStore.defaultPaperStyle(board: true)
        let ink = DocumentInkData(template: style.template, paperStyle: style)
        do {
            try fileManager.createDirectory(at: folderURL(for: updated), withIntermediateDirectories: true)
            let oldPDF = pdfURL(for: updated)
            if fileManager.fileExists(atPath: oldPDF.path) {
                try? fileManager.removeItem(at: oldPDF)
            }
            try saveInk(ink, for: updated)
        } catch {
            errorMessage = L10nFormat("切换白板失败：%@", error.localizedDescription)
            return nil
        }
        upsert(updated)
        return updated
    }

    @Published private(set) var recentlyDeleted: [LibraryItem] = []

    private func updateDeletionIndex(_ active:[LibraryItem], _ removed:[LibraryItem]) {
        do {
            try JSONEncoder().encode(active + removed).write(to:indexURL,options:.atomic)
            items = active
            recentlyDeleted = removed
        } catch { errorMessage = L10nFormat("无法保存笔记列表：%@", error.localizedDescription) }
        syncWidgetSnapshot()
    }

    func syncWidgetSnapshot() {
        let snapshot = items.prefix(12).map {
            WidgetNoteEntry(
                id: $0.id,
                title: $0.title,
                folder: $0.folder,
                pageCount: $0.pageCount,
                isWhiteboard: $0.isWhiteboard,
                modifiedAt: $0.modifiedAt
            )
        }
        WidgetSharedStore.save(snapshot)
        WidgetCenter.shared.reloadAllTimelines()
    }

    func delete(_ item: LibraryItem) {
        guard var copy = items.first(where:{ $0.id == item.id }) else { return }
        copy.deletedAt = Date()
        updateDeletionIndex(items.filter { $0.id != item.id },[copy] + recentlyDeleted)
    }

    func delete(_ targets: [LibraryItem]) {
        guard !targets.isEmpty else { return }
        let targetIDs = Set(targets.map(\.id))
        let now = Date()
        var removed: [LibraryItem] = []
        var kept: [LibraryItem] = []
        kept.reserveCapacity(items.count)
        for var entry in items {
            if targetIDs.contains(entry.id) {
                entry.deletedAt = now
                removed.append(entry)
            } else {
                kept.append(entry)
            }
        }
        guard !removed.isEmpty else { return }
        updateDeletionIndex(kept, removed + recentlyDeleted)
    }

    func purgeDeleted(_ item:LibraryItem) {
        guard let removed = recentlyDeleted.first(where:{ $0.id == item.id }),
              !items.contains(where:{ $0.id == item.id }) else { return }
        let remaining = recentlyDeleted.filter { $0.id != removed.id }
        let staging = libraryURL.appendingPathComponent(".purge-" + UUID().uuidString)
        var moved:[(URL,URL)] = []
        do {
            try fileManager.createDirectory(at:staging,withIntermediateDirectories:true)
            for url in [historyFolder(removed),folderURL(for:removed)] where fileManager.fileExists(atPath:url.path) {
                let target = staging.appendingPathComponent(String(moved.count))
                try fileManager.moveItem(at:url,to:target)
                moved.append((target,url))
            }
            try JSONEncoder().encode(items + remaining).write(to:indexURL,options:.atomic)
        } catch {
            for (target,url) in moved.reversed() { try? fileManager.moveItem(at:target,to:url) }
            errorMessage = error.localizedDescription
            return
        }
        recentlyDeleted = remaining
        do { try fileManager.removeItem(at:staging) }
        catch { errorMessage = error.localizedDescription }
    }

    func restoreDeleted(_ item:LibraryItem) {
        guard var copy = recentlyDeleted.first(where:{ $0.id == item.id }) else { return }
        copy.deletedAt = nil
        if !folders.contains(copy.folder) { copy.folder = "未分类" }
        copy.modifiedAt = Date()
        updateDeletionIndex([copy] + items,recentlyDeleted.filter { $0.id != item.id })
    }

    func rename(_ item: LibraryItem, to title: String) {
        var copy = item
        copy.title = title
        copy.modifiedAt = Date()
        upsert(copy)
    }

    @MainActor
    func setLocked(_ locked: Bool, for item: LibraryItem) {
        var copy = item
        copy.isLocked = locked
        upsert(copy)
        PrivacyLockService.shared.setNoteLocked(locked, itemID: item.id)
    }

    // MARK: Ink sidecar (with thread-safe in-memory LRU cache for instant re-opening)

    private final class CachedInkEntry {
        let ink: DocumentInkData
        let modTime: TimeInterval
        let fileSize: Int64
        init(ink: DocumentInkData, modTime: TimeInterval, fileSize: Int64) {
            self.ink = ink
            self.modTime = modTime
            self.fileSize = fileSize
        }
    }

    private static let inkMemoryCache: NSCache<NSUUID, CachedInkEntry> = {
        let c = NSCache<NSUUID, CachedInkEntry>()
        c.countLimit = 14
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()

    private func inkFileMetadata(for item: LibraryItem) -> (modTime: TimeInterval, fileSize: Int64)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: inkURL(for: item).path) else {
            return nil
        }
        let mod = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return (mod, size)
    }

    func inkFileSize(for item: LibraryItem) -> Int64 {
        inkFileMetadata(for: item)?.fileSize ?? 0
    }

    func cachedInkIfCurrent(for item: LibraryItem) -> DocumentInkData? {
        guard let entry = Self.inkMemoryCache.object(forKey: item.id as NSUUID) else { return nil }
        guard let meta = inkFileMetadata(for: item) else { return nil }
        if abs(entry.modTime - meta.modTime) < 0.002 && entry.fileSize == meta.fileSize {
            return entry.ink
        }
        return nil
    }

    func cacheInkInMemory(_ ink: DocumentInkData, for item: LibraryItem) {
        let meta = inkFileMetadata(for: item)
        let size = meta?.fileSize ?? 64_000
        let mod = meta?.modTime ?? Date().timeIntervalSince1970
        let entry = CachedInkEntry(ink: ink, modTime: mod, fileSize: size)
        Self.inkMemoryCache.setObject(entry, forKey: item.id as NSUUID, cost: max(1024, Int(min(size * 3, 24_000_000))))
    }

    func invalidateCachedInk(for itemID: UUID) {
        Self.inkMemoryCache.removeObject(forKey: itemID as NSUUID)
    }

    func loadInk(for item: LibraryItem) -> DocumentInkData {
        if let hit = cachedInkIfCurrent(for: item) {
            return hit
        }
        guard let data = try? Data(contentsOf: inkURL(for: item)),
              let decoded = try? JSONDecoder().decode(DocumentInkData.self, from: data) else {
            return DocumentInkData()
        }
        cacheInkInMemory(decoded, for: item)
        return decoded
    }

    func saveInk(_ ink: DocumentInkData, for item: LibraryItem) throws {
        var stamped = ink
        stamped.author = AuthorInfo.fileStamp
        let data = try JSONEncoder().encode(stamped)
        try? AuthorInfo.authorFileContents.write(
            to: folderURL(for: item).appendingPathComponent("AUTHOR.txt"),
            atomically: true, encoding: .utf8)
        try data.write(to: inkURL(for: item), options: .atomic)
        cacheInkInMemory(stamped, for: item)
        GlobalSearchService.shared.updateSingleNote(item, ink: stamped, store: self)
        if !isReloadingFromCloud { onLocalMutation?() }
    }

    func touch(_ item: LibraryItem, pageCount: Int) {
        var copy = item
        copy.modifiedAt = Date()
        copy.pageCount = pageCount
        upsert(copy)
    }

    // MARK: PDF & Whiteboard helpers

    func loadDocument(for item: LibraryItem) -> PDFDocument? {
        PDFDocument(url: pdfURL(for: item))
    }

    /// Computes a clean bounding box covering all content on an infinite whiteboard.
    static func whiteboardWorldRect(ink: DocumentInkData, padding: CGFloat = 56) -> CGRect {
        let content = ink.content(for: 0)
        if let raw = WhiteboardCanvasView.Coordinator.contentBounds(of: content), !raw.isNull {
            let padded = raw.insetBy(dx: -padding, dy: -padding)
            let minW: CGFloat = 520
            let minH: CGFloat = 390
            let w = max(padded.width, minW)
            let h = max(padded.height, minH)
            return CGRect(x: padded.midX - w / 2, y: padded.midY - h / 2, width: w, height: h)
        }
        return CGRect(x: -360, y: -270, width: 720, height: 540)
    }

    /// Standardized cover thumbnail ratio shared across Library Grid, Library List, and Recently Deleted.
    static let coverAspectRatio: CGFloat = 1.24

    /// Computes a centered framing rect (top-left to bottom-right) around the most recently edited
    /// whiteboard area (falling back to all content bounds for legacy whiteboards), matched cleanly
    /// to `aspectRatio` so Grid, List, and Recently Deleted display identical centered thumbnails.
    static func whiteboardThumbnailRect(ink: DocumentInkData, aspectRatio: CGFloat = coverAspectRatio) -> CGRect {
        let raw: CGRect?
        if let edited = ink.lastEditedWorldRect,
           !edited.isNull, !edited.isInfinite,
           edited.minX.isFinite, edited.minY.isFinite, edited.width.isFinite, edited.height.isFinite,
           (edited.width > 0.5 || edited.height > 0.5) {
            raw = edited
        } else if let all = WhiteboardCanvasView.Coordinator.contentBounds(of: ink.content(for: 0)),
                  !all.isNull, !all.isInfinite {
            raw = all
        } else {
            raw = nil
        }

        guard let target = raw else {
            let w: CGFloat = 720
            let h = w / aspectRatio
            return CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
        }

        let pad = max(36, min(96, max(target.width, target.height) * 0.14))
        let padded = target.insetBy(dx: -pad, dy: -pad)
        // Match A4 notebook visual scale (~620pt min width) so whiteboard strokes never look 3x bloated,
        // and cap max framing span (~1480pt) so huge multi-screen boards never collapse into muddy blobs.
        let minFrameW: CGFloat = 620
        let maxFrameW: CGFloat = 1480
        var frameW = max(padded.width, minFrameW)
        var frameH = max(padded.height, minFrameW / aspectRatio)
        if frameW / frameH > aspectRatio {
            frameH = frameW / aspectRatio
        } else {
            frameW = frameH * aspectRatio
        }
        if frameW > maxFrameW {
            frameW = maxFrameW
            frameH = frameW / aspectRatio
        }
        return CGRect(
            x: padded.midX - frameW / 2,
            y: padded.midY - frameH / 2,
            width: frameW,
            height: frameH
        )
    }

    // MARK: - Unified 2-Tier High-Resolution Cover Thumbnail Cache (RAM + Persistent Disk)

    private static let thumbnailCacheVersion = "v3"
    private static let thumbnailMemoryCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 260
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()
    private static let thumbnailDiskIOQueue = DispatchQueue(label: "com.lou.inkpage.thumbDisk", qos: .utility)

    private static func thumbnailCacheKey(for item: LibraryItem) -> String {
        let stamp = Int64((item.modifiedAt.timeIntervalSince1970 * 1000.0).rounded())
        return "\(item.id.uuidString)_\(stamp)_\(thumbnailCacheVersion)"
    }

    private static func thumbnailCacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("NoteThumbnails", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// Fast synchronous Tier-1 RAM lookup (0.01ms) so Grid, List & Sidebar show cached covers on frame 0 with zero flicker.
    func cachedThumbnailIfAvailable(for item: LibraryItem) -> UIImage? {
        let key = Self.thumbnailCacheKey(for: item) as NSString
        return Self.thumbnailMemoryCache.object(forKey: key)
    }

    /// Fast Tier-2 persistent disk lookup (survives app restarts — unmodified notes never re-parse PDF/JSON or redraw).
    func diskCachedThumbnail(for item: LibraryItem) -> UIImage? {
        let key = Self.thumbnailCacheKey(for: item)
        if let mem = Self.thumbnailMemoryCache.object(forKey: key as NSString) {
            return mem
        }
        let url = Self.thumbnailCacheDirectory().appendingPathComponent("\(key).jpg")
        guard let data = try? Data(contentsOf: url), let img = UIImage(data: data) else {
            return nil
        }
        let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
        Self.thumbnailMemoryCache.setObject(img, forKey: key as NSString, cost: max(1, cost))
        return img
    }

    private static func persistThumbnail(_ image: UIImage, for item: LibraryItem, key: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        thumbnailMemoryCache.setObject(image, forKey: key as NSString, cost: max(1, cost))
        let notePrefix = "\(item.id.uuidString)_"
        let fileName = "\(key).jpg"
        thumbnailDiskIOQueue.async {
            let dir = thumbnailCacheDirectory()
            let targetURL = dir.appendingPathComponent(fileName)
            if let jpeg = image.jpegData(compressionQuality: 0.88) {
                try? jpeg.write(to: targetURL, options: .atomic)
            }
            // Remove stale cached thumbnails from earlier revisions of this same note.
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                for name in entries where name.hasPrefix(notePrefix) && name != fileName {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                }
            }
        }
    }

    /// Unified high-resolution cover thumbnail (2-tier RAM + disk cache; unmodified notes reuse cache without redrawing).
    func thumbnail(for item: LibraryItem) -> UIImage? {
        let key = Self.thumbnailCacheKey(for: item)
        if let hit = Self.thumbnailMemoryCache.object(forKey: key as NSString) {
            return hit
        }
        if let diskHit = diskCachedThumbnail(for: item) {
            return diskHit
        }
        let ink = loadInk(for: item)
        let rendered: UIImage?
        if item.isWhiteboard {
            rendered = renderWhiteboardThumbnail(ink: ink, maxWidth: 840)
        } else {
            // Dynamically scale cover to crisp ~840px Retina width (e.g. 1.41x on A4 instead of blurry 0.45x).
            let targetScale: CGFloat = {
                guard let doc = loadDocument(for: item),
                      let page = doc.page(at: 0) else { return 1.25 }
                let bounds = page.bounds(for: .cropBox)
                let w = max(bounds.width, 1)
                return min(1.6, max(0.75, 840.0 / w))
            }()
            rendered = renderPageImage(item: item, ink: ink, page: 0, scale: targetScale)
        }
        if let rendered {
            Self.persistThumbnail(rendered, for: item, key: key)
        }
        return rendered
    }

    func renderWhiteboardThumbnail(ink: DocumentInkData, aspectRatio: CGFloat = coverAspectRatio,
                                   maxWidth: CGFloat = 840, includeBackground: Bool = true) -> UIImage? {
        let worldRect = Self.whiteboardThumbnailRect(ink: ink, aspectRatio: aspectRatio)
        let width = max(1, maxWidth)
        let height = max(1, (width / aspectRatio).rounded())
        let scale = width / max(worldRect.width, 1)
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = includeBackground
        let loadedSettings = ToolSettings.loadFromDefaults()
        let hlStack = loadedSettings.highlighterStacking
        let hlBlend = loadedSettings.highlighterBlendMode
        let wbStyle = ink.effectivePaperStyle(for: 0)
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.interpolationQuality = .high
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)
            cg.setShouldSmoothFonts(true)
            if includeBackground {
                let bg = wbStyle.isDefaultWhiteBackground ? UIColor.white : UIColor(hex: wbStyle.backgroundHex)
                bg.setFill()
                cg.fill(CGRect(origin: .zero, size: size))
            }
            cg.scaleBy(x: scale, y: scale)
            cg.translateBy(x: -worldRect.minX, y: -worldRect.minY)
            StrokeRenderer.drawPage(
                template: includeBackground ? wbStyle.template : .none,
                content: ink.content(for: 0),
                layers: ink.layers,
                in: worldRect,
                cullRect: worldRect,
                context: cg,
                infiniteBoard: true,
                paperStyle: includeBackground ? wbStyle : PaperStyle(template: .none),
                preferSprites: true,
                highlighterStacking: hlStack,
                highlighterBlendMode: hlBlend
            )
        }
    }

    func renderWhiteboardImage(ink: DocumentInkData, maxDimension: CGFloat = 1600,
                               maxScale: CGFloat = 2.0,
                               maxPixels: CGFloat = 36_000_000,
                               includeBackground: Bool = true) -> UIImage? {
        let worldRect = Self.whiteboardWorldRect(ink: ink, padding: 56)
        let w = max(worldRect.width, 1)
        let h = max(worldRect.height, 1)
        let areaScale = sqrt(maxPixels / max(w * h, 1))
        let scale = max(0.25, min(maxScale, min(maxDimension / max(w, h), areaScale)))
        let size = CGSize(width: max(1, (w * scale).rounded()),
                          height: max(1, (h * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = includeBackground
        // 导出超大图时锁定 8-bit sRGB，避免 P3 广色域分配双倍浮点像素缓冲
        format.preferredRange = .standard
        let loadedSettings = ToolSettings.loadFromDefaults()
        let hlStack = loadedSettings.highlighterStacking
        let hlBlend = loadedSettings.highlighterBlendMode
        let wbStyle = ink.effectivePaperStyle(for: 0)
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.interpolationQuality = .high
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)
            cg.setShouldSmoothFonts(true)
            if includeBackground {
                let bg = wbStyle.isDefaultWhiteBackground ? UIColor.white : UIColor(hex: wbStyle.backgroundHex)
                bg.setFill()
                cg.fill(CGRect(origin: .zero, size: size))
            }
            cg.scaleBy(x: scale, y: scale)
            cg.translateBy(x: -worldRect.minX, y: -worldRect.minY)
            StrokeRenderer.drawPage(
                template: includeBackground ? wbStyle.template : .none,
                content: ink.content(for: 0),
                layers: ink.layers,
                in: worldRect,
                context: cg,
                infiniteBoard: true,
                paperStyle: includeBackground ? wbStyle : PaperStyle(template: .none),
                preferSprites: false,
                highlighterStacking: hlStack,
                highlighterBlendMode: hlBlend
            )
        }
    }

    static func blankPDFData(pageSize: CGSize, pages: Int) -> Data {
        let bounds = CGRect(origin: .zero, size: pageSize)
        let renderer = UIGraphicsPDFRenderer(
            bounds: bounds, format: AuthorInfo.pdfFormat(title: "Markable"))
        return renderer.pdfData { context in
            for _ in 0..<max(pages, 1) {
                context.beginPage()
                UIColor.white.setFill()
                context.fill(bounds)
            }
        }
    }

    func insertBlankPage(in item: LibraryItem, after index: Int) -> PDFDocument? {
        guard !item.isWhiteboard,
              let document = loadDocument(for: item),
              index >= -1, let current = document.page(at: max(0,index)) else { return nil }
        let size = current.bounds(for: .cropBox).size
        let blank = PDFDocument(data: Self.blankPDFData(pageSize: size, pages: 1))
        guard let blankPage = blank?.page(at: 0) else { return nil }
        document.insert(blankPage, at: min(index + 1, document.pageCount))
        guard write(document, for: item) else { return nil }
        return loadDocument(for: item)
    }

    func deletePage(in item: LibraryItem, at index: Int, preloadedData: Data? = nil) -> PDFDocument? {
        guard !item.isWhiteboard,
              let document = preloadedData.flatMap(PDFDocument.init(data:)) ?? loadDocument(for: item),
              document.pageCount > 1, index >= 0, index < document.pageCount else { return nil }
        document.removePage(at: index)
        guard write(document, for: item) else { return nil }
        return document
    }

    func replacePDFDocument(_ document: PDFDocument, for item: LibraryItem) -> Bool {
        write(document, for: item)
    }

    private func write(_ document: PDFDocument, for item: LibraryItem) -> Bool {
        guard let data = document.dataRepresentation() else { return false }
        do {
            try data.write(to: pdfURL(for: item), options: .atomic)
            return true
        } catch {
            errorMessage = L10nFormat("保存 PDF 失败：%@", error.localizedDescription)
            return false
        }
    }

    // MARK: Export (flattened: original page + template + vector ink)

    func exportFlattenedPDF(item: LibraryItem, ink: DocumentInkData) -> URL? {
        var opts = ExportOptions(pages: Array(0..<max(1, item.pageCount)))
        opts.includeNotes = true
        opts.includeTape = false
        opts.includeBackground = true
        opts.asPNG = false
        return exportCustom(item: item, ink: ink, options: opts)
    }

    func duplicatePage(in item: LibraryItem, at index: Int) -> PDFDocument? {
        guard !item.isWhiteboard,
              let document = loadDocument(for: item),
              let page = document.page(at: index),
              let copy = page.copy() as? PDFPage else { return nil }
        document.insert(copy, at: min(index + 1, document.pageCount))
        guard write(document, for: item) else { return nil }
        return loadDocument(for: item)
    }

    // Destination is an insertion index after lifting all requested pages.
    func movePages(in item: LibraryItem, sources: IndexSet, to destination: Int,
                   expectedCount: Int) -> PDFDocument? {
        guard !item.isWhiteboard, !sources.isEmpty,
              let document = loadDocument(for:item), document.pageCount == expectedCount,
              sources.allSatisfy({ (0..<expectedCount).contains($0) }),
              (0...(expectedCount-sources.count)).contains(destination) else { return nil }
        let lifted = sources.compactMap { document.page(at:$0) }
        guard lifted.count == sources.count else { return nil }
        for index in sources.reversed() { document.removePage(at:index) }
        for (offset,page) in lifted.enumerated() { document.insert(page,at:destination+offset) }
        guard document.pageCount == expectedCount, write(document,for:item) else { return nil }
        return document
    }

    func pageThumbnail(for item: LibraryItem, page index: Int,
                       ink: DocumentInkData) -> UIImage? {
        if item.isWhiteboard {
            return renderWhiteboardImage(ink: ink, maxDimension: 680)
        }
        return renderPageImage(item: item, ink: ink, page: index, scale: 0.85)
    }

    /// Renders one page (PDF + template + ink/content) to an image.
    /// Draws neighbour-page content that crosses the seam onto `index`
    /// (objects owned by the page above protruding down, and objects owned
    /// by the page below protruding up), clipped to this page's rect so
    /// each exported page shows its own part of a cross-page object.
    /// Caller must have the context already scaled to page points.
    private func hasCrossPageOverflowForExport(
        ink: DocumentInkData, document: PDFDocument, index: Int, pageSize: CGSize
    ) -> Bool {
        let totalPages = document.pageCount
        guard totalPages > 1 else { return false }
        let pageRect = CGRect(origin: .zero, size: pageSize)
        var pageOriginY: [CGFloat] = []
        pageOriginY.reserveCapacity(totalPages)
        var accY: CGFloat = 0
        for p in 0..<totalPages {
            pageOriginY.append(accY)
            accY += document.page(at: p)?.bounds(for: .cropBox).height ?? pageSize.height
        }
        let targetY = pageOriginY[index]
        for neighbour in 0..<totalPages where neighbour != index {
            let content = ink.content(for: neighbour)
            guard !content.isEmpty else { continue }
            let dy = pageOriginY[neighbour] - targetY
            let shiftedRect = pageRect.offsetBy(dx: 0, dy: -dy)
            if content.strokes.contains(where: { InkGeometry.strokeBounds($0).intersects(shiftedRect) })
                || content.images.contains(where: {
                    StrokeRenderer.rotatedBounds(CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height), $0.rotation).intersects(shiftedRect)
                })
                || content.texts.contains(where: { StrokeRenderer.actualTextRect($0).intersects(shiftedRect) })
                || content.tapes.contains(where: {
                    InkGeometry.bounds(of: $0.points.map(\.cgPoint)).insetBy(dx: -$0.width, dy: -$0.width).intersects(shiftedRect)
                }) {
                return true
            }
        }
        return false
    }

    private func drawCrossPageOverflowForExport(
        ink: DocumentInkData, document: PDFDocument, index: Int,
        pageSize: CGSize, highlighterStacking: Bool,
        highlighterBlendMode: HighlighterBlendMode = .auto, context cg: CGContext,
        pdfOptimized: Bool = false
    ) {
        let totalPages = document.pageCount
        guard totalPages > 1 else { return }
        let pageRect = CGRect(origin: .zero, size: pageSize)
        var pageOriginY: [CGFloat] = []
        pageOriginY.reserveCapacity(totalPages)
        var accY: CGFloat = 0
        for p in 0..<totalPages {
            pageOriginY.append(accY)
            let h = document.page(at: p)?.bounds(for: .cropBox).height ?? pageSize.height
            accY += h
        }
        let targetY = pageOriginY[index]
        for neighbour in 0..<totalPages where neighbour != index {
            let content = ink.content(for: neighbour)
            guard !content.isEmpty else { continue }
            let dy = pageOriginY[neighbour] - targetY
            let shiftedRect = pageRect.offsetBy(dx: 0, dy: -dy)
            let hasOverflow =
                content.strokes.contains { InkGeometry.strokeBounds($0).intersects(shiftedRect) }
                || content.images.contains {
                    StrokeRenderer.rotatedBounds(CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height), $0.rotation).intersects(shiftedRect)
                }
                || content.texts.contains { StrokeRenderer.actualTextRect($0).intersects(shiftedRect) }
                || content.tapes.contains {
                    InkGeometry.bounds(of: $0.points.map(\.cgPoint)).insetBy(dx: -$0.width, dy: -$0.width).intersects(shiftedRect)
                }
            guard hasOverflow else { continue }
            cg.saveGState()
            cg.clip(to: pageRect)
            cg.translateBy(x: 0, y: dy)
            StrokeRenderer.drawPage(
                template: .none,
                content: content,
                layers: ink.layers,
                in: shiftedRect,
                cullRect: shiftedRect,
                context: cg,
                paperStyle: PaperStyle(template: .none),
                highlighterStacking: highlighterStacking,
                highlighterBlendMode: highlighterBlendMode,
                pdfOptimized: pdfOptimized
            )
            cg.restoreGState()
        }
    }

    func renderPageImage(item: LibraryItem, ink: DocumentInkData,
                         page index: Int, scale: CGFloat,
                         includeBackground: Bool = true) -> UIImage? {
        if item.isWhiteboard {
            return renderWhiteboardImage(ink: ink, maxDimension: 1200 * scale,
                                         includeBackground: includeBackground)
        }
        guard let document = loadDocument(for: item),
              let page = document.page(at: index) else { return nil }
        let bounds = page.bounds(for: .cropBox)
        let size = CGSize(width: max(1, (bounds.width * scale).rounded()),
                          height: max(1, (bounds.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = includeBackground
        let loadedSettings = ToolSettings.loadFromDefaults()
        let hlStack = loadedSettings.highlighterStacking
        let hlBlend = loadedSettings.highlighterBlendMode
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { rendererContext in
            let cg = rendererContext.cgContext
            cg.interpolationQuality = .high
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)
            if includeBackground {
                UIColor.white.setFill()
                cg.fill(CGRect(origin: .zero, size: size))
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
                template: includeBackground ? ink.effectivePaperStyle(for: index).template : .none,
                content: ink.content(for: index),
                layers: ink.layers,
                in: CGRect(origin: .zero, size: bounds.size),
                context: cg,
                paperStyle: includeBackground ? ink.effectivePaperStyle(for: index) : PaperStyle(template: .none),
                highlighterStacking: hlStack,
                highlighterBlendMode: hlBlend
            )
            drawCrossPageOverflowForExport(
                ink: ink, document: document, index: index,
                pageSize: bounds.size, highlighterStacking: hlStack,
                highlighterBlendMode: hlBlend, context: cg)
            cg.restoreGState()
        }
    }

    struct ExportOptions {
        var pages: [Int]
        var includeNotes = true
        var includeTape = false
        var includeBackground = true
        var asPNG = false
        var asMark = false
        var asNTB = false
        var includeAudio = false
        var audioAsMP3 = true
    }

    /// Chronologically ordered `.m4a` recording files belonging to `item`.
    func audioRecordingFiles(for item: LibraryItem) -> [URL] {
        let dir = audioFolderURL(for: item)
        let files = (try? fileManager.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "m4a" }
            .sorted { a, b in
                let ta = TimeInterval(a.deletingPathExtension().lastPathComponent) ?? 0
                let tb = TimeInterval(b.deletingPathExtension().lastPathComponent) ?? 0
                return ta < tb
            }
    }

    func exportCustomURLs(item: LibraryItem, ink: DocumentInkData,
                          options: ExportOptions,
                          progress: ((Double, String) -> Void)? = nil) -> [URL] {
        let hasAudio = options.includeAudio && !audioRecordingFiles(for: item).isEmpty
        let docShare = hasAudio ? 0.80 : 0.96
        let docProgress: (Double, String) -> Void = { frac, stage in
            progress?(min(max(frac, 0), 1) * docShare, stage)
        }

        if options.asNTB {
            do {
                let ntbURL = try NTBArchiveService.exportNTBFile(
                    item: item,
                    ink: ink,
                    store: self,
                    includeNotes: options.includeNotes,
                    includeTape: options.includeTape,
                    includeBackground: options.includeBackground,
                    includeAudio: options.includeAudio,
                    pages: item.isWhiteboard ? nil : options.pages,
                    progress: progress
                )
                return [ntbURL]
            } catch {
                errorMessageOnMain(L10nFormat("导出 .ntb 文件失败：%@", error.localizedDescription))
                return []
            }
        }

        let baseURLs: [URL]
        if options.asMark {
            docProgress(0.15, L10n("正在整理矢量笔迹与图层结构..."))
            do {
                docProgress(0.45, L10n("正在打包 .mark 原生工程文件..."))
                let markURL = try MarkArchiveService.exportMarkFile(item: item, ink: ink, store: self)
                docProgress(1.0, L10n("原生工程文件打包完成"))
                baseURLs = [markURL]
            } catch {
                errorMessageOnMain(L10nFormat("导出 .mark 文件失败：%@", error.localizedDescription))
                return []
            }
        } else {
            baseURLs = exportDocumentOnlyURLs(
                item: item, ink: ink, options: options, progress: docProgress)
        }
        guard !baseURLs.isEmpty else { return [] }

        let audioURLs = audioRecordingFiles(for: item)
        // If user did NOT choose to include audio (or note has no audio), return PDF/PNG directly!
        guard options.includeAudio, !audioURLs.isEmpty else {
            progress?(1.0, L10n("导出完成"))
            return baseURLs
        }

        let safeTitle = item.title.replacingOccurrences(of: "/", with: "-")
        var entries: [AudioArchiveExporter.ZipEntry] = []

        for docURL in baseURLs {
            if let data = try? Data(contentsOf: docURL) {
                entries.append(AudioArchiveExporter.ZipEntry(
                    fileName: docURL.lastPathComponent,
                    data: data
                ))
            }
        }

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"

        for (idx, m4aURL) in audioURLs.enumerated() {
            let audioFrac = docShare + (0.94 - docShare) * Double(idx) / Double(max(1, audioURLs.count))
            progress?(audioFrac, options.audioAsMP3
                      ? L10nFormat("正在转码录音 %d/%d (MP3)...", idx + 1, audioURLs.count)
                      : L10nFormat("正在打包录音 %d/%d...", idx + 1, audioURLs.count))
            let stamp = TimeInterval(m4aURL.deletingPathExtension().lastPathComponent)
            let date = stamp.map { Date(timeIntervalSince1970: $0) } ?? Date()
            let readableStamp = dateFormatter.string(from: date)

            if options.audioAsMP3 {
                let tempMP3 = fileManager.temporaryDirectory
                    .appendingPathComponent("transcode-\(UUID().uuidString).mp3")
                defer { try? fileManager.removeItem(at: tempMP3) }
                do {
                    try AudioArchiveExporter.transcodeToMP3(sourceURL: m4aURL, destinationURL: tempMP3)
                    let mp3Data = try Data(contentsOf: tempMP3)
                    entries.append(AudioArchiveExporter.ZipEntry(
                        fileName: "录音\(idx + 1)_\(readableStamp).mp3",
                        data: mp3Data,
                        modifiedDate: date
                    ))
                } catch {
                    errorMessageOnMain(L10nFormat("音频转码 MP3 失败：%@", error.localizedDescription))
                    return []
                }
            } else if let m4aData = try? Data(contentsOf: m4aURL) {
                entries.append(AudioArchiveExporter.ZipEntry(
                    fileName: "录音\(idx + 1)_\(readableStamp).m4a",
                    data: m4aData,
                    modifiedDate: date
                ))
            }
        }

        progress?(0.96, L10n("正在封装 ZIP 导出压缩包..."))
        let zipURL = fileManager.temporaryDirectory
            .appendingPathComponent("\(safeTitle)-\(L10n("笔记与录音")).zip")
        do {
            try AudioArchiveExporter.writeZip(entries: entries, to: zipURL)
            progress?(1.0, L10n("导出完成"))
            return [zipURL]
        } catch {
            errorMessageOnMain(L10nFormat("打包压缩包失败：%@", error.localizedDescription))
            return []
        }
    }

    private func errorMessageOnMain(_ msg: String) {
        if Thread.isMainThread {
            errorMessage = msg
        } else {
            DispatchQueue.main.async { [weak self] in self?.errorMessage = msg }
        }
    }

    private func exportDocumentOnlyURLs(item: LibraryItem, ink: DocumentInkData,
                                        options: ExportOptions,
                                        progress: ((Double, String) -> Void)? = nil) -> [URL] {
        progress?(0.04, L10n("正在准备导出内容与图层..."))
        var filtered = ink
        if !options.includeNotes {
            filtered.pages = [:]; filtered.textPages = [:]; filtered.imagePages = [:]; filtered.markupPages = [:]
        }
        if !options.includeTape {
            filtered.tapePages = [:]
        } else {
            // Exported PDFs/PNGs with tape enabled always default to opaque covering state (`revealed = false`).
            for (k, tapes) in filtered.tapePages {
                filtered.tapePages[k] = tapes.map {
                    var copy = $0
                    copy.revealed = false
                    return copy
                }
            }
        }
        if !options.includeBackground {
            filtered.template = .none
            filtered.paperStyle = nil
            filtered.pagePaperStyles = [:]
        }
        let loadedSettings = ToolSettings.loadFromDefaults()
        let hlStack = loadedSettings.highlighterStacking
        let hlBlend = loadedSettings.highlighterBlendMode

        let safeTitle = item.title.replacingOccurrences(of: "/", with: "-")

        if item.isWhiteboard {
            if options.asPNG {
                let worldRect = Self.whiteboardWorldRect(ink: filtered, padding: 56)
                let maxDim: CGFloat = 12000
                let maxPx: CGFloat = 100_000_000
                let maxScale: CGFloat = 6.0
                let estAreaScale = sqrt(maxPx / max(worldRect.width * worldRect.height, 1))
                let estScale = max(0.25, min(maxScale, min(maxDim / max(worldRect.width, worldRect.height, 1), estAreaScale)))
                let pxW = max(1, Int((worldRect.width * estScale).rounded()))
                let pxH = max(1, Int((worldRect.height * estScale).rounded()))

                progress?(0.18, L10nFormat("正在以 %d×%d 渲染高清白板...", pxW, pxH))
                let url = fileManager.temporaryDirectory
                    .appendingPathComponent("\(safeTitle).png")
                var ok = false
                autoreleasepool {
                    guard let image = renderWhiteboardImage(
                        ink: filtered, maxDimension: maxDim, maxScale: maxScale,
                        maxPixels: maxPx, includeBackground: options.includeBackground
                    ) else { return }
                    progress?(0.74, L10n("正在编码高清 PNG 图像文件..."))
                    ok = AuthorInfo.writePNG(image, to: url, title: item.title)
                }
                guard ok else {
                    errorMessageOnMain(L10n("导出白板 PNG 失败。"))
                    return []
                }
                progress?(1.0, L10n("白板高清 PNG 渲染完成"))
                return [url]
            }
            progress?(0.20, L10n("正在计算白板画布尺寸..."))
            let worldRect = Self.whiteboardWorldRect(ink: filtered, padding: 56)
            let pageBounds = CGRect(origin: .zero, size: worldRect.size)
            let wbStyle = filtered.effectivePaperStyle(for: 0)
            let renderer = UIGraphicsPDFRenderer(
                bounds: pageBounds, format: AuthorInfo.pdfFormat(title: item.title))
            progress?(0.45, L10n("正在渲染白板矢量笔迹与媒体内容..."))
            let data = renderer.pdfData { context in
                context.beginPage(withBounds: pageBounds, pageInfo: [:])
                let cg = context.cgContext
                if options.includeBackground {
                    let bg = wbStyle.isDefaultWhiteBackground ? UIColor.white : UIColor(hex: wbStyle.backgroundHex)
                    bg.setFill()
                    cg.fill(pageBounds)
                }
                cg.translateBy(x: -worldRect.minX, y: -worldRect.minY)
                StrokeRenderer.drawPage(
                    template: options.includeBackground ? wbStyle.template : .none,
                    content: filtered.content(for: 0),
                    layers: filtered.layers,
                    in: worldRect,
                    context: cg,
                    infiniteBoard: true,
                    paperStyle: options.includeBackground ? wbStyle : PaperStyle(template: .none),
                    preferSprites: false,
                    highlighterStacking: hlStack,
                    highlighterBlendMode: hlBlend,
                    pdfOptimized: true
                )
            }
            progress?(0.85, L10n("正在写入 PDF 文档..."))
            let url = fileManager.temporaryDirectory
                .appendingPathComponent("\(safeTitle).pdf")
            do {
                try data.write(to: url, options: .atomic)
                progress?(1.0, L10n("白板 PDF 导出完成"))
                return [url]
            } catch {
                errorMessageOnMain(L10nFormat("导出失败：%@", error.localizedDescription))
                return []
            }
        }

        progress?(0.08, L10n("正在加载 PDF 底图文档..."))
        guard let document = loadDocument(for: item) else { return [] }
        let pages = options.pages.filter { $0 >= 0 && $0 < document.pageCount }
        guard !pages.isEmpty else { return [] }

        if options.asPNG {
            var urls: [URL] = []
            let maxDimension: CGFloat = 6000
            let maxPixels: CGFloat = 36_000_000
            let targetScale: CGFloat = 8.0
            let total = max(1, pages.count)
            for (idx, pageIndex) in pages.enumerated() {
                autoreleasepool {
                    let pageBase = 0.10 + 0.85 * Double(idx) / Double(total)
                    progress?(pageBase, L10nFormat("正在渲染第 %d 页高清图像（%d/%d）...", pageIndex + 1, idx + 1, total))
                    guard let pdfPage = document.page(at: pageIndex) else { return }
                    let bounds = pdfPage.bounds(for: .cropBox)
                    let pw = max(bounds.width, 1)
                    let ph = max(bounds.height, 1)
                    let dimScale = maxDimension / max(pw, ph)
                    let areaScale = sqrt(maxPixels / max(pw * ph, 1))
                    let exportScale = max(2.0, min(targetScale, min(dimScale, areaScale)))
                    guard let image = renderPageImage(
                        item: item, ink: filtered, page: pageIndex, scale: exportScale,
                        includeBackground: options.includeBackground) else { return }
                    progress?(0.10 + 0.85 * (Double(idx) + 0.65) / Double(total),
                              L10nFormat("正在编码第 %d 页 PNG（%d/%d）...", pageIndex + 1, idx + 1, total))
                    let url = fileManager.temporaryDirectory
                        .appendingPathComponent("\(safeTitle)-第\(pageIndex + 1)页.png")
                    if AuthorInfo.writePNG(image, to: url, title: item.title) {
                        urls.append(url)
                    }
                }
            }
            if urls.isEmpty { errorMessageOnMain(L10n("导出 PNG 失败。")) }
            else { progress?(1.0, L10nFormat("全部 %d 页 PNG 渲染完成", total)) }
            return urls
        }

        guard let firstPage = document.page(at: pages[0]) else { return [] }
        let total = max(1, pages.count)

        // Preserve unmodified original PDF pages byte-for-byte via PDFKit assembly when exporting
        // imported PDFs: avoids CoreGraphics re-encoding untouched JPEG/JBIG2 scan pages & fonts
        // (often cutting exported PDF size by 5x–10x while keeping annotated pages 100% vector!).
        let canPassthroughCleanPages = options.includeBackground && !item.isNotebook && !item.isWhiteboard
        var dirtyPageSet = Set<Int>()
        if canPassthroughCleanPages {
            for index in pages {
                let content = filtered.content(for: index)
                let style = filtered.effectivePaperStyle(for: index)
                let hasStyleOverlay = style.template != .none || !style.isDefaultWhiteBackground || style.coverStyle != nil
                let pageSize = document.page(at: index)?.bounds(for: .cropBox).size ?? firstPage.bounds(for: .cropBox).size
                let hasOverflow = (options.includeNotes || options.includeTape)
                    && hasCrossPageOverflowForExport(ink: filtered, document: document, index: index, pageSize: pageSize)
                if !content.isEmpty || hasStyleOverlay || hasOverflow {
                    dirtyPageSet.insert(index)
                }
            }
        } else {
            dirtyPageSet = Set(pages)
        }

        let url = fileManager.temporaryDirectory
            .appendingPathComponent("\(safeTitle).pdf")

        if canPassthroughCleanPages && dirtyPageSet.count < pages.count {
            let assembled = PDFDocument()
            for (idx, index) in pages.enumerated() {
                autoreleasepool {
                    progress?(0.10 + 0.74 * Double(idx) / Double(total),
                              L10nFormat("正在渲染第 %d 页内容（%d/%d）...", index + 1, idx + 1, total))
                    guard let origPage = document.page(at: index) else { return }
                    if !dirtyPageSet.contains(index) {
                        if let pageCopy = origPage.copy() as? PDFPage {
                            assembled.insert(pageCopy, at: assembled.pageCount)
                        }
                        return
                    }
                    let bounds = origPage.bounds(for: .cropBox)
                    let pageRenderer = UIGraphicsPDFRenderer(
                        bounds: CGRect(origin: .zero, size: bounds.size),
                        format: AuthorInfo.pdfFormat(title: item.title))
                    let singleData = pageRenderer.pdfData { context in
                        context.beginPage(withBounds: CGRect(origin: .zero, size: bounds.size), pageInfo: [:])
                        let cg = context.cgContext
                        cg.saveGState()
                        cg.translateBy(x: 0, y: bounds.height)
                        cg.scaleBy(x: 1, y: -1)
                        cg.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
                        origPage.draw(with: .cropBox, to: cg)
                        cg.restoreGState()
                        StrokeRenderer.drawPage(
                            template: filtered.effectivePaperStyle(for: index).template,
                            content: filtered.content(for: index),
                            layers: filtered.layers,
                            in: CGRect(origin: .zero, size: bounds.size),
                            context: cg,
                            paperStyle: filtered.effectivePaperStyle(for: index),
                            preferSprites: false,
                            highlighterStacking: hlStack,
                            highlighterBlendMode: hlBlend,
                            pdfOptimized: true
                        )
                        if options.includeNotes || options.includeTape {
                            drawCrossPageOverflowForExport(
                                ink: filtered, document: document, index: index,
                                pageSize: bounds.size, highlighterStacking: hlStack,
                                highlighterBlendMode: hlBlend, context: cg,
                                pdfOptimized: true)
                        }
                    }
                    if let renderedDoc = PDFDocument(data: singleData),
                       let renderedPage = renderedDoc.page(at: 0) {
                        assembled.insert(renderedPage, at: assembled.pageCount)
                    }
                }
            }
            progress?(0.88, L10n("正在写入 PDF 文件..."))
            if assembled.write(to: url) {
                progress?(1.0, L10n("PDF 文件生成完成"))
                return [url]
            }
            errorMessageOnMain(L10n("导出 PDF 失败。"))
            return []
        }

        let renderer = UIGraphicsPDFRenderer(
            bounds: CGRect(origin: .zero,
                           size: firstPage.bounds(for: .cropBox).size),
            format: AuthorInfo.pdfFormat(title: item.title))
        let data = renderer.pdfData { context in
            for (idx, index) in pages.enumerated() {
                autoreleasepool {
                    progress?(0.10 + 0.74 * Double(idx) / Double(total),
                              L10nFormat("正在渲染第 %d 页内容（%d/%d）...", index + 1, idx + 1, total))
                    guard let page = document.page(at: index) else { return }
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
                        template: options.includeBackground ? filtered.effectivePaperStyle(for: index).template : .none,
                        content: filtered.content(for: index),
                        layers: filtered.layers,
                        in: CGRect(origin: .zero, size: bounds.size),
                        context: cg,
                        paperStyle: options.includeBackground ? filtered.effectivePaperStyle(for: index) : PaperStyle(template: .none),
                        preferSprites: false,
                        highlighterStacking: hlStack,
                        highlighterBlendMode: hlBlend,
                        pdfOptimized: true
                    )
                    if options.includeNotes || options.includeTape {
                        drawCrossPageOverflowForExport(
                            ink: filtered, document: document, index: index,
                            pageSize: bounds.size, highlighterStacking: hlStack,
                            highlighterBlendMode: hlBlend, context: cg,
                            pdfOptimized: true)
                    }
                }
            }
        }
        progress?(0.88, L10n("正在写入 PDF 文件..."))
        do {
            try data.write(to: url, options: .atomic)
            progress?(1.0, L10n("PDF 文件生成完成"))
            return [url]
        } catch {
            errorMessageOnMain(L10nFormat("导出失败：%@", error.localizedDescription))
            return []
        }
    }

    func exportCustom(item: LibraryItem, ink: DocumentInkData,
                      options: ExportOptions) -> URL? {
        exportCustomURLs(item: item, ink: ink, options: options).first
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
            var opts = ExportOptions(pages: [currentPage])
            opts.asPNG = false
            return exportCustom(item: item, ink: ink, options: opts)
        case .currentPagePNG:
            var opts = ExportOptions(pages: [currentPage])
            opts.asPNG = true
            return exportCustom(item: item, ink: ink, options: opts)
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
                errorMessage = L10nFormat("导出失败：%@", error.localizedDescription)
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
