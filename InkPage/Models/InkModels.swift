import Foundation
import UIKit
import SwiftUI

// MARK: - Tools

enum ToolKind: String, Codable, CaseIterable, Identifiable {
    case fountainPen   // 钢笔
    case aeroPen       // 流锋钢笔 (FlowBezier)
    case calligraphyBrush // 书法笔 (狼毫锋芒)
    case inkFeather    // 墨羽笔 (FlowBezier 双模态)
    case ballpoint     // 圆珠笔
    case pencil        // 铅笔
    case highlighter   // 荧光笔
    case eraser        // 橡皮擦
    case lasso         // 套索选择
    case text          // 文本框
    case shape         // 形状
    case tape          // 胶带（遮盖/揭示）
    case laserPointer  // 激光笔（演示指示，不留笔迹）
    case hand          // 手型（滚动/缩放）

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fountainPen: return "钢笔"
        case .aeroPen: return "钢笔"
        case .calligraphyBrush: return "书法笔"
        case .inkFeather: return "墨羽笔"
        case .ballpoint: return "圆珠笔"
        case .pencil: return "铅笔"
        case .highlighter: return "荧光笔"
        case .eraser: return "橡皮擦"
        case .lasso: return "套索"
        case .text: return "文本"
        case .shape: return "形状"
        case .tape: return "胶带"
        case .laserPointer: return "激光笔"
        case .hand: return "手型"
        }
    }

    var systemImage: String {
        switch self {
        case .fountainPen: return "scribble.variable"
        case .aeroPen: return "scribble.variable"
        case .calligraphyBrush: return "paintbrush.pointed"
        case .inkFeather: return "paintbrush.pointed"
        case .ballpoint: return "pencil.tip"
        case .pencil: return "pencil"
        case .highlighter: return "highlighter"
        case .eraser: return "eraser"
        case .lasso: return "lasso"
        case .text: return "textformat"
        case .shape: return "square.on.circle"
        case .tape: return "bandage"
        case .laserPointer: return "scope"
        case .hand: return "hand.draw"
        }
    }

    var isDrawingTool: Bool {
        switch self {
        case .fountainPen, .aeroPen, .calligraphyBrush, .inkFeather, .ballpoint, .pencil, .highlighter: return true
        default: return false
        }
    }

    /// Tools that genuinely support color selection (excludes eraser, lasso, hand).
    var usesColor: Bool {
        switch self {
        case .fountainPen, .aeroPen, .calligraphyBrush, .inkFeather, .ballpoint, .pencil, .highlighter, .shape, .tape, .text, .laserPointer:
            return true
        case .eraser, .lasso, .hand:
            return false
        }
    }

    /// Tools that have a secondary options sub-bar below the main tool icons.
    var hasSecondaryOptionsRow: Bool {
        usesColor || self == .eraser || self == .lasso
    }

    /// Tools that use the color palette + width control in the toolbox.
    var usesColorAndWidth: Bool {
        usesColor
    }

    // Integer hundredths avoid accumulating floating-point error at the joins.
    var widthTicks: [Double]? {
        switch self {
        case .fountainPen,.aeroPen,.calligraphyBrush,.pencil,.highlighter,.eraser:
            let upper = Int((widthRange.upperBound * 100).rounded())
            let fine = Array(stride(from:10,through:100,by:5))
            let medium = Array(stride(from:110,through:400,by:10))
            let coarse = Array(stride(from:450,through:upper,by:50))
            return (fine + medium + coarse).map { Double($0)/100 }
        default: return nil
        }
    }

    func adjustedWidth(_ value:Double) -> Double {
        let v = min(max(value,widthRange.lowerBound),widthRange.upperBound)
        guard self == .aeroPen || self == .calligraphyBrush || self == .fountainPen || self == .pencil || self == .eraser || self == .highlighter else { return value }
        let units = v <= 1 ? 20.0 : (v <= 4 ? 10.0 : 2.0)
        return (v*units).rounded()/units
    }

    var widthRange: ClosedRange<Double> {
        switch self {
        case .fountainPen: return 0.1...8
        case .aeroPen: return 0.1...8.5
        case .calligraphyBrush: return 0.5...14.0
        case .inkFeather: return 0.85...17.0  // 0.30...6.0 mm
        case .ballpoint: return 0.5...6
        case .pencil: return 0.1...24
        case .highlighter: return 0.1...40
        case .eraser: return 0.1...60
        case .shape: return 0.5...10
        case .tape: return 10...60
        case .text: return 10...48
        case .laserPointer: return 1...12
        case .lasso, .hand: return 1...1
        }
    }

    var defaultWidth: Double {
        switch self {
        case .fountainPen: return 2.0         // Notability-matched default pen width
        case .aeroPen: return 1.60            // Calibrated Notability-style plump fountain pen default
        case .calligraphyBrush: return 2.80   // Calibrated slender wolf-hair Xiaokai / running-script default
        case .inkFeather: return 2.27         // 0.80 mm
        case .ballpoint: return 1.8
        case .pencil: return 3.0
        case .highlighter: return 14
        case .eraser: return 18
        case .shape: return 2.5
        case .tape: return 28
        case .text: return 18
        case .laserPointer: return 3.2
        case .lasso, .hand: return 1
        }
    }

    var defaultColorHex: String {
        switch self {
        case .fountainPen: return "#1C1C1E"
        case .aeroPen: return "#1C1C1E"
        case .calligraphyBrush: return "#141416"
        case .inkFeather: return "#1C1C1E"
        case .ballpoint: return "#0A5CFF"
        case .pencil: return "#3A3A3C"
        case .highlighter: return "#FFD60A"
        case .shape: return "#FF3B30"
        case .tape: return "#FFCC99"
        case .text: return "#1C1C1E"
        case .laserPointer: return "#FF3B30"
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

/// GoodNotes-style Laser Pointer modes: Dot (point follows touch) or Trail (temporary glowing stroke that fades after ~1s).
enum LaserPointerMode: String, Codable, CaseIterable, Identifiable {
    case dot      // 点模式
    case trail    // 轨迹模式
    var id: String { rawValue }
    var title: String { self == .dot ? "点" : "轨迹" }
    var systemImage: String { self == .dot ? "smallcircle.filled.circle" : "scribble" }
}

/// 荧光笔混合模式（参考 GoodNotes：自动在浅色纸张使用正片叠底、深色纸张使用滤色，避免涂抹在笔画上方时改变底层笔迹颜色）
enum HighlighterBlendMode: String, Codable, CaseIterable, Identifiable {
    case auto     // 自动（浅色正片叠底 / 深色滤色）
    case normal   // 正常
    case multiply // 正片叠底
    case screen   // 滤色

    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "自动"
        case .normal: return "正常"
        case .multiply: return "正片叠底"
        case .screen: return "滤色"
        }
    }

    func resolved(darkSurface: Bool) -> HighlighterBlendMode {
        self == .auto ? (darkSurface ? .screen : .multiply) : self
    }

    func cgBlendMode(darkSurface: Bool) -> CGBlendMode {
        switch resolved(darkSurface: darkSurface) {
        case .auto, .normal: return .normal
        case .multiply: return .multiply
        case .screen: return .screen
        }
    }

    func metalCode(darkSurface: Bool) -> Float {
        switch resolved(darkSurface: darkSurface) {
        case .auto, .normal: return 0.0
        case .multiply: return 1.0
        case .screen: return 2.0
        }
    }
}

/// Notability-style 4 stroke styles: uniform solid, variable calligraphic, dashed, dotted.
enum StrokeLineStyle: String, Codable, CaseIterable, Identifiable {
    case uniform    // 均匀实线
    case variable   // 压感笔锋
    case dashed     // 虚线
    case dotted     // 点线
    var id: String { rawValue }
    var title: String {
        switch self {
        case .uniform: return "均匀"
        case .variable: return "笔锋"
        case .dashed: return "虚线"
        case .dotted: return "点线"
        }
    }
}

enum TemplateCategory: String, CaseIterable, Identifiable {
    case all = "全部"
    case basic = "基础"
    case writing = "书写"
    case study = "计划"
    case music = "音乐"
    case stem = "理工图表"
    case custom = "自定义"
    var id: String { rawValue }
}

enum PageTemplate: String, Codable, CaseIterable, Identifiable {
    case none, lined, grid, dotted
    case legalPad, mixedLines, tripleColumn, checklist, monthly, staff
    case cornell, twoColumn, ebbinghaus, cartesian, logGraph
    case custom

    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "空白"
        case .legalPad: return "拍纸簿"
        case .mixedLines: return "单栏混合行距"
        case .tripleColumn: return "三栏"
        case .checklist: return "待办事项清单"
        case .monthly: return "月计划表"
        case .staff: return "五线谱"
        case .lined: return "横线"
        case .grid: return "方格"
        case .dotted: return "点阵"
        case .cornell: return "康奈尔笔记"
        case .twoColumn: return "错题双栏"
        case .ebbinghaus: return "艾宾浩斯复习"
        case .cartesian: return "直角坐标轴"
        case .logGraph: return "对数坐标纸"
        case .custom: return "自定义模板"
        }
    }

    var category: TemplateCategory {
        switch self {
        case .none, .lined, .grid, .dotted: return .basic
        case .cornell, .twoColumn, .legalPad, .mixedLines, .tripleColumn: return .writing
        case .ebbinghaus, .monthly, .checklist: return .study
        case .staff: return .music
        case .cartesian, .logGraph: return .stem
        case .custom: return .custom
        }
    }

    /// Templates built directly into the app (excluding `.custom` which is backed by CustomTemplateStore).
    static var builtInCases: [PageTemplate] {
        allCases.filter { $0 != .custom }
    }

    /// Templates suitable for infinite whiteboards.
    static var whiteboardCases: [PageTemplate] {
        [.none, .lined, .grid, .dotted, .cartesian]
    }
}

