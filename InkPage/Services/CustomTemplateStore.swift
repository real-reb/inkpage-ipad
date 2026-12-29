import CoreGraphics
import Foundation
import PDFKit
import UIKit

/// User-imported reusable PDF or image paper template.
struct CustomTemplateItem: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var fileName: String
    var isPDF: Bool
    var createdAt: Date = Date()
}

/// Manages imported PDF/Image custom paper templates and default paper styles (Noteful + GoodNotes style).
final class CustomTemplateStore: ObservableObject {
    static let shared = CustomTemplateStore()

    @Published private(set) var items: [CustomTemplateItem] = []

    private let folderURL: URL
    private let indexURL: URL
    private let pdfCache = NSCache<NSUUID, PDFDocument>()
    private let imageCache = NSCache<NSUUID, UIImage>()

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        folderURL = appSupport.appendingPathComponent("InkPage/CustomTemplates", isDirectory: true)
        indexURL = folderURL.appendingPathComponent("templates.json")
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        load()
    }

    func fileURL(for item: CustomTemplateItem) -> URL {
        folderURL.appendingPathComponent(item.fileName)
    }

    func item(for id: UUID?) -> CustomTemplateItem? {
        guard let id else { return nil }
        return items.first { $0.id == id }
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([CustomTemplateItem].self, from: data) else {
            items = []
            return
        }
        items = decoded.filter { FileManager.default.fileExists(atPath: fileURL(for: $0).path) }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    @discardableResult
    func importTemplate(from sourceURL: URL, name: String? = nil) throws -> CustomTemplateItem {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let ext = sourceURL.pathExtension.lowercased()
        let isPDF = (ext == "pdf")
        let id = UUID()
        let targetExt = isPDF ? "pdf" : (ext.isEmpty ? "png" : ext)
        let fileName = "\(id.uuidString).\(targetExt)"
        let destination = folderURL.appendingPathComponent(fileName)

        if isPDF {
            // Copy single-page or full PDF (rendering uses page 0 vector crisp!)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: sourceURL, to: destination)
        } else {
            let data = try Data(contentsOf: sourceURL)
            guard let img = UIImage(data: data), let png = img.pngData() else {
                throw NSError(domain: "CustomTemplateStore", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: L10n("无法读取该图片作为纸张模板")])
            }
            try png.write(to: destination, options: .atomic)
        }

        let cleanName = (name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? name!.trimmingCharacters(in: .whitespacesAndNewlines)
            : sourceURL.deletingPathExtension().lastPathComponent
        let item = CustomTemplateItem(id: id, name: cleanName.isEmpty ? L10n("自定义模板") : cleanName, fileName: fileName, isPDF: isPDF)
        DispatchQueue.main.async {
            self.items.insert(item, at: 0)
            self.save()
        }
        return item
    }

    @discardableResult
    func importImageTemplate(_ image: UIImage, name: String = L10n("相册模板")) throws -> CustomTemplateItem {
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let id = UUID()
        let fileName = "\(id.uuidString).png"
        let destination = folderURL.appendingPathComponent(fileName)
        guard let png = image.pngData() else {
            throw NSError(domain: "CustomTemplateStore", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: L10n("图片编码失败")])
        }
        try png.write(to: destination, options: .atomic)
        let item = CustomTemplateItem(id: id, name: name, fileName: fileName, isPDF: false)
        DispatchQueue.main.async {
            self.items.insert(item, at: 0)
            self.save()
        }
        return item
    }

    func rename(_ item: CustomTemplateItem, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].name = trimmed
        save()
    }

    func delete(_ item: CustomTemplateItem) {
        pdfCache.removeObject(forKey: item.id as NSUUID)
        imageCache.removeObject(forKey: item.id as NSUUID)
        try? FileManager.default.removeItem(at: fileURL(for: item))
        items.removeAll { $0.id == item.id }
        save()
    }

    /// Renders a custom PDF/Image template crisply into a top-left-origin CoreGraphics context.
    func drawTemplate(id: UUID, in rect: CGRect, context: CGContext) {
        guard let item = self.item(for: id) else { return }
        let url = fileURL(for: item)
        if item.isPDF {
            let doc: PDFDocument?
            if let cached = pdfCache.object(forKey: id as NSUUID) {
                doc = cached
            } else if let loaded = PDFDocument(url: url) {
                pdfCache.setObject(loaded, forKey: id as NSUUID)
                doc = loaded
            } else {
                doc = nil
            }
            guard let page = doc?.page(at: 0) else { return }
            let media = page.bounds(for: .mediaBox)
            guard media.width > 0, media.height > 0 else { return }
            let scale = min(rect.width / media.width, rect.height / media.height)
            let drawW = media.width * scale
            let drawH = media.height * scale
            let offsetX = rect.minX + (rect.width - drawW) * 0.5
            let offsetY = rect.minY + (rect.height - drawH) * 0.5

            context.saveGState()
            context.clip(to: rect)
            // Flip from top-left UIKit coordinates to bottom-left PDF coordinates
            context.translateBy(x: offsetX, y: offsetY + drawH)
            context.scaleBy(x: scale, y: -scale)
            context.translateBy(x: -media.minX, y: -media.minY)
            page.draw(with: .mediaBox, to: context)
            context.restoreGState()
        } else {
            let img: UIImage?
            if let cached = imageCache.object(forKey: id as NSUUID) {
                img = cached
            } else if let loaded = UIImage(contentsOfFile: url.path) {
                imageCache.setObject(loaded, forKey: id as NSUUID)
                img = loaded
            } else {
                img = nil
            }
            guard let cgImg = img?.cgImage, cgImg.width > 0, cgImg.height > 0 else { return }
            let iw = CGFloat(cgImg.width), ih = CGFloat(cgImg.height)
            let scale = min(rect.width / iw, rect.height / ih)
            let drawW = iw * scale, drawH = ih * scale
            let target = CGRect(
                x: rect.minX + (rect.width - drawW) * 0.5,
                y: rect.minY + (rect.height - drawH) * 0.5,
                width: drawW,
                height: drawH
            )
            context.saveGState()
            context.clip(to: rect)
            context.translateBy(x: target.minX, y: target.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(cgImg, in: CGRect(origin: .zero, size: target.size))
            context.restoreGState()
        }
    }

    // MARK: - Default Paper Style Preferences (Notes & Whiteboards)

    static func defaultPaperStyle(board: Bool) -> PaperStyle {
        let key = board ? "boardPaperStyleJSON" : "notePaperStyleJSON"
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(PaperStyle.self, from: data) {
            return decoded
        }
        let legacyKey = board ? "boardTemplate" : "noteTemplate"
        let tpl = PageTemplate(rawValue: UserDefaults.standard.string(forKey: legacyKey) ?? "")
            ?? (board ? .dotted : .lined)
        return PaperStyle(template: tpl, backgroundHex: "#FFFFFF", lineSpacing: 28.0)
    }

    static func saveDefaultPaperStyle(_ style: PaperStyle, board: Bool) {
        let key = board ? "boardPaperStyleJSON" : "notePaperStyleJSON"
        if let data = try? JSONEncoder().encode(style) {
            UserDefaults.standard.set(data, forKey: key)
        }
        UserDefaults.standard.set(style.template.rawValue, forKey: board ? "boardTemplate" : "noteTemplate")
    }
}
