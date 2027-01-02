import SwiftUI
import UIKit

// MARK: - Precision Digital Ruler & Protractor Engine (Ruler & Protractor)

/// Shared live geometry & snap controller for the floating digital Ruler and Protractor.
/// Floats cleanly in viewport/window coordinates so it works identically on both PDF pages
/// and the infinite Metal whiteboard, while Apple Pencil strokes pass straight through to
/// InkCanvasView and hug the ruler edges or protractor rim with real-time scale readouts.
@MainActor
final class MeasuringToolController: ObservableObject {
    static let shared = MeasuringToolController()

    @Published var kind: MeasuringToolKind = .none {
        didSet {
            if kind == .none {
                activeMeasureText = nil
            }
        }
    }
    @Published var center: CGPoint = .zero
    @Published var angle: CGFloat = 0 // radians
    @Published var protractorRadius: CGFloat = 148
    @Published var protractorFullCircle: Bool = false
    @Published var isSnappedAngle: Bool = false
    @Published var activeMeasureText: String? = nil

    /// Current live reference to the overlay UIView for exact window <-> overlay coordinate conversion.
    weak var overlayView: MeasuringToolOverlayView?

    /// Half-thickness of the ruler straightedge in points.
    let rulerHalfHeight: CGFloat = 31
    /// Length of the ruler straightedge in points (spans across iPad screens).
    let rulerHalfLength: CGFloat = 520

    var useInches: Bool {
        get { UserDefaults.standard.bool(forKey: "inchRuler") }
        set {
            UserDefaults.standard.set(newValue, forKey: "inchRuler")
            objectWillChange.send()
            overlayView?.setNeedsDisplay()
        }
    }

    /// Standard screen points per cm on iPad (~132pt per inch => ~51.97pt per cm at 1x).
    /// When canvas zoom changes, users measure either visual physical cm on screen or scaled page units.
    static let pointsPerCM: CGFloat = 52.0
    static let pointsPerInch: CGFloat = 132.0

    enum ActiveSnapLock {
        case rulerEdge(originWin: CGPoint, unitDirWin: CGPoint, startProj: CGFloat)
        case protractorArc(centerWin: CGPoint, radiusWin: CGFloat, startAngle: CGFloat, lastAngle: CGFloat, accumulatedSweep: CGFloat)
        case protractorBaseline(originWin: CGPoint, unitDirWin: CGPoint, startProj: CGFloat)
    }

    private init() {}

    func toggle(_ target: MeasuringToolKind) {
        if kind == target {
            kind = .none
        } else {
            kind = target
            activeMeasureText = nil
        }
    }

    func resetAngle() {
        angle = 0
        isSnappedAngle = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        overlayView?.setNeedsDisplay()
    }