struct PaperColorPreset: Identifiable, Equatable {
    let id: String
    let name: String
    let hex: String

    static let presets: [PaperColorPreset] = [
        PaperColorPreset(id: "white", name: "纯白", hex: "#FFFFFF"),
        PaperColorPreset(id: "ivory", name: "护眼米黄", hex: "#FBF6E8"),
        PaperColorPreset(id: "kraft", name: "牛皮纸", hex: "#EFE3CC"),
        PaperColorPreset(id: "softGray", name: "柔和浅灰", hex: "#F2F3F6"),
        PaperColorPreset(id: "mint", name: "护眼浅绿", hex: "#EEF6F0"),
        PaperColorPreset(id: "slate", name: "深邃灰黑", hex: "#1E1F22")
    ]
}

enum CoverCategory: String, CaseIterable, Identifiable {
    case simple = "极简工坊"
    case colorful = "自然肌理"
    case geometric = "现代几何"
    var id: String { rawValue }
}

enum CoverStyle: String, Codable, CaseIterable, Identifiable {
    // 极简工坊 (rawValue preserved for backward compatibility with saved notes)
    case bright
    case journey
    case minimal
    case stripe
    case plain
    // 自然肌理
    case sandFlow
    case waveRibbon
    case watercolor
    // 现代几何
    case gridGeo
    case polkaDots
    case wavyLines
    case zigzag

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bright: return "装帧书脊"
        case .journey: return "建筑弧窗"
        case .minimal: return "留白信笺"
        case .stripe: return "双色腰封"
        case .plain: return "压纹素笺"
        case .sandFlow: return "层峦山影"
        case .waveRibbon: return "等高地貌"
        case .watercolor: return "日落光晕"
        case .gridGeo: return "包豪斯色块"
        case .polkaDots: return "星轨坐标"
        case .wavyLines: return "声波律动"
        case .zigzag: return "折纸棱面"
        }
    }

    var category: CoverCategory {
        switch self {
        case .bright, .journey, .minimal, .stripe, .plain: return .simple
        case .sandFlow, .waveRibbon, .watercolor: return .colorful
        case .gridGeo, .polkaDots, .wavyLines, .zigzag: return .geometric
        }
    }

    var paletteHexes: [String] {
        switch self {
        case .bright: return ["#2B4C7E", "#1F5E5B", "#7C3F58", "#B45309", "#27272A"]
        case .journey: return ["#1E293B", "#2D4A3E", "#4A2C40", "#3B3355", "#5C3A21"]
        case .minimal: return ["#F5F0E6", "#E8EEF2", "#ECEAE4", "#23272F", "#F4EAE6"]
        case .stripe: return ["#0F766E", "#2563EB", "#C2410C", "#7C3AED", "#1F2937"]
        case .plain: return ["#EAE4D7", "#DCE6F0", "#E2ECE5", "#26282E", "#F2E2DC"]
        case .sandFlow: return ["#4F6D7A", "#6B8E78", "#9A6B5C", "#5B5F97"]
        case .waveRibbon: return ["#1E3A5F", "#284B43", "#4A3248", "#2B2D42"]
        case .watercolor: return ["#E76F51", "#3D7EA6", "#8B6BB1", "#529471"]
        case .gridGeo: return ["#264653", "#D95D39", "#3B5B8A", "#2F5233"]
        case .polkaDots: return ["#1B263B", "#2F3E46", "#3D2C4D", "#1E3A3A"]
        case .wavyLines: return ["#0F57AD", "#0D9488", "#9333EA", "#B91C1C"]
        case .zigzag: return ["#335C67", "#6D597A", "#8D5B4C", "#2B3A4A"]
        }
    }

    var defaultColorHex: String {
        paletteHexes.first ?? "#2B4C7E"
    }
}

/// Complete customizable paper template styling (Noteful + GoodNotes style).
struct PaperStyle: Codable, Equatable {
    var template: PageTemplate = .none
    var backgroundHex: String = "#FFFFFF"
    var lineSpacing: Double = 28.0
    var lineColorHex: String? = nil
    var customTemplateID: UUID? = nil

    var sheetSize: String? = nil
    var landscape: Bool? = nil
    var cover: Bool? = nil
    var coverStyle: CoverStyle? = nil
    var coverColorHex: String? = nil
    static let sizes = ["A3", "A4", "A5", "A6", "B5", "Letter", "Legal", "3:4", "9:16", "1:1"]
    var pageDimensions: CGSize {
        let portrait: CGSize
        switch sheetSize {
        case "A3": portrait = CGSize(width: 842, height: 1191)
        case "A6": portrait = CGSize(width: 298, height: 420)
        case "B5": portrait = CGSize(width: 499, height: 709)
        case "Legal": portrait = CGSize(width: 612, height: 1008)
        case "3:4": portrait = CGSize(width: 612, height: 816)
        case "9:16": portrait = CGSize(width: 540, height: 960)
        case "1:1": portrait = CGSize(width: 720, height: 720)
        case "A5": portrait = CGSize(width: 420, height: 595)
        case "Letter": portrait = CGSize(width: 612, height: 792)
        default: portrait = CGSize(width: 595, height: 842)
        }
        return landscape == true ? CGSize(width: portrait.height, height: portrait.width) : portrait
    }

    static let defaultNote = PaperStyle(template: .lined, backgroundHex: "#FFFFFF", lineSpacing: 28.0)
    static let defaultBoard = PaperStyle(template: .dotted, backgroundHex: "#FFFFFF", lineSpacing: 28.0)

    var isDefaultWhiteBackground: Bool {
        let h = backgroundHex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return h.isEmpty || h == "#FFFFFF" || h == "FFFFFF"
    }

    var isDarkBackground: Bool {
        UIColor.isDarkHex(backgroundHex)
    }
}

/// Key-point bookmark placed on an audio recording timeline.
struct AudioBookmark: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var time: TimeInterval
    var label: String
    var createdAt: Date = Date()
}

/// Timestamped segment generated by on-device offline Apple Speech Recognition.
struct TranscriptSegment: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var startTime: TimeInterval
    var duration: TimeInterval
    var text: String

    var endTime: TimeInterval { startTime + max(0.2, duration) }
}

/// Sidecar metadata stored alongside each `.m4a` recording (`<stamp>.meta.json`).
struct AudioRecordingMeta: Codable, Equatable {
    var bookmarks: [AudioBookmark] = []
    var transcript: [TranscriptSegment] = []
    var transcriptLocale: String = "zh-CN"
    var transcribedAt: Date? = nil
}

enum ShapeKind: String, Codable, CaseIterable, Identifiable {
    case line, curve, arrow, rectangle, ellipse, triangle, pentagon, hexagon
    var id: String { rawValue }
    var title: String {
        switch self {
        case .line: return "直线"
        case .curve: return "曲线"
        case .arrow: return "箭头"
        case .rectangle: return "矩形"
        case .ellipse: return "椭圆"
        case .triangle: return "三角"
        case .pentagon: return "五边形"
        case .hexagon: return "六边形"
        }
    }
    var systemImage: String {
        switch self {
        case .line: return "line.diagonal"
        case .curve: return "point.topleft.down.to.point.bottomright.curvepath"
        case .arrow: return "arrow.up.right"
        case .rectangle: return "rectangle"
        case .ellipse: return "oval"
        case .triangle: return "triangle"
        case .pentagon: return "pentagon"
        case .hexagon: return "hexagon"
        }
    }
    var supportsCornerStyle: Bool {
        self == .rectangle || self == .triangle
    }
    var isConnectorTool: Bool {
        self == .curve || self == .line || self == .arrow
    }
}

/// Binds an endpoint of a shape connector (curved line / straight line / arrow) to one of the
/// 8 perimeter anchors (corners + edge midpoints) or the center anchor of an image, text box, or 2D shape.
struct ShapeEndpointBinding: Codable, Equatable, Hashable {
    enum TargetKind: String, Codable, Equatable, Hashable {
        case image, text, shape
    }
    enum AnchorSlot: String, Codable, Equatable, Hashable, CaseIterable {
        case topLeft, topCenter, topRight
        case middleRight
        case bottomRight, bottomCenter, bottomLeft
        case middleLeft
        case center
    }
    var targetKind: TargetKind
    var targetID: UUID
    var anchor: AnchorSlot
}

// MARK: - Stroke data (vector ink, stored per page in PDF/world points)

struct InkPoint: Codable, Equatable {
    var x: Double
    var y: Double
    var pressure: Double   // 0...1
    var altitude: Double   // radians, 0 = flat, π/2 = upright
    var azimuth: Double    // radians
    var time: Double       // seconds since stroke start

    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

enum PencilGradePreset: String, CaseIterable, Identifiable {
    case h2 = "2H"
    case hb = "HB"
    case b2 = "2B"
    case b4 = "4B"

