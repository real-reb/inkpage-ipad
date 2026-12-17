import Foundation
import UIKit
import SwiftUI

// MARK: - Tools

enum ToolKind: String, Codable, CaseIterable, Identifiable {
    case fountainPen   // 钢笔
    case ballpoint     // 圆珠笔
    case pencil        // 铅笔
    case highlighter   // 荧光笔
    case eraser        // 橡皮擦
    case lasso         // 套索选择
    case text          // 文本框
    case shape         // 形状
    case tape          // 胶带（遮盖/揭示）
    case hand          // 手型（滚动/缩放）

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fountainPen: return "钢笔"
        case .ballpoint: return "圆珠笔"
        case .pencil: return "铅笔"
        case .highlighter: return "荧光笔"
        case .eraser: return "橡皮擦"
        case .lasso: return "套索"
        case .text: return "文本"
        case .shape: return "形状"
        case .tape: return "胶带"
        case .hand: return "手型"
        }
    }

    var systemImage: String {
        switch self {
        case .fountainPen: return "scribble.variable"
        case .ballpoint: return "pencil.tip"
        case .pencil: return "pencil"
        case .highlighter: return "highlighter"
        case .eraser: return "eraser"
        case .lasso: return "lasso"
        case .text: return "textformat"
        case .shape: return "square.on.circle"
        case .tape: return "bandage"
        case .hand: return "hand.draw"
        }
    }

    var isDrawingTool: Bool {
        switch self {
        case .fountainPen, .ballpoint, .pencil, .highlighter: return true
        default: return false
        }
    }

    /// Tools that use the color palette + width slider in the toolbox.
    var usesColorAndWidth: Bool {
        isDrawingTool || self == .shape || self == .tape || self == .text
    }

    var widthRange: ClosedRange<Double> {
        switch self {
        case .fountainPen: return 0.5...8
        case .ballpoint: return 0.5...6
        case .pencil: return 1...12
        case .highlighter: return 4...40
        case .eraser: return 4...60
        case .shape: return 0.5...10
        case .tape: return 10...60
        case .text: return 10...48
        case .lasso, .hand: return 1...1
        }
    }

    var defaultWidth: Double {
        switch self {
        case .fountainPen: return 2.2
        case .ballpoint: return 1.8
        case .pencil: return 3.0
        case .highlighter: return 14
        case .eraser: return 18
        case .shape: return 2.5
        case .tape: return 28
        case .text: return 18
        case .lasso, .hand: return 1
        }
    }

    var defaultColorHex: String {
        switch self {
        case .fountainPen: return "#1C1C1E"
        case .ballpoint: return "#0A5CFF"
        case .pencil: return "#3A3A3C"
        case .highlighter: return "#FFD60A"
        case .shape: return "#FF3B30"
        case .tape: return "#FFCC99"
        case .text: return "#1C1C1E"
        case .eraser, .lasso, .hand: return "#000000"
        }
    }
}

enum EraserMode: String, Codable, CaseIterable, Identifiable {
    case whole    // 整笔擦除
    case partial  // 局部擦除
    var id: String { rawValue }
    var title: String { self == .whole ? "整笔" : "局部" }
}

enum PageTemplate: String, Codable, CaseIterable, Identifiable {
    case none, lined, grid, dotted
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "空白"
        case .lined: return "横线"
        case .grid: return "方格"
        case .dotted: return "点阵"
        }
    }
}

enum ShapeKind: String, Codable, CaseIterable, Identifiable {
    case line, arrow, rectangle, ellipse, triangle
    var id: String { rawValue }
    var title: String {
        switch self {
        case .line: return "直线"
        case .arrow: return "箭头"
        case .rectangle: return "矩形"
        case .ellipse: return "椭圆"
        case .triangle: return "三角"
        }
    }
    var systemImage: String {
        switch self {
        case .line: return "line.diagonal"
        case .arrow: return "arrow.up.right"
        case .rectangle: return "rectangle"
        case .ellipse: return "oval"
        case .triangle: return "triangle"
        }
    }
}

// MARK: - Stroke data (vector ink, stored per page in PDF points)

struct InkPoint: Codable, Equatable {
    var x: Double
    var y: Double
    var pressure: Double   // 0...1
    var altitude: Double   // radians, 0 = flat, π/2 = upright
    var azimuth: Double    // radians
    var time: Double       // seconds since stroke start

    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

struct InkStroke: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var tool: ToolKind
    var colorHex: String
    var baseWidth: Double
    var pressureSensitivity: Double  // 0...1 snapshot at draw time
    var nibAngleDegrees: Double
    var tipSharpness: Double         // 0...1
    var velocityThinning: Bool
    var points: [InkPoint]
    var createdAt: Date = Date()
    var layerID: UUID?
    var tiltShading: Bool?
    var minWidthFactor: Double?
}

