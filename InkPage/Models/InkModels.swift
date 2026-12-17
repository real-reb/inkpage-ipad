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
    case hand          // 手型（滚动/缩放）

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fountainPen: return "钢笔"
        case .ballpoint: return "圆珠笔"
        case .pencil: return "铅笔"
        case .highlighter: return "荧光笔"
        case .eraser: return "橡皮擦"
        case .hand: return "手型"
        }
    }

    var systemImage: String {
        switch self {
        case .fountainPen: return "pen.nib"
        case .ballpoint: return "pencil.tip"
        case .pencil: return "pencil"
        case .highlighter: return "highlighter"
        case .eraser: return "eraser"
        case .hand: return "hand.draw"
        }
    }

    var isDrawingTool: Bool { self != .hand && self != .eraser }

    var widthRange: ClosedRange<Double> {
        switch self {
        case .fountainPen: return 0.5...8
        case .ballpoint: return 0.5...6
        case .pencil: return 1...12
        case .highlighter: return 4...40
        case .eraser: return 4...60
        case .hand: return 1...1
        }
    }

    var defaultWidth: Double {
        switch self {
        case .fountainPen: return 2.2
        case .ballpoint: return 1.8
        case .pencil: return 3.0
        case .highlighter: return 14
        case .eraser: return 18
        case .hand: return 1
        }
    }

    var defaultColorHex: String {
        switch self {
        case .fountainPen: return "#1C1C1E"
        case .ballpoint: return "#0A5CFF"
        case .pencil: return "#3A3A3C"
        case .highlighter: return "#FFD60A"
        case .eraser, .hand: return "#000000"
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
}

struct DocumentInkData: Codable, Equatable {
    var version: Int = 1
    var template: PageTemplate = .none
    /// Keyed by page index as string for stable JSON.
    var pages: [String: [InkStroke]] = [:]

    func strokes(for page: Int) -> [InkStroke] { pages[String(page)] ?? [] }

    mutating func setStrokes(_ strokes: [InkStroke], for page: Int) {
        if strokes.isEmpty {
            pages.removeValue(forKey: String(page))
        } else {
            pages[String(page)] = strokes
        }
    }

    /// Shift page keys when a page is inserted at `index`.
    mutating func insertPage(at index: Int) {
        var shifted: [String: [InkStroke]] = [:]
        for (key, value) in pages {
            guard let page = Int(key) else { continue }
            shifted[String(page >= index ? page + 1 : page)] = value
        }
        pages = shifted
    }

    /// Shift page keys when the page at `index` is removed.
    mutating func removePage(at index: Int) {
        var shifted: [String: [InkStroke]] = [:]
        for (key, value) in pages {
            guard let page = Int(key), page != index else { continue }
            shifted[String(page > index ? page - 1 : page)] = value
        }
        pages = shifted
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
    var favorites: [FavoritePreset?] = [nil, nil, nil]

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