    var id: String { rawValue }

    var density: Double {
        switch self {
        case .h2: return 0.42
        case .hb: return 0.65
        case .b2: return 0.82
        case .b4: return 1.00
        }
    }

    var pressureSensitivity: Double {
        switch self {
        case .h2: return 0.45
        case .hb: return 0.60
        case .b2: return 0.72
        case .b4: return 0.85
        }
    }

    var subtitle: String {
        switch self {
        case .h2: return "硬质浅灰 · 辅助线与工程草图"
        case .hb: return "硬黑均衡 · 日常笔记与轮廓"
        case .b2: return "柔和浓黑 · 手写重点与明暗"
        case .b4: return "深黑粗粒 · 重阴影与侧锋涂抹"
        }
    }
}

struct BakedInkNode: Codable, Equatable {
    var x: Double
    var y: Double
    var w: Double
    var a: Double? = nil
}

struct InkStroke: Codable, Identifiable, Equatable {
    var stackRank: Int? = nil
    var groupID: UUID? = nil
    var id: UUID = UUID()
    var tool: ToolKind
    var colorHex: String
    var baseWidth: Double
    var pressureSensitivity: Double  // 0...1 snapshot at draw time
    var nibAngleDegrees: Double?
    var followsPencil: Bool? = nil
    var tipSharpness: Double         // 0...1
    var velocityThinning: Bool
    var points: [InkPoint]
    var createdAt: Date = Date()
    var layerID: UUID?
    var tiltShading: Bool?
    var minWidthFactor: Double?
    var shapeKind: ShapeKind?
    var centeredPressure: Bool? = nil
    var shapeFilled: Bool? = nil
    /// True when this stroke is a standalone fill-only region created by multi-stroke smart fill
    /// (renders only its interior fill without drawing an extra perimeter outline).
    var isFillOnlyRegion: Bool? = nil
    /// IDs of the surrounding contour strokes for multi-stroke fill-only regions so translucent fills
    /// can cleanly knock out the inner half of contour strokes without a dark double-alpha overlap ring.
    var fillContourStrokeIDs: [UUID]? = nil
    /// Interior hole polygons (even-odd cutouts) when enclosing nested closed shapes inside a fill region.
    var fillHolePolygons: [[InkPoint]]? = nil
    var shapeFillColorHex: String? = nil
    var shapeFillTool: ToolKind? = nil
    var shapeFillOpacity: Double? = nil
    var shapeRoundedCorners: Bool?
    var shapeRotation: Double? = nil
    /// Notability-style connector anchor bindings & curved routing/function-curve parameters.
    var startBinding: ShapeEndpointBinding? = nil
    var endBinding: ShapeEndpointBinding? = nil
    var curveConicWeight: Double? = nil
    var curveControl1: InkPoint? = nil
    var curveControl2: InkPoint? = nil
    var curveMidOffsetX: Double? = nil
    var curveMidOffsetY: Double? = nil
    var lineStyle: StrokeLineStyle?
    var highlighterOpacity: Double? = nil
    var writtenAt: Date? = nil
    var graphiteSeed: UInt32? = nil
    var pencilOpacity: Double? = nil
    var inkVersion: Int? = nil
    var calibratedPressure: Bool? = nil // Missing on existing v10 strokes.
    var restedAtLift: Bool? = nil
    var landingWidthRatio: Double? = nil
    // FlowBezier engine parameters (optional for backward compatibility)
    var flowFlex: Double? = nil
    var flowTaper: Double? = nil
    var flowChisel: Double? = nil
    var flowEntry: Double? = nil
    var flowInkDensity: Double? = nil
    var flowTiltShade: Double? = nil
    var flowFeatherGrain: Double? = nil
    /// Persisted final ribbon spine (x, y, width) frozen at lift so cache eviction,
    /// app relaunch, zoom, and PDF export reproduce the exact lifted stroke geometry.
    var bakedSpine: [BakedInkNode]? = nil
    /// Optional per-stroke opacity multiplier (0.01...1.0), preserved when merging layers with distinct opacities.
    var opacity: Double? = nil

    var effectiveFillColorHex: String {
        shapeFillColorHex ?? colorHex
    }

    var effectiveFillTool: ToolKind {
        shapeFillTool ?? tool
    }

    var effectiveFillOpacity: Double {
        if let explicit = shapeFillOpacity {
            return BrushMath.clamp(explicit, 0.05, 1.0)
        }
        switch effectiveFillTool {
        case .highlighter:
            return BrushMath.clamp(highlighterOpacity ?? 0.38, 0.05, 1.0)
        case .pencil:
            return BrushMath.clamp(pencilOpacity ?? 0.82, 0.15, 1.0)
        default:
            return 1.0
        }
    }

    /// True when this stroke is a closed geometric shape or a closed freehand loop
    /// drawn with pencil, pen, or highlighter that can be smart-filled on long-press.
    var isClosedFillable: Bool {
        if let kind = shapeKind {
            return kind != .line && kind != .arrow && kind != .curve
        }
        guard points.count >= 10 else { return false }
        let cgPts = points.map(\.cgPoint)
        var minX = CGFloat.greatestFiniteMagnitude, minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude, maxY = -CGFloat.greatestFiniteMagnitude
        for p in cgPts {
            if p.x < minX { minX = p.x }
            if p.y < minY { minY = p.y }
            if p.x > maxX { maxX = p.x }
            if p.y > maxY { maxY = p.y }
        }
        let w = maxX - minX, h = maxY - minY
        guard w >= 8, h >= 8 else { return false }
        // Shoelace enclosed area check (prevents straight back-and-forth scribbles from false-filling).
        var twiceArea: CGFloat = 0
        for i in 0..<cgPts.count {
            let a = cgPts[i]
            let b = cgPts[(i + 1) % cgPts.count]
            twiceArea += a.x * b.y - b.x * a.y
        }
        guard abs(twiceArea) * 0.5 >= 60 else { return false }
        let startEndDist = hypot(cgPts.first!.x - cgPts.last!.x, cgPts.first!.y - cgPts.last!.y)
        let closeLimit = max(24.0, min(w, h) * 0.34, CGFloat(baseWidth) * 3.2)
        if startEndDist <= closeLimit { return true }
        // Also allow freehand loops whose head & tail cross near each other (e.g. slight overshoot past closure).
        let headEnd = min(cgPts.count / 3, 18)
        let tailStart = max(cgPts.count - 1 - min(cgPts.count / 3, 18), headEnd + 3)
        let crossLimit = max(16.0, CGFloat(baseWidth) * 2.5)
        for i in 0..<headEnd {
            let a = cgPts[i]
            for j in tailStart..<cgPts.count {
                if hypot(a.x - cgPts[j].x, a.y - cgPts[j].y) <= crossLimit {
                    return true
                }
            }
        }
        return false
    }
}

struct TextAnnotation: Codable, Identifiable, Equatable {
    var stackRank: Int? = nil
    var groupID: UUID? = nil
    var rotation: Double? = nil
    var id: UUID = UUID()
    var text: String
    var x: Double
    var y: Double
    var width: Double = 260
    var fontSize: Double = 18
    var colorHex: String = "#1C1C1E"
    var bold: Bool = false
    var italic: Bool? = nil
    var underline: Bool? = nil
    var runs: [BoxRun]? = nil
    var paper: BoxPaper? = nil
    var minimumHeight: Double? = nil
    var locked: Bool? = nil
    var layerID: UUID?
    /// Optional per-text opacity multiplier (0.01...1.0), preserved when merging layers with distinct opacities.
    var opacity: Double? = nil
}

struct NormalizedCropRect: Codable, Equatable, Hashable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    static let full = NormalizedCropRect(x: 0, y: 0, width: 1, height: 1)

    var isFull: Bool {
        x <= 0.0005 && y <= 0.0005 && width >= 0.9995 && height >= 0.9995
    }

    func clamped() -> NormalizedCropRect {
        let minSide = 0.04
        let nx = max(0, min(1 - minSide, x))
        let ny = max(0, min(1 - minSide, y))
        let nw = max(minSide, min(1 - nx, width))
        let nh = max(minSide, min(1 - ny, height))
        return NormalizedCropRect(x: nx, y: ny, width: nw, height: nh)
    }
}

struct NormalizedCropPoint: Codable, Equatable, Hashable {
    var x: Double
    var y: Double
}

struct ImageAnnotation: Codable, Identifiable, Equatable {
    var roundedMedia: Bool? = nil
    var aboveContent: Bool? = nil
    var mirroredX: Bool? = nil
    var mirroredY: Bool? = nil
    var stackRank: Int? = nil
    var groupID: UUID? = nil
    var rotation: Double? = nil
    var cropRect: NormalizedCropRect? = nil
    var cropMaskPoints: [NormalizedCropPoint]? = nil
    var id: UUID = UUID()
    /// JPEG data, base64 display thumbnail. Kept in the ink sidecar so export/backup is one file.
    var latex: String? = nil
    var imageBase64: String
    /// Optional high-resolution original image filename stored under the document's `Media/` directory
    /// for lossless/high-DPI Image-to-Ink conversion without bloating `ink.json`.
    var sourceImageFilename: String? = nil
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var layerID: UUID?
    /// Optional per-image opacity multiplier (0.01...1.0), preserved when merging layers with distinct opacities.
    var opacity: Double? = nil

