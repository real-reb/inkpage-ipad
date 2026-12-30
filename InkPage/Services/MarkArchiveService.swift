import Foundation
import os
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
    case ntb = "ntb"
    case pdf = "pdf"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .mark: return "Markable (.mark)"
        case .ntb: return "Notability (.ntb)"
        case .pdf: return "PDF (.pdf)"
        }
    }
    var shortLabel: String {
        switch self {
        case .mark: return ".mark"
        case .ntb: return ".ntb"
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
    /// 作者信息（明显水印）：旧归档缺失时解码用默认值，兼容打开。
    var author: String = AuthorInfo.author
    var copyright: String = AuthorInfo.copyright
    var repository: String = AuthorInfo.repository
    var authorFingerprint: String = AuthorInfo.fingerprint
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
    /// 作者信息（明显水印）：旧备份缺失时解码用默认值，兼容打开。
    var author: String = AuthorInfo.author
    var copyright: String = AuthorInfo.copyright
    var repository: String = AuthorInfo.repository
    var authorFingerprint: String = AuthorInfo.fingerprint
}

// MARK: - `.mark` Exporter & Importer

enum MarkArchiveService {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.lou.inkpage",
        category: "MarkBackup"
    )

    enum ArchiveError: LocalizedError {
        case invalidMarkFile
        case emptyBackup
        case incompleteBackup(
            expectedNotes: Int,
            packedNotes: Int,
            expectedAudios: Int,
            packedAudios: Int,
            failures: [String]
        )
        case invalidOutputArchive(reason: String)

        var errorDescription: String? {
            switch self {
            case .invalidMarkFile:
                return L10n("无法识别该 .mark 文件，可能已损坏或版本不兼容。")
            case .emptyBackup:
                return L10n("当前没有可备份的笔记或白板。")
            case .incompleteBackup(let expectedNotes, let packedNotes, let expectedAudios, let packedAudios, let failures):
                let audioDetail = expectedAudios > 0 ? L10nFormat("，录音 %d/%d 份", packedAudios, expectedAudios) : ""
                let sample = failures.prefix(3).joined(separator: "；")
                let more = failures.count > 3 ? L10nFormat(" 等共 %d 项错误", failures.count) : ""
                let suffix = sample.isEmpty ? "" : "（\(sample)\(more)）"
                return L10nFormat("备份不完整，已中止导出：成功打包笔记 %d/%d 份%@%@。", packedNotes, expectedNotes, audioDetail, suffix)
            case .invalidOutputArchive(let reason):
                return L10nFormat("备份文件校验失败：%@", L10n(reason))
            }
        }
    }

    /// Verifies that a generated ZIP archive exists, is readable, has non-zero size, and starts with a PKZIP header.
    @discardableResult
    static func verifyReadableNonEmptyZip(at url: URL) throws -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw ArchiveError.invalidOutputArchive(reason: "目标压缩包不存在")
        }
        guard fm.isReadableFile(atPath: url.path) else {
            throw ArchiveError.invalidOutputArchive(reason: "目标压缩包不可读取")
        }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw ArchiveError.invalidOutputArchive(reason: "目标压缩包大小为 0 字节")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let magic = try handle.read(upToCount: 4) ?? Data()
        guard magic.count >= 4, magic[0] == 0x50, magic[1] == 0x4B else {
            throw ArchiveError.invalidOutputArchive(reason: "文件头不是有效的 ZIP 格式")
        }
        return size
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
        var stampedInk = ink
        stampedInk.author = AuthorInfo.fileStamp
        let inkData = try JSONEncoder().encode(stampedInk)

        var entries: [AudioArchiveExporter.ZipEntry] = [
            AudioArchiveExporter.ZipEntry(fileName: "AUTHOR.txt", data: Data(AuthorInfo.authorFileContents.utf8), modifiedDate: item.modifiedAt),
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
        includeAudio: Bool = true,
        itemsSnapshot: [LibraryItem]? = nil,
        foldersSnapshot: [String]? = nil
    ) throws -> URL {
        let items = itemsSnapshot ?? store.items
        guard !items.isEmpty else { throw ArchiveError.emptyBackup }
        let folders = foldersSnapshot ?? store.folders
        let fm = FileManager.default

        let expectedNotes = items.count
        var expectedAudios = 0
        var packedNotes = 0
        var packedAudios = 0
        var failures: [String] = []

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
            let bundleAudioFolder = format != .ntb && includeAudio && !audioURLs.isEmpty
            if bundleAudioFolder {
                expectedAudios += audioURLs.count
            }

            let docExt: String = {
                switch format {
                case .mark: return "mark"
                case .ntb: return "ntb"
                case .pdf: return "pdf"
                }
            }()
            let payload: Data
            if format == .mark {
                let pdfData: Data?
                if item.isWhiteboard {
                    pdfData = nil
                } else {
                    let pdfURL = store.pdfURL(for: item)
                    if fm.fileExists(atPath: pdfURL.path) {
                        do {
                            pdfData = try Data(contentsOf: pdfURL)
                        } catch {
                            let msg = "笔记《\(item.title)》PDF 读取失败: \(error.localizedDescription)"
                            logger.error("\(msg, privacy: .public)")
                            failures.append(msg)
                            continue
                        }
                    } else {
                        pdfData = nil
                    }
                }
                do {
                    payload = try buildMarkData(item: item, ink: ink, pdfData: pdfData, hasAudio: !audioURLs.isEmpty)
                } catch {
                    let msg = "笔记《\(item.title)》构建 .mark 失败: \(error.localizedDescription)"
                    logger.error("\(msg, privacy: .public)")
                    failures.append(msg)
                    continue
                }
            } else if format == .ntb {
                let pdfData = item.isWhiteboard ? nil : (try? Data(contentsOf: store.pdfURL(for: item)))
                do {
                    payload = try NTBArchiveService.buildNTBData(
                        item: item,
                        ink: ink,
                        store: store,
                        pdfData: pdfData,
                        audioURLs: includeAudio ? audioURLs : [],
                        includeNotes: true,
                        includeTape: true,
                        includeBackground: true
                    )
                } catch {
                    let msg = "笔记《\(item.title)》构建 .ntb 失败: \(error.localizedDescription)"
                    logger.error("\(msg, privacy: .public)")
                    failures.append(msg)
                    continue
                }
            } else {
                guard let pdfURL = store.exportFlattenedPDF(item: item, ink: ink) else {
                    let msg = "笔记《\(item.title)》导出 PDF 失败"
                    logger.error("\(msg, privacy: .public)")
                    failures.append(msg)
                    continue
                }
                defer { try? fm.removeItem(at: pdfURL) }
                do {
                    payload = try Data(contentsOf: pdfURL)
                } catch {
                    let msg = "笔记《\(item.title)》读取导出 PDF 失败: \(error.localizedDescription)"
                    logger.error("\(msg, privacy: .public)")
                    failures.append(msg)
                    continue
                }
            }

            guard !payload.isEmpty else {
                let msg = "笔记《\(item.title)》生成内容为空"
                logger.error("\(msg, privacy: .public)")
                failures.append(msg)
                continue
            }

            let docPath: String
            var audioPrefix: String? = nil
            if bundleAudioFolder {
                // Place `.mark` (or `.pdf`) and all recordings together inside `<folder>/<Title>/`!
                let noteDir = "\(folderPrefix)/\(uniqueName)"
                docPath = "\(noteDir)/\(uniqueName).\(docExt)"
                audioPrefix = "\(noteDir)/录音/"
                zipEntries.append(AudioArchiveExporter.ZipEntry(fileName: docPath, data: payload, modifiedDate: item.modifiedAt))
                for m4aURL in audioURLs {
                    do {
                        let rawAudio = try Data(contentsOf: m4aURL)
                        guard !rawAudio.isEmpty else {
                            let msg = "录音《\(item.title)/\(m4aURL.lastPathComponent)》内容为空"
                            logger.error("\(msg, privacy: .public)")
                            failures.append(msg)
                            continue
                        }
                        zipEntries.append(AudioArchiveExporter.ZipEntry(
                            fileName: "\(noteDir)/录音/\(m4aURL.lastPathComponent)",
                            data: rawAudio,
                            modifiedDate: item.modifiedAt
                        ))
                        packedAudios += 1
                    } catch {
                        let msg = "录音《\(item.title)/\(m4aURL.lastPathComponent)》读取失败: \(error.localizedDescription)"
                        logger.error("\(msg, privacy: .public)")
                        failures.append(msg)
                    }
                }
            } else {
                docPath = "\(folderPrefix)/\(uniqueName).\(docExt)"
                zipEntries.append(AudioArchiveExporter.ZipEntry(fileName: docPath, data: payload, modifiedDate: item.modifiedAt))
            }

            packedNotes += 1
            manifestEntries.append(MarkBackupCollectionManifest.Entry(
                noteID: item.id,
                title: item.title,
                folder: item.folder,
                isWhiteboard: item.isWhiteboard,
                filePath: docPath,
                audioFolderPrefix: audioPrefix
            ))
        }

        guard failures.isEmpty,
              packedNotes == expectedNotes,
              packedAudios == expectedAudios,
              manifestEntries.count == expectedNotes else {
            logger.error("Backup aborted due to mismatch: notes=\(packedNotes)/\(expectedNotes), audios=\(packedAudios)/\(expectedAudios), failures=\(failures.count)")
            throw ArchiveError.incompleteBackup(
                expectedNotes: expectedNotes,
                packedNotes: packedNotes,
                expectedAudios: expectedAudios,
                packedAudios: packedAudios,
                failures: failures
            )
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
        zipEntries.insert(AudioArchiveExporter.ZipEntry(
            fileName: "AUTHOR.txt", data: Data(AuthorInfo.authorFileContents.utf8)), at: 0)

        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let tag: String = {
            switch format {
            case .mark: return "MARK"
            case .ntb: return "NTB"
            case .pdf: return "PDF"
            }
        }()
        let uniqueID = UUID().uuidString.prefix(8)
        let outURL = fm.temporaryDirectory
            .appendingPathComponent("Markable-Backup-\(tag)-\(stamp.string(from: Date()))-\(uniqueID).zip")
        try AudioArchiveExporter.writeZip(entries: zipEntries, to: outURL)
        let byteSize = try verifyReadableNonEmptyZip(at: outURL)
        logger.info("Backup archive verified: path=\(outURL.lastPathComponent, privacy: .public), size=\(byteSize)B, notes=\(packedNotes)/\(expectedNotes), audios=\(packedAudios)/\(expectedAudios)")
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
            errorMessage = L10n("无法读取该 .mark 文件。")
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
            errorMessage = L10nFormat("导入 .mark 文件失败：%@", error.localizedDescription)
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
        if ext == "ntb" {
            let imported = importNTBArchive(from: url)
            let hasAudio = imported.map { !audioRecordingFiles(for: $0).isEmpty } ?? false
            return (imported != nil ? 1 : 0, hasAudio ? 1 : 0, imported)
        }
        guard let entries = try? AudioArchiveExporter.readZip(from: url) else {
            errorMessage = L10n("无法解压备份文件。")
            return (0, 0, nil)
        }
        // Single `.ntb` saved with `.zip` extension
        if entries["noteBundle"] != nil, let raw = try? Data(contentsOf: url) {
            let imported = importNTBArchiveData(raw, fallbackTitle: url.deletingPathExtension().lastPathComponent)
            let hasAudio = imported.map { !audioRecordingFiles(for: $0).isEmpty } ?? false
            return (imported != nil ? 1 : 0, hasAudio ? 1 : 0, imported)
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
                } else if entry.filePath.lowercased().hasSuffix(".ntb") {
                    if let imported = importNTBArchiveData(fileData, fallbackTitle: entry.title,
                                                           targetFolder: entry.folder) {
                        notesCount += 1
                        if !audioRecordingFiles(for: imported).isEmpty { audioCount += 1 }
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

        // Fallback: scan any `.mark` or `.ntb` files inside an arbitrary ZIP
        for (path, ntbData) in entries.sorted(by: { $0.key < $1.key }) where path.lowercased().hasSuffix(".ntb") {
            let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            if let imported = importNTBArchiveData(ntbData, fallbackTitle: title) {
                notesCount += 1
                if !audioRecordingFiles(for: imported).isEmpty { audioCount += 1 }
                lastItem = imported
            }
        }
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