struct TextAnnotation: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var text: String
    var x: Double
    var y: Double
    var width: Double = 260
    var fontSize: Double = 18
    var colorHex: String = "#1C1C1E"
    var bold: Bool = false
    var layerID: UUID?
}

struct ImageAnnotation: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    /// JPEG data, base64. Kept in the ink sidecar so export/backup is one file.
    var imageBase64: String
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var layerID: UUID?
}

struct TapeAnnotation: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var points: [InkPoint]
    var width: Double = 28
    var colorHex: String = "#FFCC99"
    var revealed: Bool = false
    var layerID: UUID?
}

/// One drawing layer (Freenotes-style). Content references a layer by ID;
/// nil means the bottom layer. Layers render bottom-to-top in array order.
struct InkLayer: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var visible: Bool = true
    var locked: Bool = false
    var opacity: Double = 1
}

/// Everything drawn on one page.
struct PageContent: Equatable {
    var strokes: [InkStroke] = []
    var texts: [TextAnnotation] = []
    var images: [ImageAnnotation] = []
    var tapes: [TapeAnnotation] = []
    var isEmpty: Bool { strokes.isEmpty && texts.isEmpty && images.isEmpty && tapes.isEmpty }
}

struct PageBookmark: Codable, Equatable, Identifiable {
    var id = UUID()
    var page: Int
    var title: String
    var colorHex: String = "#FF9500"
}

struct OutlineItem: Codable, Equatable, Identifiable {
    var id = UUID()
    var page: Int
    var title: String
    var level: Int = 0
}

struct DocumentInkData: Codable, Equatable {
    var version: Int = 2
    var template: PageTemplate = .none
    /// Keyed by page index as string for stable JSON.
    var pages: [String: [InkStroke]] = [:]
    var textPages: [String: [TextAnnotation]] = [:]
    var imagePages: [String: [ImageAnnotation]] = [:]
    var tapePages: [String: [TapeAnnotation]] = [:]
    var layers: [InkLayer] = [InkLayer(name: "图层 1")]
    var activeLayerID: UUID?
    var bookmarks: [PageBookmark] = []
    var outline: [OutlineItem] = []

    init() {}

    init(template: PageTemplate) {
        self.template = template
    }

    private enum CodingKeys: String, CodingKey {
        case version, template, pages, textPages, imagePages, tapePages, layers, activeLayerID, bookmarks, outline
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        template = try container.decodeIfPresent(PageTemplate.self, forKey: .template) ?? .none
        pages = try container.decodeIfPresent([String: [InkStroke]].self, forKey: .pages) ?? [:]
        textPages = try container.decodeIfPresent([String: [TextAnnotation]].self, forKey: .textPages) ?? [:]
        imagePages = try container.decodeIfPresent([String: [ImageAnnotation]].self, forKey: .imagePages) ?? [:]
        tapePages = try container.decodeIfPresent([String: [TapeAnnotation]].self, forKey: .tapePages) ?? [:]
        layers = try container.decodeIfPresent([InkLayer].self, forKey: .layers)
            ?? [InkLayer(name: "图层 1")]
        if layers.isEmpty { layers = [InkLayer(name: "图层 1")] }
        activeLayerID = try container.decodeIfPresent(UUID.self, forKey: .activeLayerID)
        bookmarks = try container.decodeIfPresent([PageBookmark].self, forKey: .bookmarks) ?? []
        outline = try container.decodeIfPresent([OutlineItem].self, forKey: .outline) ?? []
    }

    var activeLayer: InkLayer {
        layers.first { $0.id == activeLayerID } ?? layers.last ?? InkLayer(name: "图层 1")
    }

    func layer(for id: UUID?) -> InkLayer? {
        guard let id else { return layers.first }
        return layers.first { $0.id == id } ?? layers.first
    }

    func isEditable(layerID: UUID?) -> Bool {
        guard let layer = layer(for: layerID) else { return true }
        return layer.visible && !layer.locked
    }

    func strokes(for page: Int) -> [InkStroke] { pages[String(page)] ?? [] }
    func texts(for page: Int) -> [TextAnnotation] { textPages[String(page)] ?? [] }
    func images(for page: Int) -> [ImageAnnotation] { imagePages[String(page)] ?? [] }
    func tapes(for page: Int) -> [TapeAnnotation] { tapePages[String(page)] ?? [] }

