import UIKit

extension PageContent {
    mutating func renewIDs(layer: UUID?) {
        var groups: [UUID: UUID] = [:]
        func mapped(_ old: UUID?) -> UUID? {
            guard let old else { return nil }
            if groups[old] == nil { groups[old] = UUID() }
            return groups[old]
        }
        for i in strokes.indices {
            strokes[i].stackRank = nil
            strokes[i].id = UUID()
            strokes[i].groupID = mapped(strokes[i].groupID)
            if let layer { strokes[i].layerID = layer }
        }
        for i in texts.indices {
            texts[i].stackRank = nil
            texts[i].id = UUID()
            texts[i].groupID = mapped(texts[i].groupID)
            if let layer { texts[i].layerID = layer }
        }
        for i in images.indices {
            images[i].stackRank = nil
            images[i].id = UUID()
            images[i].groupID = mapped(images[i].groupID)
            if let layer { images[i].layerID = layer }
        }
        for i in tapes.indices {
            tapes[i].stackRank = nil
            tapes[i].id = UUID()
            tapes[i].groupID = mapped(tapes[i].groupID)
            if let layer { tapes[i].layerID = layer }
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
}
