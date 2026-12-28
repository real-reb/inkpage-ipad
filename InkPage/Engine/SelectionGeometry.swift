import UIKit

extension PageContent {
    mutating func renewIDs(layer: UUID?) {
        var groups: [UUID: UUID] = [:]
        var objectIDs: [UUID: UUID] = [:]
        func mapped(_ old: UUID?) -> UUID? {
            guard let old else { return nil }
            if groups[old] == nil { groups[old] = UUID() }
            return groups[old]
        }
        for i in strokes.indices {
            strokes[i].stackRank = nil
            let newID = UUID()
            objectIDs[strokes[i].id] = newID
            strokes[i].id = newID
            strokes[i].groupID = mapped(strokes[i].groupID)
            if let layer { strokes[i].layerID = layer }
        }
        for i in texts.indices {
            texts[i].stackRank = nil
            let newID = UUID()
            objectIDs[texts[i].id] = newID
            texts[i].id = newID
            texts[i].groupID = mapped(texts[i].groupID)
            if let layer { texts[i].layerID = layer }
        }
        for i in images.indices {
            images[i].stackRank = nil
            let newID = UUID()
            objectIDs[images[i].id] = newID
            images[i].id = newID
            images[i].groupID = mapped(images[i].groupID)
            if let layer { images[i].layerID = layer }
        }
        for i in tapes.indices {
            tapes[i].stackRank = nil
            tapes[i].id = UUID()
            tapes[i].groupID = mapped(tapes[i].groupID)
            if let layer { tapes[i].layerID = layer }
        }
        for i in strokes.indices {
            if var sb = strokes[i].startBinding {
                if let mappedTarget = objectIDs[sb.targetID] {
                    sb.targetID = mappedTarget
                    strokes[i].startBinding = sb
                } else {
                    strokes[i].startBinding = nil
                }
            }
            if var eb = strokes[i].endBinding {
                if let mappedTarget = objectIDs[eb.targetID] {
                    eb.targetID = mappedTarget
                    strokes[i].endBinding = eb
                } else {
                    strokes[i].endBinding = nil
                }
            }
        }
    }

    mutating func transformAll(by transform: CGAffineTransform, scale: Double, angle: Double,
                               selection: LassoSelection? = nil) {
        func convert(_ input: InkPoint) -> InkPoint {
            var output = input
            let p = input.cgPoint.applying(transform)
            output.x = p.x
            output.y = p.y
            output.azimuth += angle
            return output
        }
        for i in strokes.indices where selection?.strokeIDs.contains(strokes[i].id) != false {
            strokes[i].points = strokes[i].points.map(convert)
            strokes[i].baseWidth *= scale
            if let c1 = strokes[i].curveControl1 { strokes[i].curveControl1 = convert(c1) }
            if let c2 = strokes[i].curveControl2 { strokes[i].curveControl2 = convert(c2) }
            if let mx = strokes[i].curveMidOffsetX, let my = strokes[i].curveMidOffsetY {
                let dv = CGSize(width: mx, height: my).applying(transform)
                strokes[i].curveMidOffsetX = dv.width
                strokes[i].curveMidOffsetY = dv.height
            }
            if let spine = strokes[i].bakedSpine {
                let count = spine.count
                strokes[i].bakedSpine = spine.enumerated().map { idx, node in
                    let pt = CGPoint(x: node.x, y: node.y).applying(transform)
                    // Anisotropic width scaling: transform the local unit normal perpendicular to the
                    // stroke tangent so non-uniformly stretched images/shapes scale overlaid stroke
                    // widths accurately along the stretch axis (reduces to `scale` for uniform scale).
                    let localScale: Double
                    if count >= 2 {
                        let prev = spine[max(0, idx - 1)]
                        let next = spine[min(count - 1, idx + 1)]
                        let tx = next.x - prev.x
                        let ty = next.y - prev.y
                        let tLen = hypot(tx, ty)
                        if tLen > 1e-6 {
                            let nx = -ty / tLen
                            let ny = tx / tLen
                            let tnx = Double(transform.a) * nx + Double(transform.c) * ny
                            let tny = Double(transform.b) * nx + Double(transform.d) * ny
                            localScale = max(0.05, hypot(tnx, tny))
                        } else {
                            localScale = scale
                        }
                    } else {
                        localScale = scale
                    }
                    return BakedInkNode(x: pt.x, y: pt.y, w: node.w * localScale)
                }
            }
            if strokes[i].tool == .shape || strokes[i].shapeKind != nil {
                strokes[i].shapeRotation = (strokes[i].shapeRotation ?? 0) + angle
            }
        }
        for i in tapes.indices where selection?.tapeIDs.contains(tapes[i].id) != false {
            tapes[i].points = tapes[i].points.map(convert)
            tapes[i].width *= scale
        }
        for i in texts.indices where selection?.textIDs.contains(texts[i].id) != false {
            let p = CGPoint(x: texts[i].x, y: texts[i].y).applying(transform)
            texts[i].x = p.x
            texts[i].y = p.y
            if selection?.count == 1 && angle == 0 && (transform.a != 1 || transform.d != 1) && transform.a > 0 && transform.d > 0 {
                let rect = StrokeRenderer.actualTextRect(texts[i])
                texts[i].width = max(20,rect.width * transform.a)
                texts[i].minimumHeight = max(12,rect.height * transform.d)
                continue
            }
            texts[i].width *= scale
            texts[i].fontSize *= scale
            if let height = texts[i].minimumHeight { texts[i].minimumHeight = height*scale }
            texts[i].rotation = (texts[i].rotation ?? 0) + angle
        }
        for i in images.indices where selection?.imageIDs.contains(images[i].id) != false {
            let p = CGPoint(x: images[i].x, y: images[i].y).applying(transform)
            images[i].x = p.x
            images[i].y = p.y
            images[i].width *= scale
            images[i].height *= scale
            images[i].rotation = (images[i].rotation ?? 0) + angle
        }
    }

