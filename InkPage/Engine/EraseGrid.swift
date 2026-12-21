import UIKit

/// Stable slot numbers preserve layer order even when a stroke splits many times.
final class EraseGrid {
    private struct Cell: Hashable { let x: Int; let y: Int }
    private(set) var original: [InkStroke]
    private(set) var boxes: [CGRect]
    private var cells: [Cell: [Int]] = [:]
    private var large: [Int] = []
    private var edits: [Int: [InkStroke]] = [:]
    var changed: Bool { !edits.isEmpty }

    init(_ strokes: [InkStroke]) {
        original = strokes
        boxes = strokes.map { InkGeometry.strokeBounds($0).insetBy(dx: -3, dy: -3) }
        for i in boxes.indices {
            guard let keys = keys(for: boxes[i]) else { large.append(i); continue }
            for key in keys { cells[key, default: []].append(i) }
        }
    }

    /// O(1) incremental insertion when a new stroke is committed, avoiding full spatial-grid rebuilds.
    func append(_ stroke: InkStroke) {
        let index = original.count
        original.append(stroke)
        let box = InkGeometry.strokeBounds(stroke).insetBy(dx: -3, dy: -3)
        boxes.append(box)
        if let keys = keys(for: box) {
            for key in keys { cells[key, default: []].append(index) }
        } else {
            large.append(index)
        }
    }

    private func keys(for box: CGRect) -> [Cell]? {
        guard !box.isNull, !box.isInfinite, box.width < 8192, box.height < 8192 else { return nil }
        let x0 = Int(floor(box.minX / 96)), x1 = Int(floor(box.maxX / 96))
        let y0 = Int(floor(box.minY / 96)), y1 = Int(floor(box.maxY / 96))
        guard (x1-x0+1)*(y1-y0+1) <= 128 else { return nil }
        var result: [Cell] = []
        for x in x0...x1 {
            for y in y0...y1 { result.append(Cell(x:x,y:y)) }
        }
        return result
    }

    func candidates(in rect: CGRect) -> [Int] {
        guard let keys = keys(for: rect) else { return boxes.indices.filter { boxes[$0].intersects(rect) } }
        var indices = Set(large)
        for key in keys { if let slots = cells[key] { indices.formUnion(slots) } }
        return indices.filter { boxes[$0].intersects(rect) }.sorted()
    }

    func replace(_ index: Int, with pieces: [InkStroke]) { edits[index] = pieces }
    func resetEdits() { edits.removeAll(keepingCapacity: true) }
    func pieces(_ index: Int) -> [InkStroke] { edits[index] ?? [original[index]] }
    func visible(in rect: CGRect) -> [InkStroke] { candidates(in: rect).flatMap { pieces($0) } }
    func finalStrokes() -> [InkStroke] {
        var result: [InkStroke] = []
        result.reserveCapacity(original.count)
        for i in original.indices {
            if let parts = edits[i] { result.append(contentsOf: parts) }
            else { result.append(original[i]) }
        }
        return result
    }
}