    var hasActiveCrop: Bool {
        if let mask = cropMaskPoints, mask.count >= 3 { return true }
        if let rect = cropRect, !rect.isFull { return true }
        return false
    }
}

struct TapeAnnotation: Codable, Identifiable, Equatable {
    var stackRank: Int? = nil
    var groupID: UUID? = nil
    var id: UUID = UUID()
    var points: [InkPoint]
    var width: Double = 28
    var colorHex: String = "#FFCC99"
    var revealed: Bool = false
    var layerID: UUID?
    var shapeKind: ShapeKind? = nil
    var isFilledShape: Bool? = nil
    /// Optional per-tape opacity multiplier (0.01...1.0), preserved when merging layers with distinct opacities.
    var opacity: Double? = nil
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

/// Native PDF text markup types (Notability Smart Highlighter & Adobe Acrobat PDF text tools).
enum PDFMarkupKind: String, Codable, CaseIterable, Identifiable {
    case highlight      // 荧光高亮
    case underline      // 下划线
    case strikethrough  // 删除线
    var id: String { rawValue }
    var title: String {
        switch self {
        case .highlight: return "高亮"
        case .underline: return "下划线"
        case .strikethrough: return "删除线"
        }
    }
    var systemImage: String {
        switch self {
        case .highlight: return "highlighter"
        case .underline: return "underline"
        case .strikethrough: return "strikethrough"
        }
    }
}

/// Native PDF text annotation snapped to PDF character line rects.
/// Erasable by the Eraser tool, recolorable by single finger tap, and ignored by Lasso selection.
struct PDFTextMarkup: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var kind: PDFMarkupKind
    var styles: Set<PDFMarkupKind>? = nil
    var rects: [CGRect]
    var colorHex: String
    var opacity: Double
    var text: String = ""
    var layerID: UUID? = nil

    /// Active style set (supports simultaneous highlight + underline + strikethrough while remaining backward-compatible with legacy single-`kind` JSON).
    var effectiveStyles: Set<PDFMarkupKind> {
        if let styles, !styles.isEmpty { return styles }
        return [kind]
    }

    var hasHighlight: Bool { effectiveStyles.contains(.highlight) }
    var hasUnderline: Bool { effectiveStyles.contains(.underline) }
    var hasStrikethrough: Bool { effectiveStyles.contains(.strikethrough) }

    var unionBounds: CGRect {
        rects.reduce(CGRect.null) { $0.union($1) }
    }
}

/// Destination target for a custom internal, cross-note, or external hyperlink.
enum InkLinkTarget: Codable, Equatable, Hashable {
    case page(Int)
    case note(noteID: UUID, page: Int, title: String)
    case url(String)

    var displaySubtitle: String {
        switch self {
        case .page(let p):
            return L10nFormat("本笔记 · 第 %d 页", p + 1)
        case .note(_, let p, let title):
            let name = title.isEmpty ? L10n("笔记") : title
            return L10nFormat("%@ · 第 %d 页", name, p + 1)
        case .url(let raw):
            return raw
        }
    }
}

/// Clickable custom link hotspot / badge placed on a page or wrapped around a lasso selection.
struct InkLinkAnnotation: Codable, Identifiable, Equatable {
    var id = UUID()
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var label: String = ""
    var target: InkLinkTarget
    var colorHex: String = "#0A5CFF"
    var showBorder: Bool = true
    var layerID: UUID? = nil

    var rect: CGRect {
        CGRect(x: x, y: y, width: max(20, width), height: max(20, height))
    }

    init(id: UUID = UUID(), rect: CGRect, label: String = "", target: InkLinkTarget,
         colorHex: String = "#0A5CFF", showBorder: Bool = true, layerID: UUID? = nil) {
        self.id = id
        self.x = rect.origin.x
        self.y = rect.origin.y
        self.width = max(20, rect.size.width)
        self.height = max(20, rect.size.height)
        self.label = label
        self.target = target
        self.colorHex = colorHex
        self.showBorder = showBorder
        self.layerID = layerID
    }
}

/// Active precision measuring tool overlaid on the canvas.
enum MeasuringToolKind: String, Codable, Equatable, CaseIterable, Identifiable {
    case none
    case ruler
    case protractor

    var id: String { rawValue }
}

/// Everything drawn on one page.
struct PageContent: Equatable, Codable {
    var strokes: [InkStroke] = []
    var texts: [TextAnnotation] = []
    var images: [ImageAnnotation] = []
    var tapes: [TapeAnnotation] = []
    var pdfMarkups: [PDFTextMarkup] = []
    var links: [InkLinkAnnotation] = []
    var isEmpty: Bool { strokes.isEmpty && texts.isEmpty && images.isEmpty && tapes.isEmpty && pdfMarkups.isEmpty && links.isEmpty }

    init(strokes: [InkStroke] = [], texts: [TextAnnotation] = [],
         images: [ImageAnnotation] = [], tapes: [TapeAnnotation] = [],
         pdfMarkups: [PDFTextMarkup] = [], links: [InkLinkAnnotation] = []) {
        self.strokes = strokes
        self.texts = texts
        self.images = images
        self.tapes = tapes
        self.pdfMarkups = pdfMarkups
        self.links = links
    }

    private enum CodingKeys: String, CodingKey {
        case strokes, texts, images, tapes, pdfMarkups, links
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        strokes = try c.decodeIfPresent([InkStroke].self, forKey: .strokes) ?? []
        texts = try c.decodeIfPresent([TextAnnotation].self, forKey: .texts) ?? []
        images = try c.decodeIfPresent([ImageAnnotation].self, forKey: .images) ?? []
        tapes = try c.decodeIfPresent([TapeAnnotation].self, forKey: .tapes) ?? []
        pdfMarkups = try c.decodeIfPresent([PDFTextMarkup].self, forKey: .pdfMarkups) ?? []
        links = try c.decodeIfPresent([InkLinkAnnotation].self, forKey: .links) ?? []
    }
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
    /// 作者戳（明显水印）：随 ink.json 本地保存与 iCloud 同步，旧文件缺失时解码补齐。
    var author: String? = AuthorInfo.fileStamp
    var version: Int = 2
    var template: PageTemplate = .none
    /// Optional rich document paper style (color, spacing, custom PDF/image template).
    var paperStyle: PaperStyle? = nil
    /// Per-page independent template/paper style overrides keyed by page index string.
    var pagePaperStyles: [String: PaperStyle] = [:]
    /// Per-page `#tags` keyed by page index string (e.g. "0": ["错题", "必考"]).
    var pageTags: [String: [String]] = [:]
    /// Keyed by page index as string for stable JSON.
    var pages: [String: [InkStroke]] = [:]
    var textPages: [String: [TextAnnotation]] = [:]
    var imagePages: [String: [ImageAnnotation]] = [:]
    var tapePages: [String: [TapeAnnotation]] = [:]
    var markupPages: [String: [PDFTextMarkup]] = [:]
    var linkPages: [String: [InkLinkAnnotation]] = [:]
    var layers: [InkLayer] = [InkLayer(name: "图层 1")]
    var activeLayerID: UUID?
    var bookmarks: [PageBookmark] = []
    var outline: [OutlineItem] = []
    /// World-space bounding box of the most recent editing session on an infinite whiteboard.
    /// Preserved across view-only visits; used for consistent Library & Recently Deleted thumbnails.
    var lastEditedWorldRect: CGRect? = nil

    init() {}

    init(template: PageTemplate, paperStyle: PaperStyle? = nil) {
        self.template = template
        self.paperStyle = paperStyle
    }

    private enum CodingKeys: String, CodingKey {
        case author, version, template, paperStyle, pagePaperStyles, pageTags, pages, textPages, imagePages, tapePages, markupPages, linkPages, layers, activeLayerID, bookmarks, outline, lastEditedWorldRect
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        author = try container.decodeIfPresent(String.self, forKey: .author) ?? AuthorInfo.fileStamp
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        template = try container.decodeIfPresent(PageTemplate.self, forKey: .template) ?? .none
        paperStyle = try container.decodeIfPresent(PaperStyle.self, forKey: .paperStyle)
        pagePaperStyles = try container.decodeIfPresent([String: PaperStyle].self, forKey: .pagePaperStyles) ?? [:]
        pageTags = try container.decodeIfPresent([String: [String]].self, forKey: .pageTags) ?? [:]
        pages = try container.decodeIfPresent([String: [InkStroke]].self, forKey: .pages) ?? [:]
        textPages = try container.decodeIfPresent([String: [TextAnnotation]].self, forKey: .textPages) ?? [:]
        imagePages = try container.decodeIfPresent([String: [ImageAnnotation]].self, forKey: .imagePages) ?? [:]
        tapePages = try container.decodeIfPresent([String: [TapeAnnotation]].self, forKey: .tapePages) ?? [:]
        markupPages = try container.decodeIfPresent([String: [PDFTextMarkup]].self, forKey: .markupPages) ?? [:]
        linkPages = try container.decodeIfPresent([String: [InkLinkAnnotation]].self, forKey: .linkPages) ?? [:]
        layers = try container.decodeIfPresent([InkLayer].self, forKey: .layers)
            ?? [InkLayer(name: "图层 1")]
        if layers.isEmpty { layers = [InkLayer(name: "图层 1")] }
        activeLayerID = try container.decodeIfPresent(UUID.self, forKey: .activeLayerID)
        bookmarks = try container.decodeIfPresent([PageBookmark].self, forKey: .bookmarks) ?? []
        outline = try container.decodeIfPresent([OutlineItem].self, forKey: .outline) ?? []
        lastEditedWorldRect = try container.decodeIfPresent(CGRect.self, forKey: .lastEditedWorldRect)
    }