    /// Computes the world-space transform that mirrors points across an image's own local X or Y axis.
    static func imageFlipTransform(for image: ImageAnnotation, horizontal: Bool) -> CGAffineTransform {
        let angle = image.rotation ?? 0
        let toWorld = CGAffineTransform(translationX: image.x, y: image.y).rotated(by: angle)
        let cx = image.width * 0.5
        let cy = image.height * 0.5
        let localFlip = CGAffineTransform(translationX: cx, y: cy)
            .scaledBy(x: horizontal ? -1 : 1, y: horizontal ? 1 : -1)
            .translatedBy(x: -cx, y: -cy)
        return toWorld.inverted().concatenating(localFlip).concatenating(toWorld)
    }

    /// Exact 2D segment-vs-axis-aligned-rect intersection (Liang-Barsky slab test).
    private static func segmentIntersectsRect(_ a: CGPoint, _ b: CGPoint, rect: CGRect) -> Bool {
        if rect.contains(a) || rect.contains(b) { return true }
        let dx = b.x - a.x
        let dy = b.y - a.y
        var tMin: CGFloat = 0.0
        var tMax: CGFloat = 1.0

        let p: [CGFloat] = [-dx, dx, -dy, dy]
        let q: [CGFloat] = [a.x - rect.minX, rect.maxX - a.x, a.y - rect.minY, rect.maxY - a.y]
        for i in 0..<4 {
            if abs(p[i]) < 1e-8 {
                if q[i] < 0 { return false }
            } else {
                let t = q[i] / p[i]
                if p[i] < 0 {
                    if t > tMax { return false }
                    if t > tMin { tMin = t }
                } else {
                    if t < tMin { return false }
                    if t < tMax { tMax = t }
                }
            }
        }
        return tMin <= tMax
    }

    /// Returns true if ANY part of the polyline (any sample point or connecting segment)
    /// intersects `localRect` after transforming into local space.
    private static func polylineIntersectsLocalRect(
        _ pts: [InkPoint],
        toLocal: CGAffineTransform,
        localRect: CGRect
    ) -> Bool {
        guard !pts.isEmpty else { return false }
        var prev = pts[0].cgPoint.applying(toLocal)
        if localRect.contains(prev) { return true }
        for i in 1..<pts.count {
            let curr = pts[i].cgPoint.applying(toLocal)
            if segmentIntersectsRect(prev, curr, rect: localRect) {
                return true
            }
            prev = curr
        }
        return false
    }

