import CoreGraphics
import Foundation
import UIKit

/// High-performance smart alignment & snapping engine modeled after Notability + GoodNotes 6.
/// Designed to run at 120Hz during drag/resize/rotate with O(N) scan over pre-collected visible bounds.
enum AlignmentGuideEngine {

    struct GuideLine: Equatable {
        enum Orientation { case horizontal, vertical }
        enum Style { case edgeSolid, centerDashed, spacing }

        let orientation: Orientation
        let style: Style
        let start: CGPoint
        let end: CGPoint
    }

    struct MoveSnapResult {
        let delta: CGPoint
        let guides: [GuideLine]
        let snappedX: Bool
        let snappedY: Bool
        let snapKeyX: String?
        let snapKeyY: String?
    }

    struct ResizeSnapResult {
        let rect: CGRect
        let guides: [GuideLine]
        let snappedX: Bool
        let snappedY: Bool
    }

    struct AngleSnapResult {
        let radians: CGFloat
        let snappedDegrees: Int?
    }

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "alignObjects") as? Bool ?? true
    }

    static var snapToGridEnabled: Bool {
        UserDefaults.standard.bool(forKey: "snapToGrid")
    }

    // MARK: - Move Snapping (Edges + Centers + Page Centerlines + Equal Spacing + Optional Grid)

    static func snapMove(
        movingRect: CGRect,
        candidates: [CGRect],
        pageBounds: CGRect?,
        template: PageTemplate,
        zoomScale: CGFloat,
        paperStyle: PaperStyle? = nil,
        isInfiniteWhiteboard: Bool = false
    ) -> MoveSnapResult {
        guard isEnabled, !movingRect.isNull else {
            return MoveSnapResult(delta: .zero, guides: [], snappedX: false, snappedY: false, snapKeyX: nil, snapKeyY: nil)
        }
        let threshold = 6.0 / max(zoomScale, 0.25)
        let pad: CGFloat = 14.0 / max(zoomScale, 0.5)

        var bestDX: CGFloat = 0
        var bestDistX = threshold + 0.001
        var xGuides: [GuideLine] = []
        var snapKeyX: String? = nil

        var bestDY: CGFloat = 0
        var bestDistY = threshold + 0.001
        var yGuides: [GuideLine] = []
        var snapKeyY: String? = nil

        let mMinX = movingRect.minX, mMidX = movingRect.midX, mMaxX = movingRect.maxX
        let mMinY = movingRect.minY, mMidY = movingRect.midY, mMaxY = movingRect.maxY
        let isThinX = movingRect.width < 10.0
        let isThinY = movingRect.height < 10.0

        // 1) Page centerlines (for paged PDF / Notebook documents)
        if let page = pageBounds, !page.isEmpty {
            let dCenterX = page.midX - mMidX
            if abs(dCenterX) < bestDistX {
                bestDistX = abs(dCenterX)
                bestDX = dCenterX
                snapKeyX = "page.midX"
                xGuides = [GuideLine(
                    orientation: .vertical,
                    style: .centerDashed,
                    start: CGPoint(x: page.midX, y: page.minY),
                    end: CGPoint(x: page.midX, y: page.maxY)
                )]
            }
            let dCenterY = page.midY - mMidY
            if abs(dCenterY) < bestDistY {
                bestDistY = abs(dCenterY)
                bestDY = dCenterY
                snapKeyY = "page.midY"
                yGuides = [GuideLine(
                    orientation: .horizontal,
                    style: .centerDashed,
                    start: CGPoint(x: page.minX, y: page.midY),
                    end: CGPoint(x: page.maxX, y: page.midY)
                )]
            }
        }

        // 2) Neighboring objects: left / center / right & top / middle / bottom alignment.
        // Thin lines (`width < 10` or `height < 10`) snap exclusively by their true geometric center
        // so the alignment guide always runs dead-center through the line instead of offset by stroke padding.
        for (idx, c) in candidates.enumerated() {
            let cThinX = c.width < 10.0
            let cThinY = c.height < 10.0
            let xPairs: [(CGFloat, CGFloat, GuideLine.Style, String)]
            if isThinX {
                xPairs = cThinX
                    ? [(c.midX, mMidX, .centerDashed, "cx-cx")]
                    : [
                        (c.midX, mMidX, .centerDashed, "cx-cx"),
                        (c.minX, mMidX, .edgeSolid, "l-cx"),
                        (c.maxX, mMidX, .edgeSolid, "r-cx")
                    ]
            } else if cThinX {
                xPairs = [
                    (c.midX, mMidX, .centerDashed, "cx-cx"),
                    (c.midX, mMinX, .edgeSolid, "cx-l"),
                    (c.midX, mMaxX, .edgeSolid, "cx-r")
                ]
            } else {
                xPairs = [
                    (c.midX, mMidX, .centerDashed, "cx-cx"),
                    (c.minX, mMinX, .edgeSolid, "l-l"),
                    (c.maxX, mMaxX, .edgeSolid, "r-r"),
                    (c.minX, mMaxX, .edgeSolid, "l-r"),
                    (c.maxX, mMinX, .edgeSolid, "r-l")
                ]
            }
            for (targetX, sourceX, style, tag) in xPairs {
                let d = targetX - sourceX
                let ad = abs(d)
                if ad < bestDistX - 0.05 {
                    bestDistX = ad
                    bestDX = d
                    snapKeyX = "obj.\(idx).\(tag)"
                    let minY = min(mMinY, c.minY) - pad
                    let maxY = max(mMaxY, c.maxY) + pad
                    xGuides = [GuideLine(
                        orientation: .vertical,
                        style: style,
                        start: CGPoint(x: targetX, y: minY),
                        end: CGPoint(x: targetX, y: maxY)
                    )]
                } else if abs(ad - bestDistX) <= 0.05 && abs(d - bestDX) <= 0.15 {
                    let minY = min(mMinY, c.minY) - pad
                    let maxY = max(mMaxY, c.maxY) + pad
                    xGuides.append(GuideLine(
                        orientation: .vertical,
                        style: style,
                        start: CGPoint(x: targetX, y: minY),
                        end: CGPoint(x: targetX, y: maxY)
                    ))
                }
            }

            let yPairs: [(CGFloat, CGFloat, GuideLine.Style, String)]
            if isThinY {
                yPairs = cThinY
                    ? [(c.midY, mMidY, .centerDashed, "cy-cy")]
                    : [
                        (c.midY, mMidY, .centerDashed, "cy-cy"),
                        (c.minY, mMidY, .edgeSolid, "t-cy"),
                        (c.maxY, mMidY, .edgeSolid, "b-cy")
                    ]
            } else if cThinY {
                yPairs = [
                    (c.midY, mMidY, .centerDashed, "cy-cy"),
                    (c.midY, mMinY, .edgeSolid, "cy-t"),
                    (c.midY, mMaxY, .edgeSolid, "cy-b")
                ]
            } else {
                yPairs = [
                    (c.midY, mMidY, .centerDashed, "cy-cy"),
                    (c.minY, mMinY, .edgeSolid, "t-t"),
                    (c.maxY, mMaxY, .edgeSolid, "b-b"),
                    (c.minY, mMaxY, .edgeSolid, "t-b"),
                    (c.maxY, mMinY, .edgeSolid, "b-t")
                ]
            }
            for (targetY, sourceY, style, tag) in yPairs {
                let d = targetY - sourceY
                let ad = abs(d)
                if ad < bestDistY - 0.05 {
                    bestDistY = ad
                    bestDY = d
                    snapKeyY = "obj.\(idx).\(tag)"
                    let minX = min(mMinX, c.minX) - pad
                    let maxX = max(mMaxX, c.maxX) + pad
                    yGuides = [GuideLine(
                        orientation: .horizontal,
                        style: style,
                        start: CGPoint(x: minX, y: targetY),
                        end: CGPoint(x: maxX, y: targetY)
                    )]
                } else if abs(ad - bestDistY) <= 0.05 && abs(d - bestDY) <= 0.15 {
                    let minX = min(mMinX, c.minX) - pad
                    let maxX = max(mMaxX, c.maxX) + pad
                    yGuides.append(GuideLine(
                        orientation: .horizontal,
                        style: style,
                        start: CGPoint(x: minX, y: targetY),
                        end: CGPoint(x: maxX, y: targetY)
                    ))
                }
            }
        }

        // 3) Equal-spacing snapping across row/column neighbors (GoodNotes 6 style)
        let rowNeighbors = candidates
            .filter { $0.maxY > mMinY - 12 && $0.minY < mMaxY + 12 }
            .sorted { $0.minX < $1.minX }
        if rowNeighbors.count >= 2 && bestDistX > threshold {
            // Check placing between A and B equidistantly
            for i in 0..<(rowNeighbors.count - 1) {
                let a = rowNeighbors[i], b = rowNeighbors[i + 1]
                let space = b.minX - a.maxX
                if space > movingRect.width + 6 {
                    let idealMidX = (a.maxX + b.minX) * 0.5
                    let d = idealMidX - mMidX
                    if abs(d) < bestDistX {
                        bestDistX = abs(d)
                        bestDX = d
                        snapKeyX = "space.midH.\(i)"
                        let snappedMinX = mMinX + d
                        let snappedMaxX = mMaxX + d
                        let y = mMidY
                        xGuides = [
                            GuideLine(orientation: .horizontal, style: .spacing, start: CGPoint(x: a.maxX, y: y), end: CGPoint(x: snappedMinX, y: y)),
                            GuideLine(orientation: .horizontal, style: .spacing, start: CGPoint(x: snappedMaxX, y: y), end: CGPoint(x: b.minX, y: y))
                        ]
                    }
                }
                // Check repeating gap(A, B) to the right of B or left of A
                let gap = b.minX - a.maxX
                if gap >= 4 && gap <= 320 {
                    let rightTarget = b.maxX + gap
                    let dR = rightTarget - mMinX
                    if abs(dR) < bestDistX {
                        bestDistX = abs(dR)
                        bestDX = dR
                        snapKeyX = "space.rightH.\(i)"
                        let y = mMidY
                        xGuides = [
                            GuideLine(orientation: .horizontal, style: .spacing, start: CGPoint(x: a.maxX, y: y), end: CGPoint(x: b.minX, y: y)),
                            GuideLine(orientation: .horizontal, style: .spacing, start: CGPoint(x: b.maxX, y: y), end: CGPoint(x: rightTarget, y: y))
                        ]
                    }
                    let leftTarget = a.minX - gap
                    let dL = leftTarget - mMaxX
                    if abs(dL) < bestDistX {
                        bestDistX = abs(dL)
                        bestDX = dL
                        snapKeyX = "space.leftH.\(i)"
                        let y = mMidY
                        xGuides = [
                            GuideLine(orientation: .horizontal, style: .spacing, start: CGPoint(x: leftTarget, y: y), end: CGPoint(x: a.minX, y: y)),
                            GuideLine(orientation: .horizontal, style: .spacing, start: CGPoint(x: a.maxX, y: y), end: CGPoint(x: b.minX, y: y))
                        ]
                    }
                }
            }
        }

        let colNeighbors = candidates
            .filter { $0.maxX > mMinX - 12 && $0.minX < mMaxX + 12 }
            .sorted { $0.minY < $1.minY }
        if colNeighbors.count >= 2 && bestDistY > threshold {
            for i in 0..<(colNeighbors.count - 1) {
                let a = colNeighbors[i], b = colNeighbors[i + 1]
                let space = b.minY - a.maxY
                if space > movingRect.height + 6 {
                    let idealMidY = (a.maxY + b.minY) * 0.5
                    let d = idealMidY - mMidY
                    if abs(d) < bestDistY {
                        bestDistY = abs(d)
                        bestDY = d
                        snapKeyY = "space.midV.\(i)"
                        let snappedMinY = mMinY + d
                        let snappedMaxY = mMaxY + d
                        let x = mMidX
                        yGuides = [
                            GuideLine(orientation: .vertical, style: .spacing, start: CGPoint(x: x, y: a.maxY), end: CGPoint(x: x, y: snappedMinY)),
                            GuideLine(orientation: .vertical, style: .spacing, start: CGPoint(x: x, y: snappedMaxY), end: CGPoint(x: x, y: b.minY))
                        ]
                    }
                }
                let gap = b.minY - a.maxY
                if gap >= 4 && gap <= 320 {
                    let bottomTarget = b.maxY + gap
                    let dB = bottomTarget - mMinY
                    if abs(dB) < bestDistY {
                        bestDistY = abs(dB)
                        bestDY = dB
                        snapKeyY = "space.downV.\(i)"
                        let x = mMidX
                        yGuides = [
                            GuideLine(orientation: .vertical, style: .spacing, start: CGPoint(x: x, y: a.maxY), end: CGPoint(x: x, y: b.minY)),
                            GuideLine(orientation: .vertical, style: .spacing, start: CGPoint(x: x, y: b.maxY), end: CGPoint(x: x, y: bottomTarget))
                        ]
                    }
                    let topTarget = a.minY - gap
                    let dT = topTarget - mMaxY
                    if abs(dT) < bestDistY {
                        bestDistY = abs(dT)
                        bestDY = dT
                        snapKeyY = "space.upV.\(i)"
                        let x = mMidX
                        yGuides = [
                            GuideLine(orientation: .vertical, style: .spacing, start: CGPoint(x: x, y: topTarget), end: CGPoint(x: x, y: a.minY)),
                            GuideLine(orientation: .vertical, style: .spacing, start: CGPoint(x: x, y: a.maxY), end: CGPoint(x: x, y: b.minY))
                        ]
                    }
                }
            }
        }

        // 4) Paper grid / dot-lattice / ruled-line snapping (exact match to `StrokeRenderer.drawTemplate`
        //    and `MetalWhiteboardView.wbTemplateFragment` spacing & origin, prioritizing true object CENTER).
        let effTemplate = (paperStyle?.template == .none ? template : (paperStyle?.template ?? template))
        if snapToGridEnabled && effTemplate != .none {
            let spacing = CGFloat(max(12.0, min(64.0, paperStyle?.lineSpacing ?? 28.0)))
            let gridThreshold = min(threshold, 6.0 / max(zoomScale, 0.3))
            let originX: CGFloat
            let originY: CGFloat
            if isInfiniteWhiteboard || pageBounds == nil {
                // `MetalWhiteboardView.wbTemplateFragment` places lined, grid, and dotted lattices at exact `k * spacing`.
                originX = 0
                originY = 0
            } else if let page = pageBounds {
                switch effTemplate {
                case .grid:
                    originX = page.minX + page.width.truncatingRemainder(dividingBy: spacing) * 0.5
                    originY = page.minY + page.height.truncatingRemainder(dividingBy: spacing) * 0.5
                case .dotted:
                    originX = page.minX + max(spacing * 0.5, page.width.truncatingRemainder(dividingBy: spacing) * 0.5)
                    originY = page.minY + max(spacing * 0.5, page.height.truncatingRemainder(dividingBy: spacing) * 0.5)
                case .lined:
                    let narrow = UserDefaults.standard.bool(forKey: "narrowMargins")
                    originX = page.minX
                    originY = page.minY + (narrow ? max(38, round(page.height * 0.048)) : max(58, round(page.height * 0.072)))
                default:
                    originX = page.minX
                    originY = page.minY
                }
            } else {
                originX = 0
                originY = 0
            }

            if (effTemplate == .grid || effTemplate == .dotted) && bestDistX > threshold {
                let xAnchors: [(CGFloat, GuideLine.Style, CGFloat, String)] = isThinX
                    ? [(mMidX, .centerDashed, 0.0, "cx")]
                    : [
                        (mMidX, .centerDashed, 0.0, "cx"),
                        (mMinX, .edgeSolid, 1.0, "min"),
                        (mMaxX, .edgeSolid, 1.0, "max")
                    ]
                var bestGridScoreX = gridThreshold + 10.0
                var bestGridDX: CGFloat = 0
                var bestGridDistX = gridThreshold + 0.001
                var bestGridTargetX: CGFloat = 0
                var bestGridStyleX: GuideLine.Style = .centerDashed
                var bestGridTagX = "cx"
                for (anchorX, style, bias, tag) in xAnchors {
                    let targetX = round((anchorX - originX) / spacing) * spacing + originX
                    let d = targetX - anchorX
                    let ad = abs(d)
                    if ad < gridThreshold && (ad + bias) < bestGridScoreX {
                        bestGridScoreX = ad + bias
                        bestGridDistX = ad
                        bestGridDX = d
                        bestGridTargetX = targetX
                        bestGridStyleX = style
                        bestGridTagX = tag
                    }
                }
                if bestGridDistX < gridThreshold {
                    bestDistX = bestGridDistX
                    bestDX = bestGridDX
                    snapKeyX = "grid.x.\(bestGridTagX).\(Int(round(bestGridTargetX)))"
                    xGuides = [GuideLine(
                        orientation: .vertical,
                        style: bestGridStyleX,
                        start: CGPoint(x: bestGridTargetX, y: mMinY - pad * 1.4),
                        end: CGPoint(x: bestGridTargetX, y: mMaxY + pad * 1.4)
                    )]
                }
            }
            if bestDistY > threshold {
                let yAnchors: [(CGFloat, GuideLine.Style, CGFloat, String)]
                if isThinY {
                    yAnchors = [(mMidY, .centerDashed, 0.0, "cy")]
                } else if effTemplate == .lined {
                    yAnchors = [
                        (mMaxY, .edgeSolid, 0.0, "base"),
                        (mMidY, .centerDashed, 0.5, "cy"),
                        (mMinY, .edgeSolid, 1.0, "top")
                    ]
                } else {
                    yAnchors = [
                        (mMidY, .centerDashed, 0.0, "cy"),
                        (mMinY, .edgeSolid, 1.0, "min"),
                        (mMaxY, .edgeSolid, 1.0, "max")
                    ]
                }
                var bestGridScoreY = gridThreshold + 10.0
                var bestGridDY: CGFloat = 0
                var bestGridDistY = gridThreshold + 0.001
                var bestGridTargetY: CGFloat = 0
                var bestGridStyleY: GuideLine.Style = .centerDashed
                var bestGridTagY = "cy"
                for (anchorY, style, bias, tag) in yAnchors {
                    let targetY = round((anchorY - originY) / spacing) * spacing + originY
                    let d = targetY - anchorY
                    let ad = abs(d)
                    if ad < gridThreshold && (ad + bias) < bestGridScoreY {
                        bestGridScoreY = ad + bias
                        bestGridDistY = ad
                        bestGridDY = d
                        bestGridTargetY = targetY
                        bestGridStyleY = style
                        bestGridTagY = tag
                    }
                }
                if bestGridDistY < gridThreshold {
                    bestDistY = bestGridDistY
                    bestDY = bestGridDY
                    snapKeyY = "grid.y.\(bestGridTagY).\(Int(round(bestGridTargetY)))"
                    yGuides = [GuideLine(
                        orientation: .horizontal,
                        style: bestGridStyleY,
                        start: CGPoint(x: mMinX - pad * 1.4, y: bestGridTargetY),
                        end: CGPoint(x: mMaxX + pad * 1.4, y: bestGridTargetY)
                    )]
                }
            }
        }

        let snappedX = bestDistX <= threshold
        let snappedY = bestDistY <= threshold
        return MoveSnapResult(
            delta: CGPoint(x: snappedX ? bestDX : 0, y: snappedY ? bestDY : 0),
            guides: (snappedX ? xGuides : []) + (snappedY ? yGuides : []),
            snappedX: snappedX,
            snappedY: snappedY,
            snapKeyX: snappedX ? snapKeyX : nil,
            snapKeyY: snappedY ? snapKeyY : nil
        )
    }

    // MARK: - Resize Edge Snapping

    static func snapResize(
        rect: CGRect,
        movingLeft: Bool,
        movingTop: Bool,
        candidates: [CGRect],
        pageBounds: CGRect?,
        zoomScale: CGFloat
    ) -> ResizeSnapResult {
        guard isEnabled, !rect.isNull, !rect.isEmpty else {
            return ResizeSnapResult(rect: rect, guides: [], snappedX: false, snappedY: false)
        }
        let threshold = 6.0 / max(zoomScale, 0.25)
        let pad: CGFloat = 14.0 / max(zoomScale, 0.5)
        var out = rect
        var guides: [GuideLine] = []
        var snappedX = false
        var snappedY = false

        let activeX = movingLeft ? rect.minX : rect.maxX
        var bestDX: CGFloat = 0
        var bestDistX = threshold + 0.001
        var xGuide: GuideLine?

        let activeY = movingTop ? rect.minY : rect.maxY
        var bestDY: CGFloat = 0
        var bestDistY = threshold + 0.001
        var yGuide: GuideLine?

        if let page = pageBounds, !page.isEmpty {
            let dcx = page.midX - activeX
            if abs(dcx) < bestDistX {
                bestDistX = abs(dcx)
                bestDX = dcx
                xGuide = GuideLine(orientation: .vertical, style: .centerDashed,
                                   start: CGPoint(x: page.midX, y: page.minY),
                                   end: CGPoint(x: page.midX, y: page.maxY))
            }
            let dcy = page.midY - activeY
            if abs(dcy) < bestDistY {
                bestDistY = abs(dcy)
                bestDY = dcy
                yGuide = GuideLine(orientation: .horizontal, style: .centerDashed,
                                   start: CGPoint(x: page.minX, y: page.midY),
                                   end: CGPoint(x: page.maxX, y: page.midY))
            }
        }

        for c in candidates {
            for (targetX, style) in [(c.minX, GuideLine.Style.edgeSolid), (c.maxX, .edgeSolid), (c.midX, .centerDashed)] {
                let d = targetX - activeX
                if abs(d) < bestDistX {
                    bestDistX = abs(d)
                    bestDX = d
                    xGuide = GuideLine(orientation: .vertical, style: style,
                                       start: CGPoint(x: targetX, y: min(rect.minY, c.minY) - pad),
                                       end: CGPoint(x: targetX, y: max(rect.maxY, c.maxY) + pad))
                }
            }
            for (targetY, style) in [(c.minY, GuideLine.Style.edgeSolid), (c.maxY, .edgeSolid), (c.midY, .centerDashed)] {
                let d = targetY - activeY
                if abs(d) < bestDistY {
                    bestDistY = abs(d)
                    bestDY = d
                    yGuide = GuideLine(orientation: .horizontal, style: style,
                                       start: CGPoint(x: min(rect.minX, c.minX) - pad, y: targetY),
                                       end: CGPoint(x: max(rect.maxX, c.maxX) + pad, y: targetY))
                }
            }
        }

        if bestDistX <= threshold {
            if movingLeft {
                let newW = out.width - bestDX
                if newW >= 48 {
                    out.origin.x += bestDX
                    out.size.width = newW
                    snappedX = true
                    if let xGuide { guides.append(xGuide) }
                }
            } else {
                let newW = out.width + bestDX
                if newW >= 48 {
                    out.size.width = newW
                    snappedX = true
                    if let xGuide { guides.append(xGuide) }
                }
            }
        }
        if bestDistY <= threshold {
            if movingTop {
                let newH = out.height - bestDY
                if newH >= 24 {
                    out.origin.y += bestDY
                    out.size.height = newH
                    snappedY = true
                    if let yGuide { guides.append(yGuide) }
                }
            } else {
                let newH = out.height + bestDY
                if newH >= 24 {
                    out.size.height = newH
                    snappedY = true
                    if let yGuide { guides.append(yGuide) }
                }
            }
        }
        return ResizeSnapResult(rect: out, guides: guides, snappedX: snappedX, snappedY: snappedY)
    }

    // MARK: - Rotation Angle Snapping (0° / 45° / 90° / 135° / 180°)

    static func snapRotation(_ radians: CGFloat) -> AngleSnapResult {
        guard radians.isFinite else { return AngleSnapResult(radians: 0, snappedDegrees: nil) }
        guard isEnabled else { return AngleSnapResult(radians: radians, snappedDegrees: nil) }
        var deg = (radians * 180.0 / .pi).truncatingRemainder(dividingBy: 360.0)
        if deg > 180 { deg -= 360 }
        if deg <= -180 { deg += 360 }
        let targets: [CGFloat] = [-180, -135, -90, -45, 0, 45, 90, 135, 180]
        for t in targets {
            if abs(deg - t) <= 4.0 {
                let normalized = t == -180 ? 180 : Int(t)
                return AngleSnapResult(radians: t * .pi / 180.0, snappedDegrees: normalized)
            }
        }
        return AngleSnapResult(radians: radians, snappedDegrees: nil)
    }

    // MARK: - Straight Line / Arrow Orthogonal & 45° Angle Snapping

    static func snapLineEndpoint(from start: CGPoint, to end: CGPoint) -> (point: CGPoint, guide: GuideLine?) {
        guard isEnabled else { return (end, nil) }
        let dx = end.x - start.x
        let dy = end.y - start.y
        let dist = hypot(dx, dy)
        guard dist >= 10 else { return (end, nil) }
        let angle = atan2(dy, dx)
        let step = CGFloat.pi / 4.0 // 45 deg increments (0, 45, 90, 135, 180...)
        let nearest = round(angle / step) * step
        let diffDeg = abs(angle - nearest) * 180.0 / .pi
        guard diffDeg <= 4.5 else { return (end, nil) }
        let snapped = CGPoint(x: start.x + dist * cos(nearest), y: start.y + dist * sin(nearest))
        let isHorizontal = abs(sin(nearest)) < 0.01
        let isVertical = abs(cos(nearest)) < 0.01
        if isHorizontal || isVertical {
            let guide = GuideLine(
                orientation: isHorizontal ? .horizontal : .vertical,
                style: .centerDashed,
                start: start,
                end: snapped
            )
            return (snapped, guide)
        }
        return (snapped, nil)
    }

    /// Crisp horizontal/vertical hard snapping (< 3 deg) for straight lines detected by
    /// shape-recognition brushes. Keeps the dragged endpoint strictly tracking the pen tip
    /// everywhere outside the < 3 deg snap zone, and uses orthogonal projection when snapped
    /// so the endpoint stays as close as possible to the Pencil tip.
    static func snapDetectedLineEndpoint(
        from start: CGPoint,
        to end: CGPoint,
        lockedAxis: GuideLine.Orientation?,
        initialHold: Bool = false
    ) -> (point: CGPoint, lockedAxis: GuideLine.Orientation?, guide: GuideLine?) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let dist = hypot(dx, dy)
        guard dist >= 10 else { return (end, nil, nil) }

        let angle = atan2(dy, dx)
        let halfPi = CGFloat.pi / 2.0
        let degPerRad: CGFloat = 180.0 / .pi

        func signedAngleDelta(_ a: CGFloat, _ target: CGFloat) -> CGFloat {
            var d = (a - target).truncatingRemainder(dividingBy: 2.0 * .pi)
            if d > .pi { d -= 2.0 * .pi }
            if d < -.pi { d += 2.0 * .pi }
            return d
        }

        // Small release hysteresis (3.5 deg) once locked prevents boundary flicker without feeling sticky.
        if let axis = lockedAxis {
            let candidates: [CGFloat] = axis == .horizontal ? [0, .pi, -.pi] : [halfPi, -halfPi]
            let bestTarget = candidates.min(by: { abs(signedAngleDelta(angle, $0)) < abs(signedAngleDelta(angle, $1)) }) ?? 0
            let diffDeg = abs(signedAngleDelta(angle, bestTarget)) * degPerRad
            if diffDeg <= 3.5 {
                // Orthogonal projection keeps the endpoint as close as possible to the pen tip.
                let snapped = axis == .horizontal
                    ? CGPoint(x: end.x, y: start.y)
                    : CGPoint(x: start.x, y: end.y)
                let guide = GuideLine(orientation: axis, style: .centerDashed, start: start, end: snapped)
                return (snapped, axis, guide)
            }
        }

        let nearestAxisIndex = Int(round(angle / halfPi))
        let nearestAxisAngle = CGFloat(nearestAxisIndex) * halfPi
        let diffDeg = abs(signedAngleDelta(angle, nearestAxisAngle)) * degPerRad
        guard diffDeg < 3.0 else { return (end, nil, nil) }

        let isHorizontal = (nearestAxisIndex % 2 == 0)
        let axis: GuideLine.Orientation = isHorizontal ? .horizontal : .vertical
        let snapped = isHorizontal
            ? CGPoint(x: end.x, y: start.y)
            : CGPoint(x: start.x, y: end.y)
        let guide = GuideLine(orientation: axis, style: .centerDashed, start: start, end: snapped)
        return (snapped, axis, guide)
    }
}

