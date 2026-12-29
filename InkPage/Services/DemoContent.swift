import Foundation
import UIKit

/// Seeds a demo notebook (launch argument `-InkPageDemo`) so the interface
/// and brush rendering can be previewed in the simulator / screenshots.
extension DocumentStore {
    func demoItem() -> LibraryItem {
        if let existing = items.first(where: { $0.title == "Markable Demo" }) {
            return existing
        }
        guard let item = createNotebook(template: .lined) else {
            return LibraryItem(title: "Markable Demo", pageCount: 1, isNotebook: true)
        }
        rename(item, to: "Markable Demo")
        var ink = DocumentInkData(template: .lined)
        let baseLayer = InkLayer(name: "Layer 1")
        let annotationLayer = InkLayer(name: "Annotations")
        ink.layers = [baseLayer, annotationLayer]
        ink.activeLayerID = annotationLayer.id
        var content = Self.demoContent()
        for index in content.strokes.indices {
            content.strokes[index].layerID =
                content.strokes[index].tool == .shape
                ? annotationLayer.id : baseLayer.id
        }
        for index in content.texts.indices {
            content.texts[index].layerID = annotationLayer.id
        }
        for index in content.tapes.indices {
            content.tapes[index].layerID = annotationLayer.id
        }
        ink.setContent(content, for: 0)
        try? saveInk(ink, for: item)
        var renamed = item
        renamed.title = "Markable Demo"
        return renamed
    }

    private static func stroke(tool: ToolKind, color: String, width: Double,
                               points: [CGPoint],
                               pressure: (Int) -> Double = { _ in 0.6 }) -> InkStroke {
        InkStroke(
            tool: tool, colorHex: color, baseWidth: width,
            pressureSensitivity: 0.55, nibAngleDegrees: 45, tipSharpness: 0.6,
            velocityThinning: true,
            points: points.enumerated().map { index, point in
                InkPoint(x: point.x, y: point.y, pressure: pressure(index),
                         altitude: 1.1, azimuth: 0.6, time: Double(index) * 0.016)
            })
    }

    private static func wave(from start: CGPoint, length: Double,
                             amplitude: Double, waves: Double,
                             count: Int = 90) -> [CGPoint] {
        (0..<count).map { index in
            let t = Double(index) / Double(count - 1)
            return CGPoint(x: start.x + length * t,
                           y: start.y + amplitude * sin(t * waves * 2 * .pi))
        }
    }

    static func demoContent() -> PageContent {
        var content = PageContent()

        // Highlighter under ink.
        content.strokes.append(stroke(
            tool: .highlighter, color: "#FFD60A", width: 16,
            points: wave(from: CGPoint(x: 70, y: 150), length: 330,
                         amplitude: 3, waves: 1)))

        // Fountain pen signature-like flourish with pressure variation.
        content.strokes.append(stroke(
            tool: .fountainPen, color: "#1C1C1E", width: 3.2,
            points: wave(from: CGPoint(x: 70, y: 148), length: 330,
                         amplitude: 26, waves: 3.2, count: 140),
            pressure: { 0.35 + 0.6 * abs(sin(Double($0) / 18)) }))
        content.strokes.append(stroke(
            tool: .fountainPen, color: "#0A5CFF", width: 2.6,
            points: wave(from: CGPoint(x: 70, y: 220), length: 420,
                         amplitude: 18, waves: 4, count: 150),
            pressure: { 0.4 + 0.55 * abs(cos(Double($0) / 15)) }))

        // Ballpoint steady line.
        content.strokes.append(stroke(
            tool: .ballpoint, color: "#0A5CFF", width: 1.8,
            points: wave(from: CGPoint(x: 70, y: 280), length: 400,
                         amplitude: 10, waves: 5, count: 140)))

        // Pencil shading hatch.
        for row in 0..<5 {
            content.strokes.append(stroke(
                tool: .pencil, color: "#3A3A3C", width: 3.4,
                points: wave(from: CGPoint(x: 70, y: 330 + Double(row) * 16),
                             length: 240, amplitude: 5, waves: 6, count: 110),
                pressure: { _ in 0.45 + Double(row) * 0.1 }))
        }

        // Shape: ellipse + arrow.
        content.strokes.append(stroke(
            tool: .shape, color: "#FF3B30", width: 2.5,
            points: InkGeometry.shapePoints(kind: .ellipse,
                                            from: CGPoint(x: 360, y: 320),
                                            to: CGPoint(x: 520, y: 410))))
        content.strokes.append(stroke(
            tool: .shape, color: "#34C759", width: 2.5,
            points: InkGeometry.shapePoints(kind: .arrow,
                                            from: CGPoint(x: 80, y: 470),
                                            to: CGPoint(x: 300, y: 420))))

        // Calligraphy brush: pressure-driven wolf-hair strokes.
        content.strokes.append(stroke(
            tool: .calligraphyBrush, color: "#1C1C1E", width: 5.2,
            points: wave(from: CGPoint(x: 70, y: 640), length: 420,
                         amplitude: 16, waves: 2.2, count: 160),
            pressure: { 0.15 + 0.8 * abs(sin(Double($0) / 22)) }))

        content.texts.append(TextAnnotation(
            text: "Welcome to Markable\nTry the calligraphy brush, lasso and smart fill",
            x: 70, y: 60, width: 420, fontSize: 24,
            colorHex: "#1C1C1E", bold: true))
        content.texts.append(TextAnnotation(
            text: "Tap the tape to reveal what is hidden underneath ↓",
            x: 70, y: 520, width: 340, fontSize: 17,
            colorHex: "#AF52DE", bold: false))

        content.tapes.append(TapeAnnotation(
            points: wave(from: CGPoint(x: 80, y: 575), length: 260,
                         amplitude: 2, waves: 1, count: 30).map {
                InkPoint(x: $0.x, y: $0.y, pressure: 0.5,
                         altitude: 1, azimuth: 0, time: 0)
            },
            width: 30, colorHex: "#FFCC99", revealed: false))
        return content
    }
}