    /// Returns editable strokes, texts, and tapes visually overlaid on top of any selected image(s)
    /// or closed shape(s). Any stroke/tape/text that overlaps the image or shape even partially
    /// (any sample point or segment inside) is included as a whole so partial annotations never
    /// get left behind. Does NOT include objects already in `base`.
    func overlaidCompanions(
        for base: LassoSelection,
        editableLayerIDs: Set<UUID>? = nil,
        defaultLayerID: UUID? = nil
    ) -> LassoSelection {
        var result = LassoSelection(pageIndex: base.pageIndex)
        guard !base.imageIDs.isEmpty || !base.strokeIDs.isEmpty else { return result }

        func isLayerEditable(_ layerID: UUID?) -> Bool {
            guard let editableLayerIDs else { return true }
            guard let resolved = layerID ?? defaultLayerID else { return false }
            return editableLayerIDs.contains(resolved)
        }

        // Case 1: All selected images
        for imageID in base.imageIDs {
            guard let image = images.first(where: { $0.id == imageID }),
                  image.width > 1, image.height > 1 else { continue }
            let angle = image.rotation ?? 0
            // Matches StrokeRenderer.rotatedBounds / drawImage (rotation around top-left origin).
            let toWorld = CGAffineTransform(translationX: image.x, y: image.y).rotated(by: angle)
            let toLocal = toWorld.inverted()
            let localRect = CGRect(x: 0, y: 0, width: image.width, height: image.height).insetBy(dx: -2, dy: -2)
            let worldBounds = StrokeRenderer.rotatedBounds(
                CGRect(x: image.x, y: image.y, width: image.width, height: image.height),
                image.rotation
            ).insetBy(dx: -4, dy: -4)

            func isAboveImage(stackRank: Int?) -> Bool {
                if image.aboveContent == true {
                    guard let imgRank = image.stackRank, let candRank = stackRank else { return false }
                    return candRank > imgRank
                }
                if let imgRank = image.stackRank, let candRank = stackRank {
                    return candRank > imgRank
                }
                // By default, strokes/texts/tapes draw on top of images.
                return true
            }

            for stroke in strokes where !base.strokeIDs.contains(stroke.id) && isLayerEditable(stroke.layerID) && isAboveImage(stackRank: stroke.stackRank) {
                guard InkGeometry.strokeBounds(stroke).intersects(worldBounds) else { continue }
                if Self.polylineIntersectsLocalRect(stroke.points, toLocal: toLocal, localRect: localRect) {
                    result.strokeIDs.insert(stroke.id)
                }
            }
            for tape in tapes where !base.tapeIDs.contains(tape.id) && isLayerEditable(tape.layerID) && isAboveImage(stackRank: tape.stackRank) {
                guard InkGeometry.bounds(of: tape.points.map(\.cgPoint)).insetBy(dx: -tape.width, dy: -tape.width).intersects(worldBounds) else { continue }
                if Self.polylineIntersectsLocalRect(tape.points, toLocal: toLocal, localRect: localRect) {
                    result.tapeIDs.insert(tape.id)
                }
            }
            for text in texts where !base.textIDs.contains(text.id) && isLayerEditable(text.layerID) && isAboveImage(stackRank: text.stackRank) {
                let rect = StrokeRenderer.actualTextRect(text)
                guard rect.intersects(worldBounds) else { continue }
                let corners = [
                    CGPoint(x: rect.minX, y: rect.minY).applying(toLocal),
                    CGPoint(x: rect.maxX, y: rect.minY).applying(toLocal),
                    CGPoint(x: rect.maxX, y: rect.maxY).applying(toLocal),
                    CGPoint(x: rect.minX, y: rect.maxY).applying(toLocal)
                ]
                let localTextBounds = InkGeometry.bounds(of: corners)
                if localTextBounds.intersects(localRect) {
                    result.textIDs.insert(text.id)
                }
            }
        }

        // Case 2: All selected closed shape strokes (skip 1D line / arrow)
        for shapeID in base.strokeIDs {
            guard let shapeIdx = strokes.firstIndex(where: { $0.id == shapeID }) else { continue }
            let shape = strokes[shapeIdx]
            guard (shape.tool == .shape || shape.shapeKind != nil),
                  shape.shapeKind != .line,
                  shape.shapeKind != .arrow,
                  shape.points.count >= 3 else { continue }

            let pts = shape.points.map(\.cgPoint)
            let rawBox = InkGeometry.bounds(of: pts)
            guard rawBox.width > 4, rawBox.height > 4 else { continue }
            let angle = CGFloat(shape.shapeRotation ?? 0)
            let center = CGPoint(x: rawBox.midX, y: rawBox.midY)
            let toLocal: CGAffineTransform
            let localRect: CGRect
            if abs(angle) > 1e-5 {
                toLocal = CGAffineTransform(translationX: center.x, y: center.y)
                    .rotated(by: -angle)
                    .translatedBy(x: -center.x, y: -center.y)
                localRect = InkGeometry.bounds(of: pts.map { $0.applying(toLocal) }).insetBy(dx: -2, dy: -2)
            } else {
                toLocal = .identity
                localRect = rawBox.insetBy(dx: -2, dy: -2)
            }
            let worldBounds = rawBox.insetBy(dx: -4, dy: -4)

            func isAboveShape(strokeIndex: Int?, stackRank: Int?, isNonStrokeOverlay: Bool) -> Bool {
                if let shapeRank = shape.stackRank, let candRank = stackRank {
                    return candRank > shapeRank
                }
                if let strokeIndex {
                    return strokeIndex > shapeIdx
                }
                return isNonStrokeOverlay
            }

            for (idx, stroke) in strokes.enumerated() where !base.strokeIDs.contains(stroke.id) && isLayerEditable(stroke.layerID) {
                guard isAboveShape(strokeIndex: idx, stackRank: stroke.stackRank, isNonStrokeOverlay: false) else { continue }
                guard InkGeometry.strokeBounds(stroke).intersects(worldBounds) else { continue }
                if Self.polylineIntersectsLocalRect(stroke.points, toLocal: toLocal, localRect: localRect) {
                    result.strokeIDs.insert(stroke.id)
                }
            }
            for tape in tapes where !base.tapeIDs.contains(tape.id) && isLayerEditable(tape.layerID) {
                guard isAboveShape(strokeIndex: nil, stackRank: tape.stackRank, isNonStrokeOverlay: true) else { continue }
                guard InkGeometry.bounds(of: tape.points.map(\.cgPoint)).insetBy(dx: -tape.width, dy: -tape.width).intersects(worldBounds) else { continue }
                if Self.polylineIntersectsLocalRect(tape.points, toLocal: toLocal, localRect: localRect) {
                    result.tapeIDs.insert(tape.id)
                }
            }
            for text in texts where !base.textIDs.contains(text.id) && isLayerEditable(text.layerID) {
                guard isAboveShape(strokeIndex: nil, stackRank: text.stackRank, isNonStrokeOverlay: true) else { continue }
                let rect = StrokeRenderer.actualTextRect(text)
                guard rect.intersects(worldBounds) else { continue }
                let corners = [
                    CGPoint(x: rect.minX, y: rect.minY).applying(toLocal),
                    CGPoint(x: rect.maxX, y: rect.minY).applying(toLocal),
                    CGPoint(x: rect.maxX, y: rect.maxY).applying(toLocal),
                    CGPoint(x: rect.minX, y: rect.maxY).applying(toLocal)
                ]
                let localTextBounds = InkGeometry.bounds(of: corners)
                if localTextBounds.intersects(localRect) {
                    result.textIDs.insert(text.id)
                }
            }
        }
        return result
    }

    /// Returns `base` merged with any overlaid editable companions (strokes/texts/tapes on top of a single image/shape).
    func selectionWithOverlaidContent(
        for base: LassoSelection,
        editableLayerIDs: Set<UUID>? = nil,
        defaultLayerID: UUID? = nil
    ) -> LassoSelection {
        let companions = overlaidCompanions(for: base, editableLayerIDs: editableLayerIDs, defaultLayerID: defaultLayerID)
        guard !companions.isEmpty else { return base }
        var merged = base
        merged.strokeIDs.formUnion(companions.strokeIDs)
        merged.textIDs.formUnion(companions.textIDs)
        merged.imageIDs.formUnion(companions.imageIDs)
        merged.tapeIDs.formUnion(companions.tapeIDs)
        return merged
    }
}