/// Notability-style object attachment anchor detection & dynamic connector routing for
/// Images, Text Boxes, and 2D Shapes (8 perimeter corners/midpoints + center anchor).
enum ObjectAnchorEngine {

    struct AnchorPoint: Equatable {
        let binding: ShapeEndpointBinding
        let point: CGPoint
        let normal: CGPoint
        var key: String { "\(binding.targetID.uuidString).\(binding.anchor.rawValue)" }
    }

    struct ObjectTarget {
        let id: UUID
        let kind: ShapeEndpointBinding.TargetKind
        let corners: [CGPoint] // [TL, TR, BR, BL]
        let bounds: CGRect
        let anchors: [AnchorPoint] // 8 perimeter + 1 center
    }

    static func anchorsForOrientedQuad(
        corners c: [CGPoint],
        rotation: CGFloat,
        targetID: UUID,
        kind: ShapeEndpointBinding.TargetKind
    ) -> [AnchorPoint] {
        guard c.count >= 4 else { return [] }
        let tl = c[0], tr = c[1], br = c[2], bl = c[3]
        let tc = CGPoint(x: (tl.x + tr.x) * 0.5, y: (tl.y + tr.y) * 0.5)
        let mr = CGPoint(x: (tr.x + br.x) * 0.5, y: (tr.y + br.y) * 0.5)
        let bc = CGPoint(x: (br.x + bl.x) * 0.5, y: (br.y + bl.y) * 0.5)
        let ml = CGPoint(x: (bl.x + tl.x) * 0.5, y: (bl.y + tl.y) * 0.5)
        let center = CGPoint(x: (tl.x + br.x) * 0.5, y: (tl.y + br.y) * 0.5)

        let diag = CGFloat(1.0 / sqrt(2.0))
        func rot(_ vx: CGFloat, _ vy: CGFloat) -> CGPoint {
            guard abs(rotation) > 1e-5 else { return CGPoint(x: vx, y: vy) }
            let cs = cos(rotation), sn = sin(rotation)
            return CGPoint(x: vx * cs - vy * sn, y: vx * sn + vy * cs)
        }

        let specs: [(ShapeEndpointBinding.AnchorSlot, CGPoint, CGPoint)] = [
            (.topLeft, tl, rot(-diag, -diag)),
            (.topCenter, tc, rot(0, -1)),
            (.topRight, tr, rot(diag, -diag)),
            (.middleRight, mr, rot(1, 0)),
            (.bottomRight, br, rot(diag, diag)),
            (.bottomCenter, bc, rot(0, 1)),
            (.bottomLeft, bl, rot(-diag, diag)),
            (.middleLeft, ml, rot(-1, 0)),
            (.center, center, .zero)
        ]
        return specs.map { slot, pt, n in
            AnchorPoint(
                binding: ShapeEndpointBinding(targetKind: kind, targetID: targetID, anchor: slot),
                point: pt,
                normal: n
            )
        }
    }