    /// Checks whether a Pencil/finger touchdown in `window` coordinates lands near a snapping edge
    /// of the active ruler or protractor.
    func matchSnap(windowPoint: CGPoint) -> ActiveSnapLock? {
        guard kind != .none, let overlay = overlayView, overlay.window != nil else { return nil }
        let localPt = overlay.convert(windowPoint, from: nil)
        let dx = localPt.x - center.x
        let dy = localPt.y - center.y
        let cosA = cos(-angle)
        let sinA = sin(-angle)
        // Point in tool-local unrotated coordinates
        let rx = dx * cosA - dy * sinA
        let ry = dx * sinA + dy * cosA

        let ux = cos(angle)
        let uy = sin(angle)
        let nx = -uy
        let ny = ux

        switch kind {
        case .none:
            return nil
        case .ruler:
            guard abs(rx) <= rulerHalfLength + 24 else { return nil }
            let distTop = abs(ry - (-rulerHalfHeight))
            let distBot = abs(ry - rulerHalfHeight)
            let snapMargin: CGFloat = 28
            guard min(distTop, distBot) <= snapMargin else { return nil }
            let edgeSign: CGFloat = distTop <= distBot ? -1 : 1
            // Offset 1.5pt outside the bezel edge so ink hugs the rim cleanly
            let edgeOffset = edgeSign * (rulerHalfHeight + 1.5)
            let edgeOriginLocal = CGPoint(x: center.x + nx * edgeOffset, y: center.y + ny * edgeOffset)
            let edgeOriginWin = overlay.convert(edgeOriginLocal, to: nil)
            let edgeEndWin = overlay.convert(CGPoint(x: edgeOriginLocal.x + ux * 100, y: edgeOriginLocal.y + uy * 100), to: nil)
            let dirLen = max(1e-4, hypot(edgeEndWin.x - edgeOriginWin.x, edgeEndWin.y - edgeOriginWin.y))
            let unitDirWin = CGPoint(x: (edgeEndWin.x - edgeOriginWin.x) / dirLen,
                                     y: (edgeEndWin.y - edgeOriginWin.y) / dirLen)
            let startProj = (windowPoint.x - edgeOriginWin.x) * unitDirWin.x + (windowPoint.y - edgeOriginWin.y) * unitDirWin.y
            return .rulerEdge(originWin: edgeOriginWin, unitDirWin: unitDirWin, startProj: startProj)

        case .protractor:
            let r = hypot(rx, ry)
            let rimSnap: CGFloat = 24
            // Outer circular rim snap (top semicircle in 180° mode, full circle in 360° mode)
            let onArcSide = protractorFullCircle || ry <= 14
            if onArcSide && abs(r - protractorRadius) <= rimSnap {
                let centerWin = overlay.convert(center, to: nil)
                let rimWinPt = overlay.convert(CGPoint(x: center.x + protractorRadius, y: center.y), to: nil)
                let radiusWin = hypot(rimWinPt.x - centerWin.x, rimWinPt.y - centerWin.y) + 1.5
                let startAng = atan2(windowPoint.y - centerWin.y, windowPoint.x - centerWin.x)
                return .protractorArc(centerWin: centerWin, radiusWin: radiusWin, startAngle: startAng, lastAngle: startAng, accumulatedSweep: 0)
            }
            // Flat baseline snap in 180° mode
            if !protractorFullCircle && abs(ry) <= 22 && abs(rx) <= protractorRadius + 20 {
                let baseOriginWin = overlay.convert(center, to: nil)
                let baseEndWin = overlay.convert(CGPoint(x: center.x + ux * 100, y: center.y + uy * 100), to: nil)
                let dirLen = max(1e-4, hypot(baseEndWin.x - baseOriginWin.x, baseEndWin.y - baseOriginWin.y))
                let unitDirWin = CGPoint(x: (baseEndWin.x - baseOriginWin.x) / dirLen,
                                         y: (baseEndWin.y - baseOriginWin.y) / dirLen)
                let startProj = (windowPoint.x - baseOriginWin.x) * unitDirWin.x + (windowPoint.y - baseOriginWin.y) * unitDirWin.y
                return .protractorBaseline(originWin: baseOriginWin, unitDirWin: unitDirWin, startProj: startProj)
            }
            return nil
        }
    }

    /// Projects an incoming stroke point in `window` coordinates onto the locked ruler edge or protractor rim.
    func project(windowPoint: CGPoint, lock: inout ActiveSnapLock) -> CGPoint {
        switch lock {
        case .rulerEdge(let originWin, let unitDirWin, let startProj):
            let proj = (windowPoint.x - originWin.x) * unitDirWin.x + (windowPoint.y - originWin.y) * unitDirWin.y
            let snapped = CGPoint(x: originWin.x + unitDirWin.x * proj,
                                  y: originWin.y + unitDirWin.y * proj)
            let distPt = abs(proj - startProj)
            if distPt > 2 {
                if useInches {
                    activeMeasureText = String(format: "%.2f in", distPt / Self.pointsPerInch)
                } else {
                    activeMeasureText = String(format: "%.1f cm", distPt / Self.pointsPerCM)
                }
                overlayView?.setNeedsDisplay()
            }
            return snapped

        case .protractorBaseline(let originWin, let unitDirWin, let startProj):
            let proj = (windowPoint.x - originWin.x) * unitDirWin.x + (windowPoint.y - originWin.y) * unitDirWin.y
            let snapped = CGPoint(x: originWin.x + unitDirWin.x * proj,
                                  y: originWin.y + unitDirWin.y * proj)
            let distPt = abs(proj - startProj)
            if distPt > 2 {
                if useInches {
                    activeMeasureText = String(format: "%.2f in", distPt / Self.pointsPerInch)
                } else {
                    activeMeasureText = String(format: "%.1f cm", distPt / Self.pointsPerCM)
                }
                overlayView?.setNeedsDisplay()
            }
            return snapped

        case .protractorArc(let centerWin, let radiusWin, let startAngle, let lastAngle, var accumulatedSweep):
            let ang = atan2(windowPoint.y - centerWin.y, windowPoint.x - centerWin.x)
            var delta = ang - lastAngle
            while delta > .pi { delta -= 2 * .pi }
            while delta < -.pi { delta += 2 * .pi }
            accumulatedSweep += delta
            lock = .protractorArc(centerWin: centerWin, radiusWin: radiusWin, startAngle: startAngle, lastAngle: ang, accumulatedSweep: accumulatedSweep)
            let snapped = CGPoint(x: centerWin.x + cos(ang) * radiusWin,
                                  y: centerWin.y + sin(ang) * radiusWin)
            let deg = abs(accumulatedSweep) * 180.0 / .pi
            if deg > 0.5 {
                activeMeasureText = String(format: "θ %.1f°", min(360.0, deg))
                overlayView?.setNeedsDisplay()
            }
            return snapped
        }
    }