    func content(for page: Int) -> PageContent {
        PageContent(strokes: strokes(for: page), texts: texts(for: page),
                    images: images(for: page), tapes: tapes(for: page))
    }

    mutating func setStrokes(_ strokes: [InkStroke], for page: Int) {
        if strokes.isEmpty { pages.removeValue(forKey: String(page)) }
        else { pages[String(page)] = strokes }
    }

    mutating func setContent(_ content: PageContent, for page: Int) {
        setStrokes(content.strokes, for: page)
        if content.texts.isEmpty { textPages.removeValue(forKey: String(page)) }
        else { textPages[String(page)] = content.texts }
        if content.images.isEmpty { imagePages.removeValue(forKey: String(page)) }
        else { imagePages[String(page)] = content.images }
        if content.tapes.isEmpty { tapePages.removeValue(forKey: String(page)) }
        else { tapePages[String(page)] = content.tapes }
    }

    private static func shifted<T>(_ dict: [String: [T]], insertAt index: Int) -> [String: [T]] {
        var result: [String: [T]] = [:]
        for (key, value) in dict {
            guard let page = Int(key) else { continue }
            result[String(page >= index ? page + 1 : page)] = value
        }
        return result
    }

    private static func shifted<T>(_ dict: [String: [T]], removeAt index: Int) -> [String: [T]] {
        var result: [String: [T]] = [:]
        for (key, value) in dict {
            guard let page = Int(key), page != index else { continue }
            result[String(page > index ? page - 1 : page)] = value
        }
        return result
    }

    mutating func insertPage(at index: Int) {
        pages = Self.shifted(pages, insertAt: index)
        textPages = Self.shifted(textPages, insertAt: index)
        imagePages = Self.shifted(imagePages, insertAt: index)
        tapePages = Self.shifted(tapePages, insertAt: index)
        bookmarks = bookmarks.map { var b = $0; if b.page >= index { b.page += 1 }; return b }
        outline = outline.map { var o = $0; if o.page >= index { o.page += 1 }; return o }
    }

    mutating func removePage(at index: Int) {
        pages = Self.shifted(pages, removeAt: index)
        textPages = Self.shifted(textPages, removeAt: index)
        imagePages = Self.shifted(imagePages, removeAt: index)
        tapePages = Self.shifted(tapePages, removeAt: index)
        bookmarks = bookmarks.filter { $0.page != index }
            .map { var b = $0; if b.page > index { b.page -= 1 }; return b }
        outline = outline.filter { $0.page != index }
            .map { var o = $0; if o.page > index { o.page -= 1 }; return o }
    }

    /// Copies page content (new IDs) into `destination`, shifting later pages.
    mutating func duplicatePage(from source: Int, to destination: Int) {
        let content = content(for: source)
        insertPage(at: destination)
        var copy = content
        copy.strokes = content.strokes.map { var s = $0; s.id = UUID(); return s }
        copy.texts = content.texts.map { var t = $0; t.id = UUID(); return t }
        copy.images = content.images.map { var i = $0; i.id = UUID(); return i }
        copy.tapes = content.tapes.map { var t = $0; t.id = UUID(); return t }
        setContent(copy, for: destination)
    }
}

// MARK: - Tool settings & favorites

struct FavoritePreset: Codable, Equatable {
    var tool: ToolKind
    var colorHex: String
    var width: Double
}

struct ToolSettings: Codable, Equatable {
    var selectedTool: ToolKind = .fountainPen
    var colors: [String: String] = [:]
    var widths: [String: Double] = [:]
    var stabilization: Double = 0.35       // 0...1, One Euro smoothing strength
    var pressureSensitivity: Double = 0.55 // 0...1
    var nibAngleDegrees: Double = 45
    var tipSharpness: Double = 0.6
    var velocityThinning: Bool = true
    var eraserMode: EraserMode = .partial
    var eraserHighlighterOnly: Bool = false
    var fingerDrawing: Bool = false        // default: finger scrolls, pencil draws
    var shapeKind: ShapeKind = .rectangle
    var shapeSnapEnabled: Bool = true      // draw-and-hold shape recognition
    var textBold: Bool = false
    var favorites: [FavoritePreset?] = [nil, nil, nil]
    var tiltShading: Bool = true        // pencil tilt shading
    var minWidthFactor: Double = 0.25   // lightest-pressure width ratio
    var recentColors: [String] = []

    init() {}

