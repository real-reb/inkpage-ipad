import Foundation
import PDFKit
import UniformTypeIdentifiers

// MARK: - Native Markable `.mark` Document UTType

extension UTType {
    /// Native lossless editable Markable note/whiteboard package (`.mark`, PKZIP container).
    static let markableDocument = UTType(exportedAs: "com.lou.inkpage.mark", conformingTo: .zip)
}

// MARK: - Backup Format Choice (`.mark` or `.pdf`)

enum MarkBackupFormat: String, CaseIterable, Identifiable {
    case mark = "mark"
    case pdf = "pdf"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .mark: return "Markable (.mark)"
        case .pdf: return "PDF (.pdf)"
        }
    }
    var shortLabel: String {
        switch self {
        case .mark: return ".mark"
        case .pdf: return "PDF"
        }
    }
}

// MARK: - `.mark` Package Manifests

struct MarkArchiveManifest: Codable {
    var formatVersion: Int = 1
    var app: String = "Markable"
    var exportedAt: Date = Date()
    var item: LibraryItem
    var hasAudio: Bool = false
}

struct MarkBackupCollectionManifest: Codable {
    struct Entry: Codable {
        var noteID: UUID
        var title: String
        var folder: String
        var isWhiteboard: Bool
        var filePath: String
        var audioFolderPrefix: String?
    }
    var formatVersion: Int = 3
    var format: String
    var app: String = "Markable"
    var exportedAt: Date = Date()
    var folders: [String]
    var entries: [Entry]
}

// MARK: - `.mark` Exporter & Importer

enum MarkArchiveService {
    enum ArchiveError: LocalizedError {
        case invalidMarkFile
        case emptyBackup

        var errorDescription: String? {
            switch self {
            case .invalidMarkFile: return "无法识别该 .mark 文件，可能已损坏或版本不兼容。"
            case .emptyBackup: return "当前没有可备份的笔记或白板。"
            }
        }
    }

    static func safeFilename(_ name: String, fallback: String = "未命名笔记") -> String {
        let invalid = CharacterSet(charactersIn: "/:\\*?\"<>|\n\r\t")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }

    /// Builds pure lossless `.mark` archive data for a single note or infinite whiteboard (NO audio embedded inside `.mark`).
    static func buildMarkData(item: LibraryItem, ink: DocumentInkData, pdfData: Data?, hasAudio: Bool) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifest = MarkArchiveManifest(
            formatVersion: 1,
            app: "Markable",
            exportedAt: Date(),
            item: item,
            hasAudio: hasAudio
        )
        let manifestData = try encoder.encode(manifest)
        let inkData = try JSONEncoder().encode(ink)