    static func target(for image: ImageAnnotation) -> ObjectTarget {
        let rot = CGFloat(image.rotation ?? 0)
        let xf = CGAffineTransform(translationX: image.x, y: image.y).rotated(by: rot)
        let corners = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: image.width, y: 0),
            CGPoint(x: image.width, y: image.height),
            CGPoint(x: 0, y: image.height)
        ].map { $0.applying(xf) }
        return ObjectTarget(
            id: image.id,
            kind: .image,
            corners: corners,
            bounds: InkGeometry.bounds(of: corners),
            anchors: anchorsForOrientedQuad(corners: corners, rotation: rot, targetID: image.id, kind: .image)
        )
    }

    static func target(for text: TextAnnotation) -> ObjectTarget {
        let rot = CGFloat(text.rotation ?? 0)
        var unrot = text
        unrot.rotation = nil
        let rect = StrokeRenderer.actualTextRect(unrot)
        let origin = CGPoint(x: text.x, y: text.y)
        let xf = CGAffineTransform(translationX: origin.x, y: origin.y)
            .rotated(by: rot)
            .translatedBy(x: -origin.x, y: -origin.y)
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY)
        ].map { abs(rot) > 1e-5 ? $0.applying(xf) : $0 }
        return ObjectTarget(
            id: text.id,
            kind: .text,
            corners: corners,
            bounds: InkGeometry.bounds(of: corners),
            anchors: anchorsForOrientedQuad(corners: corners, rotation: rot, targetID: text.id, kind: .text)
        )
    }

    static func target(for shape: InkStroke) -> ObjectTarget? {
        guard let kind = shape.shapeKind,
              !kind.isConnectorTool,
              shape.points.count >= 2 else { return nil }
        let pts = shape.points.map(\.cgPoint)
        let rot = CGFloat(shape.shapeRotation ?? 0)
        let rawBox = InkGeometry.bounds(of: pts)
        let corners: [CGPoint]
        if abs(rot) < 1e-5 {
            corners = [
                CGPoint(x: rawBox.minX, y: rawBox.minY),
                CGPoint(x: rawBox.maxX, y: rawBox.minY),
                CGPoint(x: rawBox.maxX, y: rawBox.maxY),
                CGPoint(x: rawBox.minX, y: rawBox.maxY)
            ]
        } else {
            let center = CGPoint(x: rawBox.midX, y: rawBox.midY)
            let toLocal = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: -rot)
                .translatedBy(x: -center.x, y: -center.y)
            let localBox = InkGeometry.bounds(of: pts.map { $0.applying(toLocal) })
            let toWorld = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: rot)
                .translatedBy(x: -center.x, y: -center.y)
            corners = [
                CGPoint(x: localBox.minX, y: localBox.minY),
                CGPoint(x: localBox.maxX, y: localBox.minY),
                CGPoint(x: localBox.maxX, y: localBox.maxY),
                CGPoint(x: localBox.minX, y: localBox.maxY)
            ].map { $0.applying(toWorld) }
        }
        return ObjectTarget(
            id: shape.id,
            kind: .shape,
            corners: corners,
            bounds: InkGeometry.bounds(of: corners),
            anchors: anchorsForOrientedQuad(corners: corners, rotation: rot, targetID: shape.id, kind: .shape)
        )
    }

    static func collectTargets(
        in content: PageContent,
        editableLayers: Set<UUID>? = nil,
        defaultLayerID: UUID? = nil,
        excludingStrokeID: UUID? = nil
    ) -> [ObjectTarget] {
        func isEditableLayer(_ lid: UUID?) -> Bool {
            guard let editableLayers else { return true }
            return editableLayers.contains(lid ?? defaultLayerID ?? UUID())
        }
        var out: [ObjectTarget] = []
        out.reserveCapacity(content.images.count + content.texts.count + 8)
        for img in content.images where isEditableLayer(img.layerID) {
            out.append(target(for: img))
        }
        for txt in content.texts where isEditableLayer(txt.layerID) {
            out.append(target(for: txt))
        }
        for st in content.strokes where st.id != excludingStrokeID && isEditableLayer(st.layerID) {
            if let t = target(for: st) { out.append(t) }
        }
        return out
    }

    static func snapEndpoint(
        _ point: CGPoint,
        in targets: [ObjectTarget],
        zoomScale: CGFloat,
        excludingTargetID: UUID? = nil
    ) -> (point: CGPoint, snapped: AnchorPoint?, nearbyTargets: [ObjectTarget]) {
        let z = max(zoomScale, 0.25)
        let snapDist = min(24.0, max(6.0, 15.0 / z))
        let revealPad = min(72.0, max(24.0, 44.0 / z))

        var nearby: [ObjectTarget] = []
        var bestAnchor: AnchorPoint? = nil
        var bestDist = snapDist + 0.001

        for tgt in targets {
            let expanded = tgt.bounds.insetBy(dx: -revealPad, dy: -revealPad)
            if expanded.contains(point) {
                nearby.append(tgt)
            }
            if let excludingTargetID, tgt.id == excludingTargetID { continue }
            guard tgt.bounds.insetBy(dx: -snapDist, dy: -snapDist).contains(point) else { continue }
            for anchor in tgt.anchors {
                let d = hypot(anchor.point.x - point.x, anchor.point.y - point.y)
                // Slight tie-break preference for perimeter anchors over center when practically overlapping on small objects
                let effD = anchor.binding.anchor == .center ? (d + 0.5) : d
                if d < snapDist && effD < bestDist {
                    bestDist = effD
                    bestAnchor = anchor
                }
            }
        }
        return (bestAnchor?.point ?? point, bestAnchor, nearby)
    }

    static func resolveBinding(_ binding: ShapeEndpointBinding, in content: PageContent) -> AnchorPoint? {
        let tgt: ObjectTarget?
        switch binding.targetKind {
        case .image:
            tgt = content.images.first(where: { $0.id == binding.targetID }).map(target(for:))
        case .text:
            tgt = content.texts.first(where: { $0.id == binding.targetID }).map(target(for:))
        case .shape:
            tgt = content.strokes.first(where: { $0.id == binding.targetID }).flatMap(target(for:))
        }
        return tgt?.anchors.first(where: { $0.binding.anchor == binding.anchor })
    }
}