    func endMeasureStroke() {
        activeMeasureText = nil
        overlayView?.setNeedsDisplay()
    }
}

// MARK: - Native 120fps Interactive UIKit Overlay

final class MeasuringToolOverlayView: UIView {
    private let controller = MeasuringToolController.shared
    private let snapHaptic = UIImpactFeedbackGenerator(style: .light)

    private var activeFingerTouches: [UITouch: CGPoint] = [:]
    private var initialCenter: CGPoint = .zero
    private var initialAngle: CGFloat = 0
    private var initialRadius: CGFloat = 148
    private var initialMidpoint: CGPoint = .zero
    private var initialSpanAngle: CGFloat = 0
    private var initialSpanDist: CGFloat = 1
    private var lastSnappedDegree: Int? = nil
    private var hasInitializedCenter = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isMultipleTouchEnabled = true
        contentMode = .redraw
        controller.overlayView = self
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        controller.overlayView = self
        if !hasInitializedCenter && bounds.width > 10 && bounds.height > 10 {
            hasInitializedCenter = true
            controller.center = CGPoint(x: bounds.midX, y: bounds.midY)
            setNeedsDisplay()
        } else if bounds.width > 10 && bounds.height > 10 {
            // Keep center comfortably within bounds after rotation / split resize
            let clampedX = min(max(40, controller.center.x), bounds.width - 40)
            let clampedY = min(max(60, controller.center.y), bounds.height - 60)
            if clampedX != controller.center.x || clampedY != controller.center.y {
                controller.center = CGPoint(x: clampedX, y: clampedY)
                setNeedsDisplay()
            }
        }
    }

    /// Pass Apple Pencil touches straight through to InkCanvasView for edge-hugging ink;
    /// capture finger touches inside the ruler/protractor body for smooth 1-finger move & 2-finger rotate/scale!
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard controller.kind != .none else { return nil }
        if let touches = event?.allTouches, touches.contains(where: { $0.type == .pencil }) {
            return nil
        }
        return containsToolBody(point) ? self : nil
    }

    private func containsToolBody(_ point: CGPoint) -> Bool {
        let c = controller.center
        let dx = point.x - c.x
        let dy = point.y - c.y
        let cosA = cos(-controller.angle)
        let sinA = sin(-controller.angle)
        let rx = dx * cosA - dy * sinA
        let ry = dx * sinA + dy * cosA
        switch controller.kind {
        case .none:
            return false
        case .ruler:
            return abs(rx) <= controller.rulerHalfLength && abs(ry) <= controller.rulerHalfHeight + 8
        case .protractor:
            let r = hypot(rx, ry)
            if controller.protractorFullCircle {
                return r <= controller.protractorRadius + 10
            }
            return r <= controller.protractorRadius + 10 && ry <= 14
        }
    }

    // MARK: - 1-Finger Drag & 2-Finger Rotate / Pinch

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where t.type != .pencil {
            activeFingerTouches[t] = t.location(in: self)
        }
        captureGestureBaseline()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where activeFingerTouches[t] != nil {
            activeFingerTouches[t] = t.location(in: self)
        }
        let pts = Array(activeFingerTouches.values)
        guard !pts.isEmpty else { return }

        if pts.count == 1 {
            let p = pts[0]
            let newCenter = CGPoint(
                x: min(max(30, initialCenter.x + (p.x - initialMidpoint.x)), bounds.width - 30),
                y: min(max(50, initialCenter.y + (p.y - initialMidpoint.y)), bounds.height - 50)
            )
            controller.center = newCenter
        } else {
            let p0 = pts[0], p1 = pts[1]
            let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
            let spanAngle = atan2(p1.y - p0.y, p1.x - p0.x)
            let spanDist = max(12, hypot(p1.x - p0.x, p1.y - p0.y))

            controller.center = CGPoint(
                x: min(max(30, initialCenter.x + (mid.x - initialMidpoint.x)), bounds.width - 30),
                y: min(max(50, initialCenter.y + (mid.y - initialMidpoint.y)), bounds.height - 50)
            )

            // Angle with crisp snapping every 15° (0°, 15°, 30°, 45°, 60°, 75°, 90°...)
            var rawAngle = initialAngle + (spanAngle - initialSpanAngle)
            while rawAngle > .pi { rawAngle -= 2 * .pi }
            while rawAngle < -.pi { rawAngle += 2 * .pi }
            let rawDeg = rawAngle * 180.0 / .pi
            let nearest15 = (rawDeg / 15.0).rounded() * 15.0
            let snapThresholdDeg: CGFloat = 2.6
            if abs(rawDeg - nearest15) <= snapThresholdDeg {
                controller.angle = nearest15 * .pi / 180.0
                controller.isSnappedAngle = true
                let snapInt = Int(nearest15.rounded())
                if lastSnappedDegree != snapInt {
                    lastSnappedDegree = snapInt
                    snapHaptic.impactOccurred()
                }
            } else {
                controller.angle = rawAngle
                controller.isSnappedAngle = false
                lastSnappedDegree = nil
            }

            if controller.kind == .protractor {
                let scale = spanDist / max(12, initialSpanDist)
                controller.protractorRadius = min(260, max(92, initialRadius * scale))
            }
        }
        setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { activeFingerTouches.removeValue(forKey: t) }
        captureGestureBaseline()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { activeFingerTouches.removeValue(forKey: t) }
        captureGestureBaseline()
    }

    private func captureGestureBaseline() {
        let pts = Array(activeFingerTouches.values)
        initialCenter = controller.center
        initialAngle = controller.angle
        initialRadius = controller.protractorRadius
        if pts.count == 1 {
            initialMidpoint = pts[0]
        } else if pts.count >= 2 {
            let p0 = pts[0], p1 = pts[1]
            initialMidpoint = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
            initialSpanAngle = atan2(p1.y - p0.y, p1.x - p0.x)
            initialSpanDist = max(12, hypot(p1.x - p0.x, p1.y - p0.y))
        }
    }

    // MARK: - Precision CoreGraphics Rendering

    override func draw(_ rect: CGRect) {
        guard controller.kind != .none, let ctx = UIGraphicsGetCurrentContext() else { return }
        let isDark = traitCollection.userInterfaceStyle == .dark
        switch controller.kind {
        case .none:
            break
        case .ruler:
            drawRuler(in: ctx, isDark: isDark)
        case .protractor:
            drawProtractor(in: ctx, isDark: isDark)
        }
    }

    private func drawRuler(in ctx: CGContext, isDark: Bool) {
        let halfL = controller.rulerHalfLength
        let halfH = controller.rulerHalfHeight
        let bodyRect = CGRect(x: -halfL, y: -halfH, width: halfL * 2, height: halfH * 2)

        ctx.saveGState()
        ctx.translateBy(x: controller.center.x, y: controller.center.y)
        ctx.rotate(by: controller.angle)

        // Subtle drop shadow
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 12, color: UIColor.black.withAlphaComponent(isDark ? 0.45 : 0.16).cgColor)
        let bodyPath = UIBezierPath(roundedRect: bodyRect, cornerRadius: 7)
        let fillColor = isDark
            ? UIColor(white: 0.17, alpha: 0.86)
            : UIColor(white: 0.97, alpha: 0.88)
        fillColor.setFill()
        bodyPath.fill()
        ctx.restoreGState()

        // Crisp translucent metallic edges
        let edgeColor = isDark
            ? UIColor.white.withAlphaComponent(0.32)
            : UIColor.black.withAlphaComponent(0.24)
        edgeColor.setStroke()
        bodyPath.lineWidth = 1.0
        bodyPath.stroke()

        // Subtle center guide line
        let guideColor = isDark
            ? UIColor.white.withAlphaComponent(0.10)
            : UIColor.black.withAlphaComponent(0.08)
        ctx.setStrokeColor(guideColor.cgColor)
        ctx.setLineWidth(0.7)
        ctx.move(to: CGPoint(x: -halfL + 12, y: 0))
        ctx.addLine(to: CGPoint(x: halfL - 12, y: 0))
        ctx.strokePath()

        // Scale ticks (cm/mm or inch/16th)
        let majorTickColor = isDark ? UIColor.white.withAlphaComponent(0.85) : UIColor(white: 0.12, alpha: 0.88)
        let minorTickColor = isDark ? UIColor.white.withAlphaComponent(0.45) : UIColor(white: 0.25, alpha: 0.55)
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: majorTickColor,
        ]

        let useInches = controller.useInches
        let majorStep = useInches ? MeasuringToolController.pointsPerInch : MeasuringToolController.pointsPerCM
        let subDivs = useInches ? 16 : 10
        let minorStep = majorStep / CGFloat(subDivs)
        let maxSteps = Int(floor((halfL - 14) / minorStep))

        for i in -maxSteps...maxSteps {
            let x = CGFloat(i) * minorStep
            let absI = abs(i)
            let isMajor = absI % subDivs == 0
            let isHalf = !isMajor && (absI % (subDivs / 2) == 0)
            let tickLen: CGFloat = isMajor ? 14 : (isHalf ? 10 : 6)

            ctx.setStrokeColor((isMajor ? majorTickColor : minorTickColor).cgColor)
            ctx.setLineWidth(isMajor ? 1.15 : 0.7)
            // Top edge tick
            ctx.move(to: CGPoint(x: x, y: -halfH))
            ctx.addLine(to: CGPoint(x: x, y: -halfH + tickLen))
            // Bottom edge tick
            ctx.move(to: CGPoint(x: x, y: halfH))
            ctx.addLine(to: CGPoint(x: x, y: halfH - tickLen))
            ctx.strokePath()

            if isMajor {
                let unitVal = absI / subDivs
                if unitVal > 0 {
                    let s = "\(unitVal)" as NSString
                    let sz = s.size(withAttributes: labelAttrs)
                    s.draw(at: CGPoint(x: x - sz.width * 0.5, y: -halfH + 15), withAttributes: labelAttrs)
                }
            }
        }
        ctx.restoreGState()

        // Upright centered angle / active measurement pill
        let normDeg = normalizedDisplayDegrees(controller.angle)
        let badgeText = controller.activeMeasureText ?? String(format: "%.1f°", normDeg)
        drawCenterPill(
            text: badgeText,
            at: controller.center,
            accent: controller.activeMeasureText != nil || controller.isSnappedAngle,
            isDark: isDark,
            in: ctx
        )
    }

    private func drawProtractor(in ctx: CGContext, isDark: Bool) {
        let R = controller.protractorRadius
        let full = controller.protractorFullCircle

        ctx.saveGState()
        ctx.translateBy(x: controller.center.x, y: controller.center.y)
        ctx.rotate(by: controller.angle)

        let path = UIBezierPath()
        if full {
            path.addArc(withCenter: .zero, radius: R, startAngle: 0, endAngle: 2 * .pi, clockwise: true)
        } else {
            // Top semicircle (y <= 0 in local coords) with flat baseline at y = 0
            path.move(to: CGPoint(x: -R, y: 0))
            path.addArc(withCenter: .zero, radius: R, startAngle: .pi, endAngle: 0, clockwise: true)
            path.close()
        }

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 12, color: UIColor.black.withAlphaComponent(isDark ? 0.45 : 0.16).cgColor)
        let fillColor = isDark
            ? UIColor(white: 0.16, alpha: 0.80)
            : UIColor(white: 0.97, alpha: 0.84)
        fillColor.setFill()
        path.fill()
        ctx.restoreGState()

        let edgeColor = isDark ? UIColor.white.withAlphaComponent(0.36) : UIColor.black.withAlphaComponent(0.28)
        edgeColor.setStroke()
        path.lineWidth = 1.15
        path.stroke()

        // Inner decorative cutout ring
        let innerR = R * 0.42
        let innerPath = UIBezierPath()
        if full {
            innerPath.addArc(withCenter: .zero, radius: innerR, startAngle: 0, endAngle: 2 * .pi, clockwise: true)
        } else {
            innerPath.addArc(withCenter: .zero, radius: innerR, startAngle: .pi, endAngle: 0, clockwise: true)
        }
        (isDark ? UIColor.white.withAlphaComponent(0.14) : UIColor.black.withAlphaComponent(0.12)).setStroke()
        innerPath.lineWidth = 0.8
        innerPath.stroke()

        // Degree ticks (0..180 or 0..359)
        let maxDeg = full ? 359 : 180
        let majorColor = isDark ? UIColor.white.withAlphaComponent(0.88) : UIColor(white: 0.12, alpha: 0.88)
        let minorColor = isDark ? UIColor.white.withAlphaComponent(0.42) : UIColor(white: 0.25, alpha: 0.50)
        let keyGuideColor = AppTheme.accentUIColor.withAlphaComponent(0.26)
        let numAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: R > 125 ? 9.5 : 8.0, weight: .semibold),
            .foregroundColor: majorColor,
        ]

        for deg in 0...maxDeg {
            let rad = -CGFloat(deg) * .pi / 180.0
            let c = cos(rad), s = sin(rad)
            let isMajor = deg % 10 == 0
            let isMid = !isMajor && deg % 5 == 0
            let len: CGFloat = isMajor ? 13 : (isMid ? 9 : 5)

            // Subtle radial guides on 30°, 45°, 60°, 90°, 120°, 135°, 150°...
            if deg > 0 && (deg % 30 == 0 || deg % 45 == 0) && deg < 360 {
                ctx.setStrokeColor(keyGuideColor.cgColor)
                ctx.setLineWidth(0.75)
                ctx.move(to: CGPoint(x: c * innerR, y: s * innerR))
                ctx.addLine(to: CGPoint(x: c * (R - 26), y: s * (R - 26)))
                ctx.strokePath()
            }

            ctx.setStrokeColor((isMajor ? majorColor : minorColor).cgColor)
            ctx.setLineWidth(isMajor ? 1.15 : 0.65)
            ctx.move(to: CGPoint(x: c * R, y: s * R))
            ctx.addLine(to: CGPoint(x: c * (R - len), y: s * (R - len)))
            ctx.strokePath()

            if isMajor && (deg % 30 == 0 || (R >= 140 && deg % 15 == 0)) && (!full || deg < 360) {
                let text = "\(deg)°" as NSString
                let sz = text.size(withAttributes: numAttrs)
                let labelR = R - 23
                ctx.saveGState()
                ctx.translateBy(x: c * labelR, y: s * labelR)
                ctx.rotate(by: rad + .pi * 0.5)
                text.draw(at: CGPoint(x: -sz.width * 0.5, y: -sz.height * 0.5), withAttributes: numAttrs)
                ctx.restoreGState()
            }
        }

        // Crisp center crosshair vertex
        let accentCG = AppTheme.accentUIColor.cgColor
        ctx.setStrokeColor(accentCG)
        ctx.setLineWidth(1.25)
        ctx.move(to: CGPoint(x: -10, y: 0)); ctx.addLine(to: CGPoint(x: 10, y: 0))
        ctx.move(to: CGPoint(x: 0, y: -10)); ctx.addLine(to: CGPoint(x: 0, y: full ? 10 : 2))
        ctx.strokePath()
        ctx.setFillColor(accentCG)
        ctx.fillEllipse(in: CGRect(x: -2.5, y: -2.5, width: 5, height: 5))

        ctx.restoreGState()

        // Upright angle / active swept-angle pill
        let badgePos = full
            ? CGPoint(x: controller.center.x, y: controller.center.y - 30)
            : CGPoint(x: controller.center.x + sin(controller.angle) * (R * 0.25),
                      y: controller.center.y - cos(controller.angle) * (R * 0.25) - 18)
        let normDeg = normalizedDisplayDegrees(controller.angle)
        let badgeText = controller.activeMeasureText ?? String(format: "%.1f°", normDeg)
        drawCenterPill(
            text: badgeText,
            at: badgePos,
            accent: controller.activeMeasureText != nil || controller.isSnappedAngle,
            isDark: isDark,
            in: ctx
        )
    }

    private func normalizedDisplayDegrees(_ rad: CGFloat) -> CGFloat {
        var d = abs(rad * 180.0 / .pi).truncatingRemainder(dividingBy: 180.0)
        if d > 90.0 { d = 180.0 - d }
        return d
    }

    private func drawCenterPill(text: String, at point: CGPoint, accent: Bool, isDark: Bool, in ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold),
            .foregroundColor: accent ? UIColor.white : (isDark ? UIColor.white : UIColor.label),
        ]
        let ns = text as NSString
        let sz = ns.size(withAttributes: attrs)
        let rect = CGRect(x: point.x - sz.width * 0.5 - 10,
                          y: point.y - sz.height * 0.5 - 4,
                          width: sz.width + 20,
                          height: sz.height + 8)
        let pill = UIBezierPath(roundedRect: rect, cornerRadius: rect.height * 0.5)
        let bg = accent
            ? AppTheme.accentUIColor
            : (isDark ? UIColor(white: 0.22, alpha: 0.94) : UIColor.white.withAlphaComponent(0.95))
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 4, color: UIColor.black.withAlphaComponent(0.18).cgColor)
        bg.setFill()
        pill.fill()
        ctx.restoreGState()
        ns.draw(at: CGPoint(x: rect.midX - sz.width * 0.5, y: rect.midY - sz.height * 0.5), withAttributes: attrs)
    }
}