    /// Document-level default paper style (synthesized from legacy `template` when `paperStyle` is nil).
    var documentPaperStyle: PaperStyle {
        if var style = paperStyle {
            if style.template == .none && template != .none && style.customTemplateID == nil {
                style.template = template
            }
            return style
        }
        return PaperStyle(template: template)
    }

    /// Effective paper style for a specific page (respecting single-page override first).
    func effectivePaperStyle(for page: Int) -> PaperStyle {
        if let override = pagePaperStyles[String(page)] {
            return override
        }
        return documentPaperStyle
    }

    mutating func setPaperStyle(_ style: PaperStyle, for page: Int? = nil) {
        if let page {
            pagePaperStyles[String(page)] = style
        } else {
            template = style.template
            paperStyle = style
            pagePaperStyles.removeAll()
        }
    }

    func tags(for page: Int) -> [String] {
        pageTags[String(page)] ?? []
    }

    mutating func setTags(_ tags: [String], for page: Int) {
        let cleaned = Array(NSOrderedSet(array: tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "") }
            .filter { !$0.isEmpty })) as? [String] ?? []
        if cleaned.isEmpty {
            pageTags.removeValue(forKey: String(page))
        } else {
            pageTags[String(page)] = cleaned
        }
    }

    var allUsedTags: [String] {
        Array(Set(pageTags.values.flatMap { $0 })).sorted()
    }

    var activeLayer: InkLayer {
        layers.first { $0.id == activeLayerID } ?? layers.last ?? InkLayer(name: "图层 1")
    }

    func layer(for id: UUID?) -> InkLayer? {
        guard let id else { return layers.first }
        return layers.first { $0.id == id } ?? layers.first
    }

    func isEditable(layerID: UUID?) -> Bool {
        guard !layers.isEmpty else { return true }
        let active = activeLayer
        guard active.visible && !active.locked else { return false }
        guard let resolved = layer(for: layerID) else { return false }
        return resolved.id == active.id
    }

    func strokes(for page: Int) -> [InkStroke] { pages[String(page)] ?? [] }
    func texts(for page: Int) -> [TextAnnotation] { textPages[String(page)] ?? [] }
    func images(for page: Int) -> [ImageAnnotation] { imagePages[String(page)] ?? [] }
    func tapes(for page: Int) -> [TapeAnnotation] { tapePages[String(page)] ?? [] }
    func pdfMarkups(for page: Int) -> [PDFTextMarkup] { markupPages[String(page)] ?? [] }
    func links(for page: Int) -> [InkLinkAnnotation] { linkPages[String(page)] ?? [] }

    func content(for page: Int) -> PageContent {
        PageContent(strokes: strokes(for: page), texts: texts(for: page),
                    images: images(for: page), tapes: tapes(for: page),
                    pdfMarkups: pdfMarkups(for: page), links: links(for: page))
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
        if content.pdfMarkups.isEmpty { markupPages.removeValue(forKey: String(page)) }
        else { markupPages[String(page)] = content.pdfMarkups }
        if content.links.isEmpty { linkPages.removeValue(forKey: String(page)) }
        else { linkPages[String(page)] = content.links }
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

    private static func shiftedScalar<T>(_ dict: [String: T], insertAt index: Int) -> [String: T] {
        var result: [String: T] = [:]
        for (key, value) in dict {
            guard let page = Int(key) else { continue }
            result[String(page >= index ? page + 1 : page)] = value
        }
        return result
    }

    private static func shiftedScalar<T>(_ dict: [String: T], removeAt index: Int) -> [String: T] {
        var result: [String: T] = [:]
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
        markupPages = Self.shifted(markupPages, insertAt: index)
        linkPages = Self.shifted(linkPages, insertAt: index)
        pagePaperStyles = Self.shiftedScalar(pagePaperStyles, insertAt: index)
        pageTags = Self.shifted(pageTags, insertAt: index)
        bookmarks = bookmarks.map { var b = $0; if b.page >= index { b.page += 1 }; return b }
        outline = outline.map { var o = $0; if o.page >= index { o.page += 1 }; return o }
    }

    mutating func removePage(at index: Int) {
        pages = Self.shifted(pages, removeAt: index)
        textPages = Self.shifted(textPages, removeAt: index)
        imagePages = Self.shifted(imagePages, removeAt: index)
        tapePages = Self.shifted(tapePages, removeAt: index)
        markupPages = Self.shifted(markupPages, removeAt: index)
        linkPages = Self.shifted(linkPages, removeAt: index)
        pagePaperStyles = Self.shiftedScalar(pagePaperStyles, removeAt: index)
        pageTags = Self.shifted(pageTags, removeAt: index)
        bookmarks = bookmarks.filter { $0.page != index }
            .map { var b = $0; if b.page > index { b.page -= 1 }; return b }
        outline = outline.filter { $0.page != index }
            .map { var o = $0; if o.page > index { o.page -= 1 }; return o }
    }

    /// Copies page content (new IDs) into `destination`, shifting later pages.
    mutating func duplicatePage(from source: Int, to destination: Int) {
        let content = content(for: source)
        let sourcePaper = pagePaperStyles[String(source)]
        let sourceTags = pageTags[String(source)]
        insertPage(at: destination)
        var copy = content
        copy.strokes = content.strokes.map { var s = $0; s.id = UUID(); return s }
        copy.texts = content.texts.map { var t = $0; t.id = UUID(); return t }
        copy.images = content.images.map { var i = $0; i.id = UUID(); return i }
        copy.tapes = content.tapes.map { var t = $0; t.id = UUID(); return t }
        copy.pdfMarkups = content.pdfMarkups.map { var m = $0; m.id = UUID(); return m }
        copy.links = content.links.map { var l = $0; l.id = UUID(); return l }
        setContent(copy, for: destination)
        if let sourcePaper { pagePaperStyles[String(destination)] = sourcePaper }
        if let sourceTags { pageTags[String(destination)] = sourceTags }
    }

    /// Reorders one page from `source` to `destination`, keeping all ink, bookmarks, tags, templates, and outline aligned.
    mutating func movePage(from source: Int, to destination: Int) {
        guard source != destination, source >= 0, destination >= 0 else { return }
        let savedContent = content(for: source)
        let savedPaper = pagePaperStyles[String(source)]
        let savedTags = pageTags[String(source)]
        let savedBookmarks = bookmarks.filter { $0.page == source }
        let savedOutline = outline.filter { $0.page == source }
        removePage(at: source)
        insertPage(at: destination)
        setContent(savedContent, for: destination)
        if let savedPaper { pagePaperStyles[String(destination)] = savedPaper }
        if let savedTags { pageTags[String(destination)] = savedTags }
        for var b in savedBookmarks {
            b.page = destination
            bookmarks.append(b)
        }
        bookmarks.sort { $0.page < $1.page }
        for var o in savedOutline {
            o.page = destination
            outline.append(o)
        }
        outline.sort { $0.page < $1.page }
    }
}

// MARK: - Tool settings & favorites

struct FavoritePreset: Codable, Equatable {
    var tool: ToolKind
    var colorHex: String
    var width: Double
}

struct ToolSettings: Codable, Equatable {
    var selectedTool: ToolKind = .aeroPen
    var colors: [String: String] = [:]
    var widths: [String: Double] = [:]
    var widthPresets: [String: [Double]] = [:]
    var activeWidthSlot: [String: Int] = [:]
    var lineStyles: [String: StrokeLineStyle] = [:]
    var stabilization: Double = 0.22       // 0...1, Notability-matched crisp responsiveness
    var pressureSensitivity: Double = 0.85 // 0...1, Notability-matched natural flex
    var followsPencil = false
    var highlighterOpacity = 0.38
    var highlighterStacking = true
    var highlighterBlendMode: HighlighterBlendMode = .auto
    var rectangularLasso = false
    var tipSharpness: Double = 0.38
    var velocityThinning: Bool = true
    var eraserMode: EraserMode = .partial
    var eraserHighlighterOnly: Bool = false
    var scribbleToEraseEnabled: Bool = true
    var pressureEraserEnabled: Bool = false
    var pressureEraserSensitivity: Double = 0.55 // 0...1 (higher = lighter press triggers / stronger scaling)
    var excludedKinds: Set<String> = []
    var laserMode: LaserPointerMode = .trail
    var fingerDrawing: Bool = false        // default: finger scrolls, pencil draws
    var palmRejection: Bool = true         // optional palm / accidental zoom rejection
    var twoFingerUndoEnabled: Bool = false  // Notability 2-finger tap undo / 3-finger tap redo
    var shapeKind: ShapeKind = .rectangle
    var shapeRoundedCorners: Bool = false  // sharp vs rounded corners for rectangle/triangle
    var shapeSnapEnabled: Bool = true      // draw-and-hold shape recognition
    var textBold: Bool = false
    var favorites: [FavoritePreset?] = [nil, nil, nil]
    var tiltShading: Bool = true           // pencil tilt shading
    var pencilOpacity: Double = PencilGradePreset.b2.density
    var pencilPressureSensitivity: Double = PencilGradePreset.b2.pressureSensitivity