extension PageContent {
    /// Recomputes geometry for any connector strokes (`.curve` / `.line` / `.arrow`) attached to moved,
    /// resized, or rotated Images, Text Boxes, or 2D Shapes. Pass `movedAloneStrokeIDs` when a connector
    /// itself was dragged without its target object so its stale binding cleanly detaches.
    mutating func recomputeAttachedConnectors(detachingMovedStrokeIDs: Set<UUID> = [], movedObjectIDs: Set<UUID>? = nil) {
        guard strokes.contains(where: { $0.startBinding != nil || $0.endBinding != nil }) else { return }
        for i in strokes.indices {
            guard let kind = strokes[i].shapeKind, kind.isConnectorTool,
                  strokes[i].startBinding != nil || strokes[i].endBinding != nil else { continue }
            let id = strokes[i].id
            if detachingMovedStrokeIDs.contains(id) {
                if let sb = strokes[i].startBinding, movedObjectIDs?.contains(sb.targetID) != true {
                    strokes[i].startBinding = nil
                }
                if let eb = strokes[i].endBinding, movedObjectIDs?.contains(eb.targetID) != true {
                    strokes[i].endBinding = nil
                }
            }
            let curStart = strokes[i].points.first?.cgPoint ?? .zero
            let curEnd = strokes[i].points.last?.cgPoint ?? curStart

            var p0 = curStart
            var n0: CGPoint? = nil
            if let sb = strokes[i].startBinding {
                if let resolved = ObjectAnchorEngine.resolveBinding(sb, in: self) {
                    p0 = resolved.point
                    n0 = resolved.normal
                } else {
                    strokes[i].startBinding = nil
                }
            }

            var p1 = (kind == .arrow && strokes[i].points.count >= 2) ? strokes[i].points[1].cgPoint : curEnd
            var n1: CGPoint? = nil
            if let eb = strokes[i].endBinding {
                if let resolved = ObjectAnchorEngine.resolveBinding(eb, in: self) {
                    p1 = resolved.point
                    n1 = resolved.normal
                } else {
                    strokes[i].endBinding = nil
                }
            }

            guard strokes[i].startBinding != nil || strokes[i].endBinding != nil else { continue }
            let tpl = strokes[i].points.first ?? InkPoint(x: 0, y: 0, pressure: 0.6, altitude: 1, azimuth: 0, time: 0)
            func wrapPts(_ coords: [CGPoint]) -> [InkPoint] {
                coords.map { InkPoint(x: $0.x, y: $0.y, pressure: tpl.pressure, altitude: tpl.altitude, azimuth: tpl.azimuth, time: 0) }
            }
            switch kind {
            case .line:
                strokes[i].points = wrapPts([p0, p1])
            case .arrow:
                strokes[i].points = wrapPts(InkGeometry.shapePoints(kind: .arrow, from: p0, to: p1))
            case .curve:
                let midBias = CGPoint(x: strokes[i].curveMidOffsetX ?? 0, y: strokes[i].curveMidOffsetY ?? 0)
                let routed = InkGeometry.curvedConnectorPoints(from: p0, startNormal: n0, to: p1, endNormal: n1, midOffset: midBias)
                strokes[i].points = wrapPts(routed.points)
                strokes[i].curveControl1 = InkPoint(x: routed.c1.x, y: routed.c1.y, pressure: tpl.pressure, altitude: tpl.altitude, azimuth: 0, time: 0)
                strokes[i].curveControl2 = InkPoint(x: routed.c2.x, y: routed.c2.y, pressure: tpl.pressure, altitude: tpl.altitude, azimuth: 0, time: 0)
            default:
                break
            }
        }
    }
}