/// SwiftUI wrapper placing the native UIKit Ruler/Protractor overlay plus a tiny floating control pill.
struct MeasuringToolHostView: View {
    @ObservedObject var controller = MeasuringToolController.shared

    var body: some View {
        ZStack(alignment: .top) {
            if controller.kind != .none {
                MeasuringToolRepresentable(
                    kind: controller.kind,
                    protractorFullCircle: controller.protractorFullCircle,
                    useInches: controller.useInches
                )
                .ignoresSafeArea()

                // Compact floating quick-control capsule for switching Ruler/Protractor, unit, reset, and close
                HStack(spacing: 6) {
                    Button {
                        controller.kind = .ruler
                    } label: {
                        Label("直尺", systemImage: "ruler")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(controller.kind == .ruler ? Color.markAccent.opacity(0.20) : Color.clear))
                            .foregroundStyle(controller.kind == .ruler ? Color.markAccent : .primary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        controller.kind = .protractor
                    } label: {
                        Label("量角器", systemImage: "angle")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(controller.kind == .protractor ? Color.markAccent.opacity(0.20) : Color.clear))
                            .foregroundStyle(controller.kind == .protractor ? Color.markAccent : .primary)
                    }
                    .buttonStyle(.plain)

                    Divider().frame(height: 16)

                    if controller.kind == .ruler {
                        Button {
                            controller.useInches.toggle()
                        } label: {
                            Text(controller.useInches ? "in" : "cm")
                                .font(.caption.weight(.bold).monospaced())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            controller.protractorFullCircle.toggle()
                            controller.overlayView?.setNeedsDisplay()
                        } label: {
                            Text(controller.protractorFullCircle ? "360°" : "180°")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        controller.resetAngle()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.caption.weight(.semibold))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("归零角度")

                    Button {
                        controller.kind = .none
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭测量工具")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .liquidGlass(cornerRadius: 999, interactive: true)
                .padding(.top, 108)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .animation(.easeOut(duration: 0.18), value: controller.kind)
    }
}

private struct MeasuringToolRepresentable: UIViewRepresentable {
    let kind: MeasuringToolKind
    let protractorFullCircle: Bool
    let useInches: Bool

    func makeUIView(context: Context) -> MeasuringToolOverlayView {
        MeasuringToolOverlayView(frame: .zero)
    }

    func updateUIView(_ uiView: MeasuringToolOverlayView, context: Context) {
        uiView.setNeedsDisplay()
    }
}