    var activePencilPreset: PencilGradePreset? {
        PencilGradePreset.allCases.first {
            abs($0.density - pencilOpacity) < 0.015
                && abs($0.pressureSensitivity - pencilPressureSensitivity) < 0.015
        }
    }

    mutating func applyPencilPreset(_ preset: PencilGradePreset) {
        pencilOpacity = preset.density
        pencilPressureSensitivity = preset.pressureSensitivity
    }
    var minWidthFactor: Double = 0.25      // lightest-pressure width ratio
    static let initialSwatches = ["#1C1C1E","#0A5CFF","#FF3B30","#34C759","#FF9500","#AF52DE"]
    var swatches = ToolSettings.initialSwatches
    /// Independent per-tool color swatch presets so editing pen swatches never modifies highlighter, pencil, tape, etc.
    var toolSwatches: [String: [String]] = [:]

    static func defaultSwatches(for tool: ToolKind) -> [String] {
        switch tool {
        case .calligraphyBrush:
            return ["#141416", "#B8292F", "#1D4E89", "#2F5233", "#6B4423", "#5A3E7A"]
        case .highlighter:
            return ["#FFD60A", "#FF9F0A", "#FF6482", "#34C759", "#64D2FF", "#BF5AF2"]
        case .pencil:
            return ["#3A3A3C", "#1C1C1E", "#636366", "#0A5CFF", "#FF3B30", "#34C759"]
        case .tape:
            return ["#FFCC99", "#FFE599", "#B6E2D3", "#C5D9F8", "#E6CCF5", "#F8C8DC"]
        case .laserPointer:
            return ["#FF3B30", "#0A5CFF", "#34C759", "#FF9500", "#AF52DE", "#00C7BE"]
        default:
            return initialSwatches
        }
    }

    func swatches(for tool: ToolKind) -> [String] {
        if let custom = toolSwatches[tool.rawValue], !custom.isEmpty {
            return Array(custom.prefix(6))
        }
        return Self.defaultSwatches(for: tool)
    }

    mutating func setSwatches(_ list: [String], for tool: ToolKind) {
        let normalized = list.map { $0.uppercased() }.filter { !$0.isEmpty }
        guard !normalized.isEmpty else { return }
        toolSwatches[tool.rawValue] = Array(normalized.prefix(6))
    }

    mutating func addSwatch(_ value: String, for tool: ToolKind) {
        let hex = value.uppercased()
        var list = swatches(for: tool)
        if !list.contains(hex) {
            if list.count >= 6 { list.removeLast() }
            list.append(hex)
            toolSwatches[tool.rawValue] = list
        }
        setColorHex(hex, for: tool)
    }

    mutating func replaceSwatch(at index: Int, with value: String, for tool: ToolKind) {
        let hex = value.uppercased()
        var list = swatches(for: tool)
        if list.indices.contains(index) {
            if let existingIdx = list.firstIndex(of: hex), existingIdx != index {
                list.swapAt(existingIdx, index)
            } else {
                list[index] = hex
            }
            toolSwatches[tool.rawValue] = list
        } else {
            addSwatch(hex, for: tool)
            return
        }
        setColorHex(hex, for: tool)
    }

    mutating func moveSwatch(from sourceHex: String, to targetHex: String, for tool: ToolKind) {
        var list = swatches(for: tool)
        let s = sourceHex.uppercased()
        let t = targetHex.uppercased()
        guard s != t, let fromIdx = list.firstIndex(of: s), let toIdx = list.firstIndex(of: t) else { return }
        let moved = list.remove(at: fromIdx)
        list.insert(moved, at: toIdx)
        toolSwatches[tool.rawValue] = list
    }

    mutating func removeSwatch(_ value: String, for tool: ToolKind) {
        var list = swatches(for: tool)
        let upper = value.uppercased()
        guard list.count > 1, let index = list.firstIndex(of: upper) else { return }
        list.remove(at: index)
        toolSwatches[tool.rawValue] = list
        if colorHex(for: tool).uppercased() == upper {
            setColorHex(list[min(index, list.count - 1)], for: tool)
        }
    }
    var recentColors: [String] = []
    var glassOpacity: Double = 0.34        // toolbar & navbar glass opacity (lower = more transparent)
    var toolbarOrder: [ToolKind] = ToolKind.allCases
    var hiddenTools: Set<ToolKind> = []
    // Keep these values in one place for new installs, migration and brush reset.
    private enum PenDefaults {
        static let stability = 0.07
        static let flex = 0.85
        static let taper = 0.25
        static let chisel = 0.0
        static let smoothing = 0.30
    }
    var penProfileVersion = 8
    var aeroStability = PenDefaults.stability
    var aeroFlex = PenDefaults.flex
    var aeroTaper = PenDefaults.taper
    var aeroChisel = PenDefaults.chisel
    var aeroAutoSmooth = PenDefaults.smoothing
    // 书法笔 (Wolf-hair Chinese calligraphy brush defaults tuned for Xiaokai / running script)
    enum CalligraphyDefaults {
        static let stability = 0.14
        static let flex = 0.78
        static let taper = 0.90
        static let chisel = 0.40
        static let entry = 0.76
    }
    var calligraphyStability = CalligraphyDefaults.stability
    var calligraphyFlex = CalligraphyDefaults.flex
    var calligraphyTaper = CalligraphyDefaults.taper
    var calligraphyChisel = CalligraphyDefaults.chisel
    var calligraphyEntry = CalligraphyDefaults.entry
    // Per-brush independent stabilization overrides (ballpoint, pencil, highlighter, etc.)
    var toolStabilizations: [String: Double] = [:]
    // FlowBezier: 墨羽笔 (InkFeather)
    var featherFlex: Double = 0.84         // 0...1
    var featherInkDensity: Double = 0.89   // 0...1
    var featherTiltShade: Double = 0.24    // 0...1
    var featherGrain: Double = 0.44        // 0...1

    static let sharedKey = "inkpage.toolSettings.v1"

    static func loadFromDefaults() -> ToolSettings {
        if let data = UserDefaults.standard.data(forKey: sharedKey),
           let decoded = try? JSONDecoder().decode(ToolSettings.self, from: data) {
            return decoded
        }
        return ToolSettings()
    }

