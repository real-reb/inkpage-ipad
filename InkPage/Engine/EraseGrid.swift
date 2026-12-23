import UIKit

/// High-throughput spatial hash grid for 20,000–50,000+ strokes (eraser, lasso selection, viewport culling).
/// Stable slot numbers preserve layer order even when a stroke splits many times.
final class EraseGrid {
    private(set) var original: [InkStroke]
    private(set) var boxes: [CGRect]
    private var cells: [Int64: [Int]] = [:]
    private var large: [Int] = []
    private var edits: [Int: [InkStroke]] = [:]
    /// Generation-stamp deduplication array avoids allocating `Set<Int>` on every query.
    private var visitStamp: [UInt32] = []
    private var currentStamp: UInt32 = 0
    var changed: Bool { !edits.isEmpty }

    @inline(__always)
    private static func cellKey(_ x: Int, _ y: Int) -> Int64 {
        (Int64(x) << 32) | Int64(UInt32(bitPattern: Int32(y)))
    }

    init(_ strokes: [InkStroke]) {
        original = strokes
        boxes = []
        boxes.reserveCapacity(strokes.count)
        cells.reserveCapacity(max(64, strokes.count / 3))
        visitStamp = [UInt32](repeating: 0, count: strokes.count)
        for i in strokes.indices {
            let box = InkGeometry.strokeBounds(strokes[i]).insetBy(dx: -3, dy: -3)
            boxes.append(box)
            indexSlot(i, box: box)
        }
    }

    /// O(1) incremental insertion when a new stroke is committed, avoiding full spatial-grid rebuilds.
    func append(_ stroke: InkStroke) {
        let index = original.count
        original.append(stroke)
        let box = InkGeometry.strokeBounds(stroke).insetBy(dx: -3, dy: -3)
        boxes.append(box)
        visitStamp.append(0)
        indexSlot(index, box: box)
    }

    /// Batch incremental insertion for high-density vectorized stroke commits.
    func append(contentsOf newStrokes: [InkStroke]) {
        guard !newStrokes.isEmpty else { return }
        let start = original.count
        original.append(contentsOf: newStrokes)
        boxes.reserveCapacity(original.count)
        visitStamp.append(contentsOf: repeatElement(0, count: newStrokes.count))
        for offset in newStrokes.indices {
            let idx = start + offset
            let box = InkGeometry.strokeBounds(newStrokes[offset]).insetBy(dx: -3, dy: -3)
            boxes.append(box)
            indexSlot(idx, box: box)
        }
    }

    private func indexSlot(_ index: Int, box: CGRect) {
        guard !box.isNull, !box.isInfinite, box.width < 8192, box.height < 8192 else {
            large.append(index)
            return
        }
        let x0 = Int(floor(box.minX / 96)), x1 = Int(floor(box.maxX / 96))
        let y0 = Int(floor(box.minY / 96)), y1 = Int(floor(box.maxY / 96))
        guard (x1 - x0 + 1) * (y1 - y0 + 1) <= 128 else {
            large.append(index)
            return
        }
        for x in x0...x1 {
            for y in y0...y1 {
                cells[Self.cellKey(x, y), default: []].append(index)
            }
        }
    }

    func candidates(in rect: CGRect) -> [Int] {
        guard !rect.isNull, !rect.isInfinite, rect.width < 8192, rect.height < 8192 else {
            return boxes.indices.filter { boxes[$0].intersects(rect) }
        }
        let x0 = Int(floor(rect.minX / 96)), x1 = Int(floor(rect.maxX / 96))
        let y0 = Int(floor(rect.minY / 96)), y1 = Int(floor(rect.maxY / 96))
        guard (x1 - x0 + 1) * (y1 - y0 + 1) <= 256 else {
            return boxes.indices.filter { boxes[$0].intersects(rect) }
        }

        currentStamp &+= 1
        if currentStamp == 0 {
            for i in visitStamp.indices { visitStamp[i] = 0 }
            currentStamp = 1
        }
        let stamp = currentStamp
        var hits = [Int]()
        hits.reserveCapacity(64)

        for idx in large {
            if visitStamp[idx] != stamp {
                visitStamp[idx] = stamp
                if boxes[idx].intersects(rect) { hits.append(idx) }
            }
        }
        for x in x0...x1 {
            for y in y0...y1 {
                guard let slots = cells[Self.cellKey(x, y)] else { continue }
                for idx in slots where visitStamp[idx] != stamp {
                    visitStamp[idx] = stamp
                    if boxes[idx].intersects(rect) { hits.append(idx) }
                }
            }
        }
        hits.sort()
        return hits
    }

    func replace(_ index: Int, with pieces: [InkStroke]) { edits[index] = pieces }
    func resetEdits() { edits.removeAll(keepingCapacity: true) }
    func pieces(_ index: Int) -> [InkStroke] { edits[index] ?? [original[index]] }
    func visible(in rect: CGRect) -> [InkStroke] {
        let ids = candidates(in: rect)
        var out = [InkStroke]()
        out.reserveCapacity(ids.count)
        for idx in ids {
            if let parts = edits[idx] { out.append(contentsOf: parts) }
            else { out.append(original[idx]) }
        }
        return out
    }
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
