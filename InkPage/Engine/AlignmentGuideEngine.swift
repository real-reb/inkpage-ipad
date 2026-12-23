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
        zoomScale: CGFloat
    ) -> MoveSnapResult {
        guard isEnabled, !movingRect.isNull, !movingRect.isEmpty else {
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

        // 2) Neighboring objects: left / center / right & top / middle / bottom alignment
        for (idx, c) in candidates.enumerated() {
            let xPairs: [(CGFloat, CGFloat, GuideLine.Style, String)] = [
                (c.minX, mMinX, .edgeSolid, "l-l"),
                (c.maxX, mMaxX, .edgeSolid, "r-r"),
                (c.minX, mMaxX, .edgeSolid, "l-r"),
                (c.maxX, mMinX, .edgeSolid, "r-l"),
                (c.midX, mMidX, .centerDashed, "cx-cx")
            ]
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

            let yPairs: [(CGFloat, CGFloat, GuideLine.Style, String)] = [
                (c.minY, mMinY, .edgeSolid, "t-t"),
                (c.maxY, mMaxY, .edgeSolid, "b-b"),
                (c.minY, mMaxY, .edgeSolid, "t-b"),
                (c.maxY, mMinY, .edgeSolid, "b-t"),
                (c.midY, mMidY, .centerDashed, "cy-cy")
            ]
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

        // 4) Optional paper grid/ruled-line snapping (28pt template grid)
        if snapToGridEnabled && template != .none {
            let spacing: CGFloat = 28.0
            let gridThreshold = min(threshold, 5.0 / max(zoomScale, 0.3))
            if (template == .grid || template == .dotted) && bestDistX > threshold {
                let offset = template == .dotted ? spacing * 0.5 : 0
                let nearestMinX = round((mMinX - offset) / spacing) * spacing + offset
                let d = nearestMinX - mMinX
                if abs(d) < gridThreshold {
                    bestDistX = abs(d)
                    bestDX = d
                    snapKeyX = "grid.x.\(Int(round(nearestMinX)))"
                }
            }
            if bestDistY > threshold {
                let offset = template == .dotted ? spacing * 0.5 : 0
                let nearestMinY = round((mMinY - offset) / spacing) * spacing + offset
                let d = nearestMinY - mMinY
                if abs(d) < gridThreshold {
                    bestDistY = abs(d)
                    bestDY = d
                    snapKeyY = "grid.y.\(Int(round(nearestMinY)))"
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
        guard isEnabled else { return AngleSnapResult(radians: radians, snappedDegrees: nil) }
        var deg = radians * 180.0 / .pi
        while deg > 180 { deg -= 360 }
        while deg <= -180 { deg += 360 }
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

    /// Smooth horizontal/vertical magnetic snapping for straight lines detected by
    /// shape-recognition brushes (pen, fountain pen, aero pen, pencil, highlighter, tape, etc.).
    /// Uses a smoothstep magnetic pull-in zone so approaching horizontal/vertical feels
    /// silky-smooth, plus hysteresis once locked so adjusting length never jitters.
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
            var d = a - target
            while d > .pi { d -= 2.0 * .pi }
            while d < -.pi { d += 2.0 * .pi }
            return d
        }

        // 1. Hysteresis hold while already locked to horizontal or vertical (<= 8.0 deg)
        if let axis = lockedAxis {
            let candidates: [CGFloat] = axis == .horizontal ? [0, .pi, -.pi] : [halfPi, -halfPi]
            let bestTarget = candidates.min(by: { abs(signedAngleDelta(angle, $0)) < abs(signedAngleDelta(angle, $1)) }) ?? 0
            let diffDeg = abs(signedAngleDelta(angle, bestTarget)) * degPerRad
            if diffDeg <= 8.0 {
                let snapped = axis == .horizontal
                    ? CGPoint(x: start.x + (dx >= 0 ? dist : -dist), y: start.y)
                    : CGPoint(x: start.x, y: start.y + (dy >= 0 ? dist : -dist))
                let guide = GuideLine(orientation: axis, style: .centerDashed, start: start, end: snapped)
                return (snapped, axis, guide)
            }
        }

        // 2. Nearest orthogonal axis (0, 90, 180, -90 deg)
        let nearestAxisIndex = Int(round(angle / halfPi))
        let nearestAxisAngle = CGFloat(nearestAxisIndex) * halfPi
        let signedDiff = signedAngleDelta(angle, nearestAxisAngle)
        let diffDeg = abs(signedDiff) * degPerRad
        let isHorizontal = (nearestAxisIndex % 2 == 0)
        let axis: GuideLine.Orientation = isHorizontal ? .horizontal : .vertical

        let lockThreshold: CGFloat = initialHold ? 6.5 : 5.5
        let magnetOuter: CGFloat = initialHold ? 6.5 : 11.0

        // 3. Exact horizontal / vertical lock inside threshold
        if diffDeg <= lockThreshold {
            let snapped = isHorizontal
                ? CGPoint(x: start.x + (dx >= 0 ? dist : -dist), y: start.y)
                : CGPoint(x: start.x, y: start.y + (dy >= 0 ? dist : -dist))
            let guide = GuideLine(orientation: axis, style: .centerDashed, start: start, end: snapped)
            return (snapped, axis, guide)
        }

        // 4. Smoothstep magnetic pull-in zone (5.5..11.0 deg) for silky transition without jump
        if !initialHold && diffDeg < magnetOuter {
            let u = (diffDeg - lockThreshold) / (magnetOuter - lockThreshold)
            let smooth = u * u * (3.0 - 2.0 * u)
            let blendedAngle = nearestAxisAngle + signedDiff * smooth
            let pulled = CGPoint(
                x: start.x + dist * cos(blendedAngle),
                y: start.y + dist * sin(blendedAngle)
            )
            return (pulled, nil, nil)
        }

        return (end, nil, nil)
    }
}