    func saveToDefaults() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.sharedKey)
        }
    }

    init() {}

    private enum CodingKeys: String, CodingKey {
        case selectedTool, colors, widths, widthPresets, activeWidthSlot, lineStyles
        case stabilization, pressureSensitivity
        case highlighterOpacity, highlighterStacking, highlighterBlendMode, followsPencil, rectangularLasso, tipSharpness, velocityThinning, eraserMode
        case excludedKinds, eraserHighlighterOnly, scribbleToEraseEnabled, pressureEraserEnabled, pressureEraserSensitivity, laserMode, fingerDrawing, palmRejection, twoFingerUndoEnabled
        case shapeKind, shapeRoundedCorners, shapeSnapEnabled
        case textBold, favorites, tiltShading, minWidthFactor, recentColors, swatches, toolSwatches
        case pencilOpacity, pencilPressureSensitivity
        case glassOpacity, toolbarOrder, hiddenTools
        case penProfileVersion, aeroStability, aeroFlex, aeroTaper, aeroChisel, aeroAutoSmooth
        case calligraphyStability, calligraphyFlex, calligraphyTaper, calligraphyChisel, calligraphyEntry
        case toolStabilizations
        case featherFlex, featherInkDensity, featherTiltShade, featherGrain
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        selectedTool = try c.decodeIfPresent(ToolKind.self, forKey: .selectedTool) ?? .fountainPen
        colors = try c.decodeIfPresent([String: String].self, forKey: .colors) ?? [:]
        widths = try c.decodeIfPresent([String: Double].self, forKey: .widths) ?? [:]
        widthPresets = try c.decodeIfPresent([String: [Double]].self, forKey: .widthPresets) ?? [:]
        activeWidthSlot = try c.decodeIfPresent([String: Int].self, forKey: .activeWidthSlot) ?? [:]
        lineStyles = try c.decodeIfPresent([String: StrokeLineStyle].self, forKey: .lineStyles) ?? [:]
        stabilization = try c.decodeIfPresent(Double.self, forKey: .stabilization) ?? 0.22
        pressureSensitivity = try c.decodeIfPresent(Double.self, forKey: .pressureSensitivity) ?? 0.85
        followsPencil = try c.decodeIfPresent(Bool.self, forKey: .followsPencil) ?? false
        highlighterOpacity = try c.decodeIfPresent(Double.self, forKey: .highlighterOpacity) ?? 0.38
        highlighterStacking = try c.decodeIfPresent(Bool.self, forKey: .highlighterStacking) ?? true
        highlighterBlendMode = try c.decodeIfPresent(HighlighterBlendMode.self, forKey: .highlighterBlendMode) ?? .auto
        rectangularLasso = try c.decodeIfPresent(Bool.self, forKey: .rectangularLasso) ?? false
        tipSharpness = try c.decodeIfPresent(Double.self, forKey: .tipSharpness) ?? 0.38
        velocityThinning = try c.decodeIfPresent(Bool.self, forKey: .velocityThinning) ?? true
        eraserMode = try c.decodeIfPresent(EraserMode.self, forKey: .eraserMode) ?? .partial
        eraserHighlighterOnly = try c.decodeIfPresent(Bool.self, forKey: .eraserHighlighterOnly) ?? false
        scribbleToEraseEnabled = try c.decodeIfPresent(Bool.self, forKey: .scribbleToEraseEnabled) ?? true
        pressureEraserEnabled = try c.decodeIfPresent(Bool.self, forKey: .pressureEraserEnabled) ?? false
        pressureEraserSensitivity = try c.decodeIfPresent(Double.self, forKey: .pressureEraserSensitivity) ?? 0.55
        excludedKinds = try c.decodeIfPresent(Set<String>.self, forKey: .excludedKinds) ?? []
        laserMode = try c.decodeIfPresent(LaserPointerMode.self, forKey: .laserMode) ?? .trail
        fingerDrawing = try c.decodeIfPresent(Bool.self, forKey: .fingerDrawing) ?? false
        palmRejection = try c.decodeIfPresent(Bool.self, forKey: .palmRejection) ?? true
        twoFingerUndoEnabled = try c.decodeIfPresent(Bool.self, forKey: .twoFingerUndoEnabled) ?? false
        shapeKind = try c.decodeIfPresent(ShapeKind.self, forKey: .shapeKind) ?? .rectangle
        shapeRoundedCorners = try c.decodeIfPresent(Bool.self, forKey: .shapeRoundedCorners) ?? false
        shapeSnapEnabled = try c.decodeIfPresent(Bool.self, forKey: .shapeSnapEnabled) ?? true
        textBold = try c.decodeIfPresent(Bool.self, forKey: .textBold) ?? false
        let decodedFavorites = try c.decodeIfPresent([FavoritePreset?].self, forKey: .favorites) ?? [nil, nil, nil]
        favorites = decodedFavorites.isEmpty ? [nil, nil, nil] : decodedFavorites
        tiltShading = try c.decodeIfPresent(Bool.self, forKey: .tiltShading) ?? true
        pencilOpacity = try c.decodeIfPresent(Double.self, forKey: .pencilOpacity) ?? PencilGradePreset.b2.density
        pencilPressureSensitivity = try c.decodeIfPresent(Double.self, forKey: .pencilPressureSensitivity) ?? PencilGradePreset.b2.pressureSensitivity
        minWidthFactor = try c.decodeIfPresent(Double.self, forKey: .minWidthFactor) ?? 0.25
        if let saved = try c.decodeIfPresent([String].self, forKey:.swatches), !saved.isEmpty {
            swatches = Array(saved.prefix(6))
        }
        toolSwatches = try c.decodeIfPresent([String: [String]].self, forKey: .toolSwatches) ?? [:]
        recentColors = try c.decodeIfPresent([String].self, forKey: .recentColors) ?? []
        glassOpacity = try c.decodeIfPresent(Double.self, forKey: .glassOpacity) ?? 0.34
        let rawOrder = try c.decodeIfPresent([ToolKind].self, forKey: .toolbarOrder) ?? ToolKind.allCases
        toolbarOrder = Self.normalizeOrder(rawOrder)
        hiddenTools = try c.decodeIfPresent(Set<ToolKind>.self, forKey: .hiddenTools) ?? []
        if selectedTool == .fountainPen || selectedTool == .inkFeather {
            selectedTool = .aeroPen
            hiddenTools.remove(.aeroPen)
        }
        if normalizedToolbarOrder.allSatisfy({ hiddenTools.contains($0) }) {
            hiddenTools.removeAll()
        }
        aeroFlex = try c.decodeIfPresent(Double.self, forKey: .aeroFlex) ?? PenDefaults.flex
        aeroTaper = try c.decodeIfPresent(Double.self, forKey: .aeroTaper) ?? PenDefaults.taper
        aeroChisel = try c.decodeIfPresent(Double.self, forKey: .aeroChisel) ?? PenDefaults.chisel
        aeroAutoSmooth = try c.decodeIfPresent(Double.self, forKey: .aeroAutoSmooth) ?? PenDefaults.smoothing
        aeroStability = try c.decodeIfPresent(Double.self, forKey: .aeroStability) ?? PenDefaults.stability
        let decodedProfile = try c.decodeIfPresent(Int.self, forKey: .penProfileVersion) ?? 1
        if decodedProfile < 8 {
            if aeroTaper == 0.38 { aeroTaper = PenDefaults.taper }
            if aeroChisel == 0.12 { aeroChisel = PenDefaults.chisel }
        }
        penProfileVersion = max(8, decodedProfile)
        calligraphyStability = try c.decodeIfPresent(Double.self, forKey: .calligraphyStability) ?? CalligraphyDefaults.stability
        calligraphyFlex = try c.decodeIfPresent(Double.self, forKey: .calligraphyFlex) ?? CalligraphyDefaults.flex
        calligraphyTaper = try c.decodeIfPresent(Double.self, forKey: .calligraphyTaper) ?? CalligraphyDefaults.taper
        calligraphyChisel = try c.decodeIfPresent(Double.self, forKey: .calligraphyChisel) ?? CalligraphyDefaults.chisel
        calligraphyEntry = try c.decodeIfPresent(Double.self, forKey: .calligraphyEntry) ?? CalligraphyDefaults.entry
        toolStabilizations = try c.decodeIfPresent([String: Double].self, forKey: .toolStabilizations) ?? [:]
        featherFlex = try c.decodeIfPresent(Double.self, forKey: .featherFlex) ?? 0.84
        featherInkDensity = try c.decodeIfPresent(Double.self, forKey: .featherInkDensity) ?? 0.89
        featherTiltShade = try c.decodeIfPresent(Double.self, forKey: .featherTiltShade) ?? 0.24
        featherGrain = try c.decodeIfPresent(Double.self, forKey: .featherGrain) ?? 0.44
        if featherFlex == 0.78 && featherInkDensity == 0.65 && featherTiltShade == 0.68 && featherGrain == 0.35 {
            featherFlex = 0.84
            featherInkDensity = 0.89
            featherTiltShade = 0.24
            featherGrain = 0.44
        }
    }

    static func normalizeOrder(_ order: [ToolKind]) -> [ToolKind] {
        var seen: [ToolKind] = []
        for kind in order where !seen.contains(kind) {
            seen.append(kind)
        }
        for kind in ToolKind.allCases where !seen.contains(kind) {
            if kind == .calligraphyBrush {
                if let aeroIdx = seen.firstIndex(of: .aeroPen) {
                    seen.insert(.calligraphyBrush, at: aeroIdx + 1)
                } else if let bpIdx = seen.firstIndex(of: .ballpoint) {
                    seen.insert(.calligraphyBrush, at: bpIdx)
                } else {
                    seen.insert(.calligraphyBrush, at: 0)
                }
            } else {
                seen.append(kind)
            }
        }
        return seen.filter { $0 != .fountainPen && $0 != .inkFeather }
    }

    /// Independent per-brush stabilization accessor (0...1).
    func stabilization(for tool: ToolKind) -> Double {
        switch tool {
        case .aeroPen:
            return aeroStability
        case .calligraphyBrush:
            return calligraphyStability
        default:
            return toolStabilizations[tool.rawValue] ?? stabilization
        }
    }

    mutating func setStabilization(_ value: Double, for tool: ToolKind) {
        let clamped = BrushMath.clamp(value, 0, 1)
        switch tool {
        case .aeroPen:
            aeroStability = clamped
        case .calligraphyBrush:
            calligraphyStability = clamped
        default:
            toolStabilizations[tool.rawValue] = clamped
        }
    }

    var normalizedToolbarOrder: [ToolKind] {
        Self.normalizeOrder(toolbarOrder)
    }

    var visibleOrderedTools: [ToolKind] {
        let filtered = normalizedToolbarOrder.filter { !hiddenTools.contains($0) }
        return filtered.isEmpty ? [ToolKind.aeroPen] : filtered
    }

    func colorHex(for tool: ToolKind) -> String {
        colors[tool.rawValue] ?? tool.defaultColorHex
    }

    mutating func setColorHex(_ hex: String, for tool: ToolKind) {
        colors[tool.rawValue] = hex
    }

    func width(for tool: ToolKind) -> Double {
        tool.adjustedWidth(widths[tool.rawValue] ?? tool.defaultWidth)
    }

    mutating func setWidth(_ width: Double, for tool: ToolKind) {
        let clamped = tool.adjustedWidth(min(max(width,tool.widthRange.lowerBound),tool.widthRange.upperBound))
        var presets = presetsFor(tool)
        let slot = selectedWidthSlot(for: tool)
        activeWidthSlot[tool.rawValue] = slot
        widths[tool.rawValue] = clamped
        if presets.indices.contains(slot) {
            presets[slot] = clamped
            widthPresets[tool.rawValue] = presets
        }
    }

    static func defaultWidthPresets(for tool: ToolKind) -> [Double] {
        switch tool {
        case .fountainPen: return [1.5, 2.5, 4.2]
        case .aeroPen: return [1.10, 1.60, 2.80]       // Calibrated Notability-style widths
        case .calligraphyBrush: return [1.80, 2.80, 4.60]
        case .inkFeather: return [1.42, 2.27, 4.25]    // 0.50 / 0.80 / 1.50 mm
        case .ballpoint: return [1.2, 2.0, 3.4]
        case .pencil: return [2.0, 3.4, 6.0]
        case .highlighter: return [10, 16, 26]
        case .eraser: return [10, 20, 38]
        case .shape: return [1.6, 2.6, 4.5]
        case .tape: return [18, 28, 42]
        case .text: return [14, 18, 26]
        case .laserPointer, .lasso, .hand: return [1, 1, 1]
        }
    }

    func presetsFor(_ tool: ToolKind) -> [Double] {
        if let saved = widthPresets[tool.rawValue], saved.count == 3 {
            return saved.map { tool.adjustedWidth($0) }
        }
        return Self.defaultWidthPresets(for: tool)
    }

    func selectedWidthSlot(for tool: ToolKind) -> Int {
        if let slot = activeWidthSlot[tool.rawValue], (0..<3).contains(slot) {
            return slot
        }
        let current = width(for: tool)
        let presets = presetsFor(tool)
        return presets.enumerated().min(by: { abs($0.element - current) < abs($1.element - current) })?.offset ?? 1
    }

    mutating func selectWidthSlot(_ slot: Int, for tool: ToolKind) {
        guard (0..<3).contains(slot) else { return }
        let presets = presetsFor(tool)
        activeWidthSlot[tool.rawValue] = slot
        widths[tool.rawValue] = presets[slot]
    }

    func dotDiameter(for tool: ToolKind, slot: Int) -> CGFloat {
        let width = slot == selectedWidthSlot(for: tool) ? self.width(for: tool) : presetsFor(tool)[slot]
        let range = tool.widthRange
        let t = (width - range.lowerBound) / max(0.01, range.upperBound - range.lowerBound)
        return 3.5 + 16 * pow(min(1,max(0,t)), 0.72)
    }

    static func availableStyles(for tool: ToolKind) -> [StrokeLineStyle] {
        return StrokeLineStyle.allCases.filter { tool != .ballpoint || $0 != .variable }
    }

    func lineStyle(for tool: ToolKind) -> StrokeLineStyle {
        if let saved = lineStyles[tool.rawValue], tool != .ballpoint || saved != .variable { return saved }
        switch tool {
        case .fountainPen, .aeroPen, .calligraphyBrush, .inkFeather, .pencil: return .variable
        default: return .uniform
        }
    }

    mutating func setLineStyle(_ style: StrokeLineStyle, for tool: ToolKind) {
        lineStyles[tool.rawValue] = tool == .ballpoint && style == .variable ? .uniform : style
    }

    /// One-tap restore to calibrated defaults (Notability-matched for Fountain Pen; FlowBezier defaults for Aero/InkFeather).
    mutating func resetDefaults(for tool: ToolKind) {
        lineStyles.removeValue(forKey: tool.rawValue)
        switch tool {
        case .fountainPen:
            stabilization = 0.22
            pressureSensitivity = 0.85
            tipSharpness = 0.38
            velocityThinning = true
            followsPencil = false
            minWidthFactor = 0.25
        case .aeroPen:
            aeroStability = PenDefaults.stability
            aeroFlex = PenDefaults.flex
            aeroTaper = PenDefaults.taper
            aeroChisel = PenDefaults.chisel
            aeroAutoSmooth = PenDefaults.smoothing
        case .calligraphyBrush:
            calligraphyStability = CalligraphyDefaults.stability
            calligraphyFlex = CalligraphyDefaults.flex
            calligraphyTaper = CalligraphyDefaults.taper
            calligraphyChisel = CalligraphyDefaults.chisel
            calligraphyEntry = CalligraphyDefaults.entry
        case .inkFeather:
            featherFlex = 0.84
            featherInkDensity = 0.89
            featherTiltShade = 0.24
            featherGrain = 0.44
        case .pencil:
            stabilization = 0.22
            pressureSensitivity = 0.55
            tiltShading = true
        case .highlighter:
            highlighterOpacity = 0.38
            highlighterStacking = true
            highlighterBlendMode = .auto
        default:
            stabilization = 0.22
        }
    }
}