        var entries: [AudioArchiveExporter.ZipEntry] = [
            AudioArchiveExporter.ZipEntry(fileName: "manifest.json", data: manifestData, modifiedDate: item.modifiedAt),
            AudioArchiveExporter.ZipEntry(fileName: "ink.json", data: inkData, modifiedDate: item.modifiedAt)
        ]
        if !item.isWhiteboard, let pdfData, !pdfData.isEmpty {
            entries.append(AudioArchiveExporter.ZipEntry(fileName: "document.pdf", data: pdfData, modifiedDate: item.modifiedAt))
        }
        return AudioArchiveExporter.buildZipData(entries: entries)
    }

    /// Exports a single note or whiteboard to a standalone `<Title>.mark` file in temp directory.
    static func exportMarkFile(item: LibraryItem, ink: DocumentInkData, store: DocumentStore) throws -> URL {
        let pdfData = item.isWhiteboard ? nil : (try? Data(contentsOf: store.pdfURL(for: item)))
        let hasAudio = !store.audioRecordingFiles(for: item).isEmpty
        let data = try buildMarkData(item: item, ink: ink, pdfData: pdfData, hasAudio: hasAudio)
        let fileName = "\(safeFilename(item.title)).mark"
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("mark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let fileURL = dest.appendingPathComponent(fileName)
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// Exports all notes & whiteboards into a folder-structured backup archive (`.mark` or `.pdf` format).
    /// - Notes without audio (or when `includeAudio == false`): `<folder>/<Title>.mark` (or `.pdf`)
    /// - Notes WITH audio when `includeAudio == true`: `<folder>/<Title>/` folder containing BOTH `<Title>.mark` (or `.pdf`) AND its recording files together!
    static func exportAllNotesAsBackup(
        store: DocumentStore,
        format: MarkBackupFormat = .mark,
        includeAudio: Bool = true
    ) throws -> URL {
        let items = store.items
        guard !items.isEmpty else { throw ArchiveError.emptyBackup }
        let folders = store.folders
        let fm = FileManager.default

        var zipEntries: [AudioArchiveExporter.ZipEntry] = []
        var manifestEntries: [MarkBackupCollectionManifest.Entry] = []
        var usedPaths = Set<String>()

        for item in items {
            let folderSegments = item.folder
                .split(separator: "/")
                .map { safeFilename(String($0), fallback: "未分类") }
                .joined(separator: "/")
            let folderPrefix = folderSegments.isEmpty ? "未分类" : folderSegments
            let baseName = safeFilename(item.title)

            var uniqueName = baseName
            var suffix = 2
            while usedPaths.contains("\(folderPrefix)/\(uniqueName)") {
                uniqueName = "\(baseName) (\(suffix))"
                suffix += 1
            }
            usedPaths.insert("\(folderPrefix)/\(uniqueName)")

            let ink = store.loadInk(for: item)
            let audioURLs = store.audioRecordingFiles(for: item)
            let bundleAudioFolder = includeAudio && !audioURLs.isEmpty

            let docExt = format == .mark ? "mark" : "pdf"
            let docData: Data?
            if format == .mark {
                let pdfData = item.isWhiteboard ? nil : (try? Data(contentsOf: store.pdfURL(for: item)))
                docData = try? buildMarkData(item: item, ink: ink, pdfData: pdfData, hasAudio: !audioURLs.isEmpty)
            } else {
                if let pdfURL = store.exportFlattenedPDF(item: item, ink: ink) {
                    docData = try? Data(contentsOf: pdfURL)
                    try? fm.removeItem(at: pdfURL)
                } else {
                    docData = nil
                }
            }
            guard let payload = docData else { continue }

            let docPath: String
            var audioPrefix: String? = nil
            if bundleAudioFolder {
                // Place `.mark` (or `.pdf`) and all recordings together inside `<folder>/<Title>/`!
                let noteDir = "\(folderPrefix)/\(uniqueName)"
                docPath = "\(noteDir)/\(uniqueName).\(docExt)"
                audioPrefix = "\(noteDir)/录音/"
                zipEntries.append(AudioArchiveExporter.ZipEntry(fileName: docPath, data: payload, modifiedDate: item.modifiedAt))
                for m4aURL in audioURLs {
                    if let rawAudio = try? Data(contentsOf: m4aURL) {
                        zipEntries.append(AudioArchiveExporter.ZipEntry(
                            fileName: "\(noteDir)/录音/\(m4aURL.lastPathComponent)",
                            data: rawAudio,
                            modifiedDate: item.modifiedAt
                        ))
                    }
                }
            } else {
                docPath = "\(folderPrefix)/\(uniqueName).\(docExt)"
                zipEntries.append(AudioArchiveExporter.ZipEntry(fileName: docPath, data: payload, modifiedDate: item.modifiedAt))
            }

            manifestEntries.append(MarkBackupCollectionManifest.Entry(
                noteID: item.id,
                title: item.title,
                folder: item.folder,
                isWhiteboard: item.isWhiteboard,
                filePath: docPath,
                audioFolderPrefix: audioPrefix
            ))
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let collectionManifest = MarkBackupCollectionManifest(
            format: format.rawValue,
            folders: folders,
            entries: manifestEntries
        )
        let manifestData = try encoder.encode(collectionManifest)
        zipEntries.insert(AudioArchiveExporter.ZipEntry(fileName: "backup-manifest.json", data: manifestData), at: 0)

        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let tag = format == .mark ? "MARK" : "PDF"
        let outURL = fm.temporaryDirectory
            .appendingPathComponent("Markable-Backup-\(tag)-\(stamp.string(from: Date())).zip")
        try? fm.removeItem(at: outURL)
        try AudioArchiveExporter.writeZip(entries: zipEntries, to: outURL)
        return outURL
    }
}

// MARK: - DocumentStore `.mark` Import & Restore Extensions

extension DocumentStore {
    /// Imports a single `.mark` file into the library (restoring lossless vector ink, layers, PDF or infinite whiteboard).
    @discardableResult
    func importMarkArchive(from url: URL, targetFolder: String? = nil, audioFiles: [(name: String, data: Data)] = []) -> LibraryItem? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            errorMessage = "无法读取该 .mark 文件。"
            return nil
        }
        return importMarkArchiveData(data, fallbackTitle: url.deletingPathExtension().lastPathComponent,
                                     targetFolder: targetFolder, audioFiles: audioFiles)
    }

    @discardableResult
    func importMarkArchiveData(_ data: Data, fallbackTitle: String,
                               targetFolder: String? = nil, audioFiles: [(name: String, data: Data)] = []) -> LibraryItem? {
        do {
            let entries = try AudioArchiveExporter.readZip(data: data)
            guard let manifestData = entries["manifest.json"],
                  let inkData = entries["ink.json"] else {
                errorMessage = MarkArchiveService.ArchiveError.invalidMarkFile.localizedDescription
                return nil
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let manifest = try decoder.decode(MarkArchiveManifest.self, from: manifestData)
            let ink = try JSONDecoder().decode(DocumentInkData.self, from: inkData)

            let resolvedFolder = targetFolder ?? manifest.item.folder
            let folder = resolvedFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未分类" : resolvedFolder
            var item = manifest.item
            item.id = UUID()
            item.folder = folder
            item.deletedAt = nil
            item.modifiedAt = Date()
            if item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                item.title = fallbackTitle
            }

            let fm = FileManager.default
            let dir = folderURL(for: item)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)

            if !item.isWhiteboard {
                if let pdfData = entries["document.pdf"], let pdf = PDFDocument(data: pdfData), pdf.pageCount > 0 {
                    try pdfData.write(to: pdfURL(for: item), options: .atomic)
                    item.pageCount = pdf.pageCount
                } else {
                    let blank = Self.blankPDFData(pageSize: CGSize(width: 595, height: 842), pages: max(1, item.pageCount))
                    try blank.write(to: pdfURL(for: item), options: .atomic)
                }
            } else {
                item.pageCount = 1
            }

            try saveInk(ink, for: item)

            if !audioFiles.isEmpty {
                let audioDir = audioFolderURL(for: item)
                try fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
                for file in audioFiles {
                    let base = (file.name as NSString).lastPathComponent
                    guard !base.isEmpty else { continue }
                    try? file.data.write(to: audioDir.appendingPathComponent(base), options: .atomic)
                }
            }

            addFolder(folder)
            registerImportedItem(item)
            return item
        } catch {
            errorMessage = "导入 .mark 文件失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// Imports either a single `.mark` file OR a `Markable-Backup-*.zip` collection (`.mark` + audio folders, or `.pdf` backups).
    func importMarkOrBackupArchive(from url: URL) -> (notes: Int, audios: Int, lastItem: LibraryItem?) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.lowercased()
        if ext == "mark" {
            let imported = importMarkArchive(from: url)
            return (imported != nil ? 1 : 0, 0, imported)
        }
        guard let entries = try? AudioArchiveExporter.readZip(from: url) else {
            errorMessage = "无法解压备份文件。"
            return (0, 0, nil)
        }
        // Single `.mark` saved with `.zip` extension
        if entries["manifest.json"] != nil && entries["ink.json"] != nil,
           let raw = try? Data(contentsOf: url) {
            let imported = importMarkArchiveData(raw, fallbackTitle: url.deletingPathExtension().lastPathComponent)
            return (imported != nil ? 1 : 0, 0, imported)
        }

        var notesCount = 0
        var audioCount = 0
        var lastItem: LibraryItem?

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let colData = entries["backup-manifest.json"],
           let collection = try? decoder.decode(MarkBackupCollectionManifest.self, from: colData) {
            for f in collection.folders { addFolder(f) }
            for entry in collection.entries {
                guard let fileData = entries[entry.filePath] else { continue }
                var pairedAudio: [(name: String, data: Data)] = []
                if let prefix = entry.audioFolderPrefix {
                    pairedAudio = entries
                        .filter { $0.key.hasPrefix(prefix) }
                        .map { (name: $0.key, data: $0.value) }
                }
                if entry.filePath.lowercased().hasSuffix(".mark") {
                    if let imported = importMarkArchiveData(fileData, fallbackTitle: entry.title,
                                                            targetFolder: entry.folder, audioFiles: pairedAudio) {
                        notesCount += 1
                        if !pairedAudio.isEmpty { audioCount += 1 }
                        lastItem = imported
                    }
                } else if entry.filePath.lowercased().hasSuffix(".pdf") {
                    let tempPDF = FileManager.default.temporaryDirectory.appendingPathComponent("\(MarkArchiveService.safeFilename(entry.title)).pdf")
                    try? fileData.write(to: tempPDF, options: .atomic)
                    if let imported = importPDF(from: tempPDF, folder: entry.folder) {
                        if !pairedAudio.isEmpty {
                            let audioDir = audioFolderURL(for: imported)
                            try? FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
                            for f in pairedAudio {
                                let base = (f.name as NSString).lastPathComponent
                                try? f.data.write(to: audioDir.appendingPathComponent(base), options: .atomic)
                            }
                            audioCount += 1
                        }
                        notesCount += 1
                        lastItem = imported
                    }
                    try? FileManager.default.removeItem(at: tempPDF)
                }
            }
            return (notesCount, audioCount, lastItem)
        }

        // Fallback: scan any `.mark` files (and sibling audio files in the same folder) inside an arbitrary ZIP
        for (path, markData) in entries.sorted(by: { $0.key < $1.key }) where path.lowercased().hasSuffix(".mark") {
            let parentDir = (path as NSString).deletingLastPathComponent
            let prefix = parentDir.isEmpty ? "" : (parentDir + "/")
            let siblingAudio = entries
                .filter { key, _ in
                    key.hasPrefix(prefix) && (key.lowercased().hasSuffix(".m4a") || key.lowercased().hasSuffix(".mp3"))
                }
                .map { (name: $0.key, data: $0.value) }
            let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            if let imported = importMarkArchiveData(markData, fallbackTitle: title, audioFiles: siblingAudio) {
                notesCount += 1
                if !siblingAudio.isEmpty { audioCount += 1 }
                lastItem = imported
            }
        }
        return (notesCount, audioCount, lastItem)
    }
}