    private enum CodingKeys: String, CodingKey {
        case selectedTool, colors, widths, stabilization, pressureSensitivity
        case nibAngleDegrees, tipSharpness, velocityThinning, eraserMode
        case eraserHighlighterOnly, fingerDrawing, shapeKind, shapeSnapEnabled
        case textBold, favorites, tiltShading, minWidthFactor, recentColors
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        selectedTool = try c.decodeIfPresent(ToolKind.self, forKey: .selectedTool) ?? .fountainPen
        colors = try c.decodeIfPresent([String: String].self, forKey: .colors) ?? [:]
        widths = try c.decodeIfPresent([String: Double].self, forKey: .widths) ?? [:]
        stabilization = try c.decodeIfPresent(Double.self, forKey: .stabilization) ?? 0.35
        pressureSensitivity = try c.decodeIfPresent(Double.self, forKey: .pressureSensitivity) ?? 0.55
        nibAngleDegrees = try c.decodeIfPresent(Double.self, forKey: .nibAngleDegrees) ?? 45
        tipSharpness = try c.decodeIfPresent(Double.self, forKey: .tipSharpness) ?? 0.6
        velocityThinning = try c.decodeIfPresent(Bool.self, forKey: .velocityThinning) ?? true
        eraserMode = try c.decodeIfPresent(EraserMode.self, forKey: .eraserMode) ?? .partial
        eraserHighlighterOnly = try c.decodeIfPresent(Bool.self, forKey: .eraserHighlighterOnly) ?? false
        fingerDrawing = try c.decodeIfPresent(Bool.self, forKey: .fingerDrawing) ?? false
        shapeKind = try c.decodeIfPresent(ShapeKind.self, forKey: .shapeKind) ?? .rectangle
        shapeSnapEnabled = try c.decodeIfPresent(Bool.self, forKey: .shapeSnapEnabled) ?? true
        textBold = try c.decodeIfPresent(Bool.self, forKey: .textBold) ?? false
        favorites = try c.decodeIfPresent([FavoritePreset?].self, forKey: .favorites) ?? [nil, nil, nil]
        tiltShading = try c.decodeIfPresent(Bool.self, forKey: .tiltShading) ?? true
        minWidthFactor = try c.decodeIfPresent(Double.self, forKey: .minWidthFactor) ?? 0.25
        recentColors = try c.decodeIfPresent([String].self, forKey: .recentColors) ?? []
    }

    func colorHex(for tool: ToolKind) -> String {
        colors[tool.rawValue] ?? tool.defaultColorHex
    }

    mutating func setColorHex(_ hex: String, for tool: ToolKind) {
        colors[tool.rawValue] = hex
    }

    func width(for tool: ToolKind) -> Double {
        widths[tool.rawValue] ?? tool.defaultWidth
    }

    mutating func setWidth(_ width: Double, for tool: ToolKind) {
        widths[tool.rawValue] = min(max(width, tool.widthRange.lowerBound), tool.widthRange.upperBound)
    }
}

// MARK: - Library item

struct LibraryItem: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var title: String
    var createdAt: Date = Date()
    var modifiedAt: Date = Date()
    var pageCount: Int = 1
    var isNotebook: Bool = false
    /// Subject folder path, e.g. "电机学/电机学II".
    var folder: String = "未分类"

    init(id: UUID = UUID(), title: String, createdAt: Date = Date(),
         modifiedAt: Date = Date(), pageCount: Int = 1,
         isNotebook: Bool = false, folder: String = "未分类") {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.pageCount = pageCount
        self.isNotebook = isNotebook
        self.folder = folder
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, modifiedAt, pageCount, isNotebook, folder
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "未命名"
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        modifiedAt = try container.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? Date()
        pageCount = try container.decodeIfPresent(Int.self, forKey: .pageCount) ?? 1
        isNotebook = try container.decodeIfPresent(Bool.self, forKey: .isNotebook) ?? false
        folder = try container.decodeIfPresent(String.self, forKey: .folder) ?? "未分类"
    }
}

// MARK: - Color helpers

extension UIColor {
    convenience init(hex: String) {
        var value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { value.removeFirst() }
        var rgb: UInt64 = 0
        Scanner(string: value).scanHexInt64(&rgb)
        let r = CGFloat((rgb >> 16) & 0xFF) / 255
        let g = CGFloat((rgb >> 8) & 0xFF) / 255
        let b = CGFloat(rgb & 0xFF) / 255
        self.init(red: r, green: g, blue: b, alpha: 1)
    }

    var hexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X",
                      Int(round(r * 255)), Int(round(g * 255)), Int(round(b * 255)))
    }
}

extension Color {
    init(hex: String) { self.init(UIColor(hex: hex)) }
    var hexString: String { UIColor(self).hexString }
}