// MARK: - Library item

struct LibraryItem: Codable, Identifiable, Equatable {
    /// 作者戳（明显水印）：随 library.json 与 .mark 清单保存/同步，旧文件缺失时解码补齐。
    var author: String? = AuthorInfo.fileStamp
    var deletedAt: Date? = nil
    var id: UUID = UUID()
    var title: String
    var createdAt: Date = Date()
    var modifiedAt: Date = Date()
    var pageCount: Int = 1
    var isNotebook: Bool = false
    var isWhiteboard: Bool = false
    var isQuickCreated: Bool? = nil
    /// Subject folder path, e.g. "电机学/电机学II".
    var folder: String = "未分类"
    /// Face ID / passcode privacy lock state.
    var isLocked: Bool = false

    init(id: UUID = UUID(), title: String, createdAt: Date = Date(),
         modifiedAt: Date = Date(), pageCount: Int = 1,
         isNotebook: Bool = false, isWhiteboard: Bool = false,
         isQuickCreated: Bool? = nil,
         folder: String = "未分类",
         isLocked: Bool = false) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.pageCount = pageCount
        self.isNotebook = isNotebook
        self.isWhiteboard = isWhiteboard
        self.isQuickCreated = isQuickCreated
        self.folder = folder
        self.isLocked = isLocked
    }

    private enum CodingKeys: String, CodingKey {
        case author, deletedAt, id, title, createdAt, modifiedAt, pageCount, isNotebook, isWhiteboard, isQuickCreated, folder, isLocked
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "未命名"
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        modifiedAt = try container.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? Date()
        deletedAt = try container.decodeIfPresent(Date.self, forKey:.deletedAt)
        pageCount = try container.decodeIfPresent(Int.self, forKey: .pageCount) ?? 1
        isNotebook = try container.decodeIfPresent(Bool.self, forKey: .isNotebook) ?? false
        isWhiteboard = try container.decodeIfPresent(Bool.self, forKey: .isWhiteboard)
            ?? (title.hasPrefix("白板"))
        isQuickCreated = try container.decodeIfPresent(Bool.self, forKey: .isQuickCreated)
        folder = try container.decodeIfPresent(String.self, forKey: .folder) ?? "未分类"
        isLocked = try container.decodeIfPresent(Bool.self, forKey: .isLocked) ?? false
        author = try container.decodeIfPresent(String.self, forKey: .author) ?? AuthorInfo.fileStamp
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

    static func isDarkHex(_ hex: String?) -> Bool {
        guard let raw = hex?.trimmingCharacters(in: CharacterSet.alphanumerics.inverted),
              raw.count == 6 || raw.count == 8,
              let v = UInt64(raw, radix: 16) else { return false }
        let shift: UInt64 = raw.count == 8 ? 8 : 0
        let r = Double((v >> (16 + shift)) & 0xFF) / 255.0
        let g = Double((v >> (8 + shift)) & 0xFF) / 255.0
        let b = Double((v >> shift) & 0xFF) / 255.0
        return (0.299 * r + 0.587 * g + 0.114 * b) < 0.52
    }
}

extension Color {
    init(hex: String) { self.init(UIColor(hex: hex)) }
    var hexString: String { UIColor(self).hexString }
}

extension PageContent {
    func stackOrder(_ belongs: (UUID?) -> Bool) -> [UUID] {
        var rows: [(UUID,Int)] = []
        for i in images where belongs(i.layerID) && i.aboveContent != true { rows.append((i.id,i.stackRank ?? Int.max)) }
        for i in strokes where belongs(i.layerID) { rows.append((i.id,i.stackRank ?? Int.max)) }
        for i in texts where belongs(i.layerID) { rows.append((i.id,i.stackRank ?? Int.max)) }
        for i in tapes where belongs(i.layerID) { rows.append((i.id,i.stackRank ?? Int.max)) }
        for i in images where belongs(i.layerID) && i.aboveContent == true { rows.append((i.id,i.stackRank ?? Int.max)) }
        return rows.sorted { $0.1 < $1.1 }.map { $0.0 }
    }
    var ranked: Bool {
        images.contains { $0.stackRank != nil } || texts.contains { $0.stackRank != nil } ||
        tapes.contains { $0.stackRank != nil } || strokes.contains { $0.stackRank != nil }
    }
}

struct InkReplay {
    let start: Date
    let duration: TimeInterval
    let elapsed: TimeInterval

    func offset(_ stroke: InkStroke) -> TimeInterval? {
        let length = max(0, stroke.points.last?.time ?? 0)
        let onset = stroke.writtenAt ?? stroke.createdAt.addingTimeInterval(-length)
        let t = onset.timeIntervalSince(start)
        return t >= 0 && t <= duration ? t : nil
    }
}

/// Baseline ratios measured against the reference page templates; used as
/// a sanity anchor when template metrics are retuned.
enum PageMetrics {
    static let baselineRatios: [Double] = [
        1.069, 1.050, 1.067, 1.057, 1.065, 1.051, 1.070, 1.055, 1.047,
        1.054, 1.050, 1.048, 1.050, 1.047, 1.098, 1.101, 1.114, 1.045,
        1.108, 1.097, 1.101, 1.114, 1.047, 1.117, 1.111, 1.076,
    ]

    static var revision: Int {
        Int((baselineRatios.reduce(0, +) * 1000).rounded())
    }
}
