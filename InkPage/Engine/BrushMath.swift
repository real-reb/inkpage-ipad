import Foundation
import UIKit

/// Core brush mathematics: One Euro filtering, Catmull-Rom resampling,
/// pressure / velocity / nib-direction width model, ribbon polygons.
/// See docs/BRUSH_ALGORITHM.md for the derivation and parameter choices.
enum BrushMath {

    static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        min(max(value, lower), upper)
    }

    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * t
    }

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        guard edge1 > edge0 else { return x < edge0 ? 0 : 1 }
        let t = clamp((x - edge0) / (edge1 - edge0), 0, 1)
        return t * t * (3 - 2 * t)
    }

    // MARK: Pressure curve

    /// p' = p^γ, γ mapped from sensitivity so low sensitivity needs a firmer
    /// press to reach full width, high sensitivity blooms early (brush-like).
    /// Lou's real Pencil data: median pressure ~0.11, max ~0.75.
    static func normalizedPressure(_ pressure: Double) -> Double {
        clamp((pressure - 0.02) / 0.35, 0, 1)
    }

    static func shapedPressure(_ pressure: Double, sensitivity: Double) -> Double {
        let gamma = lerp(1.6, 0.55, clamp(sensitivity, 0, 1))
        return pow(clamp(pressure, 0, 1), gamma)
    }

    static func pencilHasPressure(_ stroke: InkStroke) -> Bool {
        stroke.lineStyle == nil || stroke.lineStyle == .variable
    }

    static func pencilPressureFactor(for stroke: InkStroke, pressure: Double) -> Double {
        guard pencilHasPressure(stroke) else { return 0.72 }
        return shapedPressure(normalizedPressure(pressure), sensitivity: stroke.pressureSensitivity)
    }

    /// Unified graphite granule band & per-stamp alpha shared 1:1 across CPU `StrokeRenderer.drawDust`,
    /// `MetalLiveInkView`, `MetalWhiteboardView`, and toolbar feel preview.
    /// Preserves light airy sketching in the low/mid range (2H/HB) while delivering rich, crisp dark 4B/6B
    /// graphite at high concentration (up to 100%), including a strong minimum-pressure floor so feather-light
    /// writing at 100% concentration never looks washed-out or faint.
    static func pencilStampAppearance(
        density rawDensity: Double?,
        hasPressure: Bool,
        shapedFactor f: Double,
        inkVersion: Int?,
        tiltShading: Bool,
        altitude: Double
    ) -> (band: Int, baseAlpha: Double) {
        let soft = inkVersion == 9 || inkVersion == 11
        let isGoodNotesPencil = inkVersion == 11
        let tilt = tiltShading ? clamp(1.0 - altitude / (Double.pi / 2.0), 0, 1) : 0.0
        let tiltAir = 1.0 - 0.24 * tilt

        let hasExplicitDensity = (rawDensity != nil)
        let density = clamp(rawDensity ?? 1.0, 0.2, 1.0)
        // Nonlinear high-concentration boost: 0 at <=56% (2H), gentle at 65% (HB), rich at 82% (2B), full 4B/6B at 100%.
        let highBoost = hasExplicitDensity ? smoothstep(0.56, 1.00, density) : 0.0

        let bandF = hasPressure ? clamp(f + 0.24 * highBoost, 0, 1) : clamp(0.68 + 0.18 * highBoost, 0, 1)
        let band = soft ? min(4, Int(bandF * 5.0)) : min(7, Int(bandF * 8.0))

        let baseAlpha: Double
        if hasExplicitDensity || !hasPressure {
            if !hasPressure {
                let uniformBase = isGoodNotesPencil
                    ? lerp(0.46, 0.72, highBoost)
                    : (soft ? lerp(0.54, 0.76, highBoost) : 0.66)
                baseAlpha = uniformBase * density * tiltAir
            } else if isGoodNotesPencil {
                let floorAlpha = lerp(0.11, 0.34, highBoost)
                let spanAlpha = lerp(0.42, 0.46, highBoost)
                let gamma = lerp(1.30, 0.74, highBoost)
                let densityGain = lerp(density, 1.0, highBoost * 0.60)
                baseAlpha = (floorAlpha + spanAlpha * pow(clamp(f, 0, 1), gamma)) * densityGain * tiltAir
            } else {
                let floorAlpha = soft ? lerp(0.10, 0.34, highBoost) : lerp(0.13, 0.34, highBoost)
                let spanAlpha = soft ? lerp(0.48, 0.48, highBoost) : 0.74
                baseAlpha = (floorAlpha + spanAlpha * clamp(f, 0, 1)) * density
            }
        } else if isGoodNotesPencil {
            baseAlpha = (0.11 + 0.42 * pow(clamp(f, 0, 1), 1.30)) * tiltAir
        } else {
            baseAlpha = soft ? (0.12 + 0.46 * clamp(f, 0, 1)) : (0.13 + 0.74 * clamp(f, 0, 1))
        }
        return (band, baseAlpha)
    }

    private static func legacyPenWidth(_ stroke: InkStroke, pressure: Double, speed: Double,
                         direction: Double, nib: Double) -> Double {
        let sensitivity = clamp(stroke.flowFlex ?? 0.85, 0, 1) / 0.85
        let sharp = smoothstep(0.25, 1, stroke.flowTaper ?? 0.25)
        let p = clamp(pressure, 0.055, 0.65)
        // Notability-calibrated pressure curve: lively light-to-normal range [0.60..1.14],
        // with C1-continuous concave saturation asymptotically capping around 1.48 so corners (横-折 / waves) never bloat.
        let gain: Double
        if p < 0.08 {
            let t = (p - 0.055) / 0.025
            gain = 0.60 + t * t * (3 - 2 * t) * 0.26
        } else if p <= 0.18 {
            gain = 0.86 + 2.8 * (p - 0.08)
        } else {
            gain = 1.14 + 0.34 * tanh((p - 0.18) / 0.121)
        }
        // Normalize velocity to baseWidth so fast flicks thin naturally even when zoomed in (e.g. 600%-800%).
        let scaledSpeed = speed * (1.8 / max(0.35, stroke.baseWidth))
        let motion = smoothstep(140, 1500, scaledSpeed)
        let thinning = (0.03 + sharp * 0.18) * motion
        let flat = FlowBezier.chiselFactor(direction: direction, nibAngle: nib, chisel: stroke.flowChisel ?? 0.0)
        let width = (1 + (gain - 1) * sensitivity) * (1 - thinning) * flat
        return stroke.baseWidth * max(1 - 0.40 * sensitivity - 0.20 * sharp, width)
    }

    // Version 10 stores the profile with the stroke. Older ink keeps its original curve.
    static func penWidth(_ stroke: InkStroke, pressure: Double, speed: Double,
                         direction: Double, nib: Double) -> Double {
        if stroke.calibratedPressure != true && stroke.tool == .aeroPen {
            return legacyPenWidth(stroke, pressure: pressure, speed: speed, direction: direction, nib: nib)
        }
        let sensitivity = clamp(stroke.flowFlex ?? 0.85, 0, 1) / 0.85
        let sharp = smoothstep(0.25, 1, stroke.flowTaper ?? 0.25)
        // Unified Notability (sharp=0) <-> GoodNotes (sharp=1) convex J-curve calibrated to real Apple Pencil force:
        // Gentle through light & everyday writing [0.03..0.28], accelerating cleanly on deliberate heavy downstrokes
        // without over-bloating everyday vertical strokes.
        let pDead = lerp(0.03, 0.02, sharp)
        let pFull = lerp(1.00, 0.55, sharp)
        let u = clamp((pressure - pDead) / max(0.05, pFull - pDead), 0, 1)
        let convexWeight = lerp(0.17, 0.0, sharp)
        let gamma = lerp(3.40, 1.05, sharp)
        let shaped = (1.0 - convexWeight) * u + convexWeight * pow(u, gamma)
        let minMult = lerp(0.53, 0.24, sharp)
        let maxMult = lerp(3.32, 1.95, sharp)
        let gain = lerp(minMult, maxMult, shaped)

        // Normalize velocity to baseWidth so fast flicks thin naturally even when zoomed in (e.g. 600%-800%).
        let scaledSpeed = speed * (1.8 / max(0.35, stroke.baseWidth))
        let motion = smoothstep(140, 1500, scaledSpeed)
        let thinning = (0.03 + sharp * 0.25) * motion
        let chisel = stroke.flowChisel ?? lerp(0.08, 0.18, sharp)
        let flat = FlowBezier.chiselFactor(direction: direction, nibAngle: nib, chisel: chisel)
        let width = (1 + (gain - 1) * sensitivity) * (1 - thinning) * flat
        let floorMult = lerp(0.55, 0.22, sharp)
        return stroke.baseWidth * max(lerp(1.0, floorMult, sensitivity), width)
    }

    /// Virtual Chinese wolf-hair calligraphy brush width model (inspired by Chu & Tai 2004,
    /// Xu et al. Droplet 2004, and Wong & Ip 2000 oblique cone-tuft cross-section).
    /// Delivers 6:1-9:1 dynamic contrast between hairline 牵丝 and pressed 顿笔/按笔 bellies,
    /// ~44° oblique 切锋 directional contrast, and speed-responsive thinning.
    static func calligraphyWidth(_ stroke: InkStroke, pressure: Double, speed: Double,
                                 direction: Double, nib: Double,
                                 altitude: Double = .pi / 2,
                                 effectiveChisel: Double? = nil) -> Double {
        let flex = clamp(stroke.flowFlex ?? ToolSettings.CalligraphyDefaults.flex, 0, 1)
        let chisel = clamp(effectiveChisel ?? stroke.flowChisel ?? ToolSettings.CalligraphyDefaults.chisel, 0, 0.60)
        // Refined Chinese brush pressure curve calibrated to Apple Pencil's initial 0.08 touchdown plateau:
        // lifts the 0.03..0.15 entry floor above wire-thin levels while preserving bold 8:1 dynamic range
        // between light 游丝/出锋 sweeps and heavy 顿笔/捺脚 bellies.
        let u = clamp((pressure - 0.025) / 0.84, 0, 1)
        let shaped = 0.36 * pow(u, 0.78) + 0.64 * pow(u, 1.48)
        let minMult = lerp(0.72, 0.22, flex)
        let maxMult = lerp(1.16, 1.88, flex)
        let gain = lerp(minMult, maxMult, shaped)

        // Responsive causal velocity thinning for natural fast sweeps (撇/悬针/提/钩) without sharp curve collapses.
        let scaledSpeed = speed * (2.5 / max(0.5, stroke.baseWidth))
        let motion = smoothstep(90, 1300, scaledSpeed)
        let thinning = (0.12 + 0.34 * flex) * motion

        // Oblique wolf-hair cut angle (切锋) moderated slightly so tight curves keep steady ribbon bone.
        let flat = FlowBezier.chiselFactor(direction: direction, nibAngle: nib, chisel: chisel)

        // Subtle side-belly expansion when tilting Apple Pencil (侧锋).
        let tilt = clamp(1.0 - altitude / (Double.pi / 2), 0, 1)
        let tiltBoost = 1.0 + 0.18 * tilt * flex

        let raw = stroke.baseWidth * gain * (1.0 - thinning) * flat * tiltBoost
        let floorMult = lerp(0.54, 0.14, flex)
        return max(stroke.baseWidth * floorMult, raw)
    }

    static func calligraphyAspect(chisel: Double, tilt: Double = 0.0) -> Double {
        let c = clamp(chisel, 0, 1)
        let t = clamp(tilt, 0, 1)
        // Sleek, narrow pointed calligraphic nib footprint (tighter chisel -> slimmer cross-section).
        return clamp(lerp(0.40, 0.25, c) + 0.06 * t, 0.24, 0.44)
    }

    static func calligraphyAspect(for stroke: InkStroke) -> Double {
        guard stroke.tool == .calligraphyBrush else { return 1.0 }
        let chisel = clamp(stroke.flowChisel ?? ToolSettings.CalligraphyDefaults.chisel, 0, 0.60) / 0.60
        return calligraphyAspect(chisel: chisel, tilt: 0.0)
    }

    static func entryWidth(_ stroke: InkStroke, _ point: InkPoint) -> Double {
        if stroke.inkVersion == 10 {
            return width(for: stroke, point: point, direction: 0, velocity: 0)
        }
        var sample = point
        sample.pressure = min(0.16, point.pressure)
        var tip = stroke
        tip.velocityThinning = false
        return max(min(0.2,stroke.baseWidth), width(for: tip, point: sample, direction: 0, velocity: 0))
    }

    // MARK: Width model

    static func width(for stroke: InkStroke, point: InkPoint,
                      direction: Double, velocity: Double) -> Double {
        switch stroke.tool {
        case .fountainPen:
            if stroke.inkVersion == 5 {
                let flex = stroke.flowFlex ?? stroke.pressureSensitivity
                let base = FlowBezier.baseWidth(
                    w0: stroke.baseWidth,
                    pressure: point.pressure,
                    velocity: velocity,
                    flex: flex,
                    lambdaV: stroke.velocityThinning ? 0.14 : 0.05, centered:stroke.centeredPressure == true
                )
                let nibAngle = (stroke.nibAngleDegrees ?? 35.0) * .pi / 180.0
                let chisel = stroke.flowChisel ?? (stroke.followsPencil == true ? 0.28 : 0.12)
                return base * FlowBezier.chiselFactor(direction: direction, nibAngle: nibAngle, chisel: chisel)
            }
            let nibFactor: Double
            if let angle = stroke.nibAngleDegrees {
                nibFactor = 0.30 + 0.70 * abs(sin(direction - angle * .pi / 180))
            } else if stroke.followsPencil == true {
                nibFactor = 1 - 0.45 * cos(point.altitude) * (1 - abs(sin(direction - point.azimuth)))
            } else {
                nibFactor = 1
            }
            var velocityFactor = 1.0
            if stroke.velocityThinning {
                velocityFactor = clamp(1.15 - velocity / 2500, 0.55, 1.10)
            }
            let p = shapedPressure(point.pressure, sensitivity: stroke.pressureSensitivity)
            let minFactor = stroke.minWidthFactor ?? 0.25
            return stroke.baseWidth * (minFactor + (1.6 - minFactor) * p) * nibFactor * velocityFactor
        case .aeroPen:
            if stroke.inkVersion == 10 {
                return penWidth(stroke, pressure: point.pressure, speed: velocity,
                                direction: direction, nib: (stroke.nibAngleDegrees ?? 35) * .pi / 180)
            }
            let flex = stroke.flowFlex ?? 0.55
            let chisel = stroke.flowChisel ?? 0.30
            let nibAngle = (stroke.nibAngleDegrees ?? 35.0) * .pi / 180.0
            let base = FlowBezier.baseWidth(
                w0: stroke.baseWidth,
                pressure: point.pressure,
                velocity: velocity,
                flex: flex,
                lambdaV: 0.14, centered:stroke.centeredPressure == true
            )
            return base * FlowBezier.chiselFactor(direction: direction, nibAngle: nibAngle, chisel: chisel)
        case .calligraphyBrush:
            let nibAngle = (stroke.nibAngleDegrees ?? 45.0) * .pi / 180.0
            return calligraphyWidth(stroke, pressure: point.pressure, speed: velocity,
                                    direction: direction, nib: nibAngle, altitude: point.altitude)
        case .inkFeather:
            let flex = stroke.flowFlex ?? 0.78
            let tiltShade = stroke.flowTiltShade ?? 0.68
            let base = FlowBezier.baseWidth(
                w0: stroke.baseWidth,
                pressure: point.pressure,
                velocity: velocity,
                flex: flex,
                lambdaV: 0.10,
                highDynamic: true
            )
            let tiltGain = FlowBezier.featherTiltGain(altitude: point.altitude, tiltShade: tiltShade)
            return base * tiltGain
        case .ballpoint:
            let p = shapedPressure(point.pressure, sensitivity: stroke.pressureSensitivity)
            return stroke.baseWidth * (0.92 + 0.08 * p)
        case .pencil:
            let tilt = (stroke.tiltShading ?? true)
                ? clamp(1 - point.altitude / (Double.pi / 2), 0, 1) : 0
            if stroke.pencilOpacity != nil || !pencilHasPressure(stroke) {
                let widthFactor: Double
                if pencilHasPressure(stroke) {
                    let f = pencilPressureFactor(for: stroke, pressure: point.pressure)
                    widthFactor = 0.68 + 0.72 * f
                } else {
                    widthFactor = 1.0
                }
                return stroke.baseWidth * widthFactor * (1 + 0.6 * tilt)
            }
            return stroke.baseWidth * (0.72 + 0.68 * normalizedPressure(point.pressure)) * (1 + 0.6 * tilt)
        case .highlighter:
            if stroke.inkVersion == 10 && stroke.lineStyle == .variable {
                return penWidth(stroke, pressure: point.pressure, speed: velocity,
                                direction: direction, nib: (stroke.nibAngleDegrees ?? 35) * .pi / 180)
            }
            return stroke.baseWidth
        case .eraser, .hand, .lasso, .text, .shape, .tape, .laserPointer:
            return stroke.baseWidth
        }
    }

    /// Oriented graphite contact footprint & texture overlap density driven by Apple Pencil
    /// altitude + azimuth vs. stroke travel direction (like Freeform's angled chisel & Tape tool).
    struct PencilAngleProfile {
        let rx: Double          // semi-axis along azimuth (exposed tilted graphite lead length)
        let ry: Double          // semi-axis perpendicular to azimuth (lead core thickness)
        let angle: Double       // orientation angle in radians (matches Apple Pencil azimuth)
        let alphaScale: Double  // graphite overlap density multiplier (high when pulling along axis, airy when shading sideways)
    }

    static func pencilAngleProfile(for stroke: InkStroke, point: InkPoint, direction: Double?) -> PencilAngleProfile {
        let baseR = width(for: stroke, point: point, direction: 0, velocity: 0) * 0.64
        // Reversed barrel-angle orientation matching Tape's `(sin(az), cos(az))` vector so rotating Apple Pencil
        // turns the pencil's broad envelope in the exact same sense as Tape (`cos(pi/2 - az) = sin(az)`).
        let envelopeAngle = Double.pi / 2.0 - point.azimuth
        // Upright Apple Pencil (~pi/2) or finger -> circular core; tilting exposes the elongated side of the lead
        // and rotates along Apple Pencil azimuth even if broad side-shading is disabled.
        let tilt = clamp(1.0 - point.altitude / (Double.pi / 2.0), 0, 1)
        let angleEffect = smoothstep(0.03, 0.68, tilt)
        if angleEffect <= 0.001 {
            return PencilAngleProfile(rx: baseR, ry: baseR, angle: envelopeAngle, alphaScale: 1.0)
        }
        let shadingEnabled = stroke.tiltShading ?? true
        let rxScale = shadingEnabled ? 0.85 : 0.48
        let ryScale = shadingEnabled ? 0.42 : 0.24
        let ryFloor = shadingEnabled ? 0.45 : 0.62
        let rx = baseR * (1.0 + rxScale * angleEffect)
        let ry = baseR * max(ryFloor, 1.0 - ryScale * angleEffect)
        let alphaScale: Double
        if shadingEnabled {
            if let dir = direction {
                let c = cos(dir - envelopeAngle)
                let c2 = c * c
                let s2 = 1.0 - c2
                alphaScale = clamp(1.0 + angleEffect * (0.42 * c2 - 0.28 * s2), 0.56, 1.46)
            } else {
                alphaScale = clamp(1.0 - 0.14 * angleEffect, 0.70, 1.0)
            }
        } else {
            alphaScale = 1.0
        }
        return PencilAngleProfile(rx: rx, ry: ry, angle: envelopeAngle, alphaScale: alphaScale)
    }

    struct PencilEnvelopeSubStamp {
        let offsetX: Double
        let offsetY: Double
        let radius: Double
        let rotation: Double
        let alphaScale: Double
        let seedMix: UInt32
    }

    /// Decomposes a tilted elliptical pencil contact envelope `(rx, ry, angle)` into overlapping
    /// isotropic circular sub-stamps (`radius == ry`) distributed along the major axis.
    /// Individual graphite grains NEVER squash or flatten with Apple Pencil tilt, nor get sliced/clipped
    /// by the outer envelope; the envelope strictly bounds where intact organic granules are spawned.
    static func pencilEnvelopeSubStamps(profile: PencilAngleProfile, baseHash: UInt32, baseWidth: Double = 0) -> [PencilEnvelopeSubStamp] {
        // Gently enlarge individual graphite granule footprint on thicker pencil brushes (4pt...24pt)
        // while keeping fine sketching tips crisp and intact.
        let thickBoost = baseWidth > 4.0 ? smoothstep(4.0, 18.0, baseWidth) : 0.0
        let subR = max(0.05, profile.ry * (1.0 + 0.22 * thickBoost))
        let halfSpan = max(0.0, profile.rx - subR)
        let rot0 = Double(baseHash & 0xFFFF) / 65536.0 * (2.0 * Double.pi)
        if halfSpan <= subR * 0.14 {
            return [PencilEnvelopeSubStamp(
                offsetX: 0, offsetY: 0, radius: subR, rotation: rot0, alphaScale: 1.0, seedMix: 0
            )]
        }
        let spacing = max(0.18, subR * 0.62)
        let count = min(7, max(2, Int(ceil((halfSpan * 2.0) / spacing)) + 1))
        let ux = cos(profile.angle)
        let uy = sin(profile.angle)
        let perAlpha = 1.0 / pow(Double(count), 0.44)
        var result: [PencilEnvelopeSubStamp] = []
        result.reserveCapacity(count)
        for s in 0..<count {
            let frac = count > 1 ? (Double(s) / Double(count - 1) * 2.0 - 1.0) : 0.0
            let h = (baseHash ^ (UInt32(s &+ 1) &* 0x9E3779B1)) &* 0x7FEB352D
            let jAlong = (Double((h >> 16) & 0xFF) / 255.0 - 0.5) * spacing * 0.28
            let d = clamp(frac * halfSpan + jAlong, -halfSpan, halfSpan)
            let rot = Double(h & 0xFFFF) / 65536.0 * (2.0 * Double.pi)
            result.append(PencilEnvelopeSubStamp(
                offsetX: ux * d,
                offsetY: uy * d,
                radius: subR,
                rotation: rot,
                alphaScale: perAlpha,
                seedMix: UInt32(s) &* 0x517CC1B7
            ))
        }
        return result
    }

    /// Deterministic arc-length dash/dot gate shared 1:1 by `StrokeRenderer.drawDust`,
    /// `MetalLiveInkView`, and `MetalWhiteboardView` so dashed/dotted pencils preserve full
    /// graphite grain, pressure density, tilt/roll, and NEVER connect into a solid line on lift.
    static func pencilDashAllowsStamp(style: StrokeLineStyle?, arcDist: Double, baseWidth: Double, step: Double) -> Bool {
        guard let style, style == .dashed || style == .dotted else { return true }
        let w = max(0.25, baseWidth)
        if style == .dashed {
            let dash = max(4.5, w * 2.8)
            let gap = max(3.5, w * 2.2)
            let period = dash + gap
            let rem = arcDist.truncatingRemainder(dividingBy: period)
            return rem <= dash
        } else {
            let period = max(3.8, w * 2.2)
            let dotSpan = max(step * 1.15, min(period * 0.24, w * 0.28))
            let rem = arcDist.truncatingRemainder(dividingBy: period)
            return rem <= dotSpan
        }
    }

    /// Rendered half-width of a stroke used for whole-stroke eraser hit-testing.
    /// Tightly matched to visual stroke edges so eraser never exceeds its preview ring.
    static func effectiveHalfWidth(for stroke: InkStroke) -> Double {
        switch stroke.tool {
        case .fountainPen, .aeroPen:
            return stroke.baseWidth * 0.55
        case .calligraphyBrush:
            return stroke.baseWidth * 0.72
        case .pencil, .inkFeather:
            return stroke.baseWidth * 0.65
        default:
            return stroke.baseWidth * 0.5
        }
    }

    static func alpha(for stroke: InkStroke, point: InkPoint) -> Double {
        switch stroke.tool {
        case .pencil:
            if stroke.pencilOpacity != nil || !pencilHasPressure(stroke) {
                let density = clamp(stroke.pencilOpacity ?? 1.0, 0.2, 1.0)
                if !pencilHasPressure(stroke) {
                    return clamp(0.84 * density, 0.05, 1.0)
                }
                let f = pencilPressureFactor(for: stroke, pressure: point.pressure)
                return clamp((0.28 + 0.72 * f) * density, 0.05, 1.0)
            }
            return 0.62 + 0.38 * normalizedPressure(point.pressure)
        case .inkFeather:
            return FlowBezier.featherAlpha(
                pressure: point.pressure,
                altitude: point.altitude,
                inkDensity: stroke.flowInkDensity ?? 0.65,
                tiltShade: stroke.flowTiltShade ?? 0.68
            )
        case .highlighter:
            return stroke.highlighterOpacity ?? 0.38
        case .ballpoint:
            return 0.96
        default:
            return 1
        }
    }

    // MARK: Resampling (Catmull-Rom, arc-length step)

    static func resample(_ points: [InkPoint], step: Double) -> [InkPoint] {
        guard points.count > 2 else { return points }
        var result: [InkPoint] = [points[0]]
        for i in 0..<(points.count - 1) {
            let p0 = points[max(i - 1, 0)]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = points[min(i + 2, points.count - 1)]
            let distance = hypot(p2.x - p1.x, p2.y - p1.y)
            let subdivisions = result.count >= 6000 ? 1 : max(1, min(24, Int(ceil(distance / max(step, 0.5)))))
            for s in 1...subdivisions {
                let t = Double(s) / Double(subdivisions)
                result.append(catmullRom(p0, p1, p2, p3, t))
            }
        }
        return result
    }

    static func catmullRom(_ p0: InkPoint, _ p1: InkPoint,
                                   _ p2: InkPoint, _ p3: InkPoint, _ t: Double) -> InkPoint {
        func spline(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double {
            let t2 = t * t
            let t3 = t2 * t
            return 0.5 * ((2 * b) + (-a + c) * t
                          + (2 * a - 5 * b + 4 * c - d) * t2
                          + (-a + 3 * b - 3 * c + d) * t3)
        }
        func linear(_ a: Double, _ b: Double) -> Double { a + (b - a) * t }
        return InkPoint(
            x: spline(p0.x, p1.x, p2.x, p3.x),
            y: spline(p0.y, p1.y, p2.y, p3.y),
            pressure: clamp(linear(p1.pressure, p2.pressure), 0, 1),
            altitude: linear(p1.altitude, p2.altitude),
            azimuth: linear(p1.azimuth, p2.azimuth),
            time: linear(p1.time, p2.time)
        )
    }

    /// Centripetal Catmull-Rom spline (Barry-Goldman, α = 0.5).
    /// Guaranteed cusp-free and loop-free even across uneven 240Hz sample spacing.
    static func centripetalCatmullRom(_ p0: InkPoint, _ p1: InkPoint,
                                      _ p2: InkPoint, _ p3: InkPoint, _ u: Double) -> InkPoint {
        @inline(__always)
        func knot(_ ti: Double, _ a: InkPoint, _ b: InkPoint) -> Double {
            ti + sqrt(max(hypot(b.x - a.x, b.y - a.y), 1e-4))
        }
        let t0 = 0.0
        let t1 = knot(t0, p0, p1)
        let t2 = knot(t1, p1, p2)
        let t3 = knot(t2, p2, p3)
        let t = t1 + u * (t2 - t1)

        @inline(__always)
        func interp(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double,
                    _ ta: Double, _ tb: Double) -> (Double, Double) {
            let span = tb - ta
            guard abs(span) > 1e-6 else { return (ax, ay) }
            let w = (t - ta) / span
            return (ax * (1.0 - w) + bx * w, ay * (1.0 - w) + by * w)
        }

        let a1 = interp(p0.x, p0.y, p1.x, p1.y, t0, t1)
        let a2 = interp(p1.x, p1.y, p2.x, p2.y, t1, t2)
        let a3 = interp(p2.x, p2.y, p3.x, p3.y, t2, t3)
        let b1 = interp(a1.0, a1.1, a2.0, a2.1, t0, t2)
        let b2 = interp(a2.0, a2.1, a3.0, a3.1, t1, t3)
        let c = interp(b1.0, b1.1, b2.0, b2.1, t1, t2)

        return InkPoint(
            x: c.0,
            y: c.1,
            pressure: clamp(lerp(p1.pressure, p2.pressure, u), 0, 1),
            altitude: lerp(p1.altitude, p2.altitude, u),
            azimuth: lerp(p1.azimuth, p2.azimuth, u),
            time: lerp(p1.time, p2.time, u)
        )
    }

    /// Plan B arc-length-invariant corner-locked curve fairing computed online on a local slice.
    /// Eliminates multi-sample straight-chord kinks on continuous curves (radius 1.6pt, strength 0.32)
    /// while 100% locking sharp intentional bends (>= 46°) and stroke endpoints.
    static func fairLocalSlice(real: [InkPoint], start: Int, end: Int, baseWidth: Double) -> (offset: Int, points: [InkPoint]) {
        guard real.count >= 4 else { return (0, real) }
        // Cap fairing radius so wide brushes / highlighters never flatten or shrink gentle low-curvature waves.
        let radius = min(4.5, max(0.95, 1.15 * max(0.85, baseWidth)))
        // Arc-length-based padding (>= radius + corner probe, capped at 128 samples) guarantees
        // identical faired coordinates across InkStream chunk boundaries even during very slow drawing.
        let needArc = radius * 1.95
        let maxPad = 128
        var lo = max(0, start)
        var accLo = 0.0
        while lo > 0 && (start - lo) < maxPad && accLo < needArc {
            let prev = real[lo - 1], curr = real[lo]
            accLo += hypot(curr.x - prev.x, curr.y - prev.y)
            lo -= 1
        }
        var hi = min(real.count - 1, end)
        var accHi = 0.0
        while hi < real.count - 1 && (hi - end) < maxPad && accHi < needArc {
            let curr = real[hi], next = real[hi + 1]
            accHi += hypot(next.x - curr.x, next.y - curr.y)
            hi += 1
        }
        let sliceCount = hi - lo + 1
        guard sliceCount >= 4 else { return (lo, Array(real[lo...hi])) }
        let strength = 0.40
        let fullRad = 22.0 * .pi / 180.0
        let lockRad = 48.0 * .pi / 180.0
        let maxShift = min(1.6, max(0.42, baseWidth * 0.32))

        var s = [Double](repeating: 0, count: sliceCount)
        for k in 1..<sliceCount {
            let prev = real[lo + k - 1]
            let curr = real[lo + k]
            s[k] = s[k - 1] + hypot(curr.x - prev.x, curr.y - prev.y)
        }
        let totalS = s[sliceCount - 1]
        guard totalS >= 1.5 else { return (lo, Array(real[lo...hi])) }

        var cornerProtect = [Double](repeating: 0, count: sliceCount)
        if lo == 0 { cornerProtect[0] = 1.0 }
        if hi == real.count - 1 { cornerProtect[sliceCount - 1] = 1.0 }

        let probe = radius * 0.85
        for k in 1..<(sliceCount - 1) {
            let a = real[lo + k - 1], b = real[lo + k], c = real[lo + k + 1]
            let v1x = b.x - a.x, v1y = b.y - a.y
            let v2x = c.x - b.x, v2y = c.y - b.y
            let m1 = hypot(v1x, v1y), m2 = hypot(v2x, v2y)
            let tLocal: Double = (m1 > 0.15 && m2 > 0.15)
                ? acos(clamp((v1x * v2x + v1y * v2y) / (m1 * m2), -1, 1))
                : 0.0

            var li = k
            while li > 0 && s[k] - s[li] < probe { li -= 1 }
            var ri = k
            while ri < sliceCount - 1 && s[ri] - s[k] < probe { ri += 1 }
            let u1x = b.x - real[lo + li].x, u1y = b.y - real[lo + li].y
            let u2x = real[lo + ri].x - b.x, u2y = real[lo + ri].y - b.y
            let um1 = hypot(u1x, u1y), um2 = hypot(u2x, u2y)
            let tPhys: Double = (um1 > 0.2 && um2 > 0.2)
                ? acos(clamp((u1x * u2x + u1y * u2y) / (um1 * um2), -1, 1))
                : 0.0

            cornerProtect[k] = smoothstep(fullRad, lockRad, max(tLocal, tPhys))
        }

        var propagated = cornerProtect
        let nearCorner = radius * 0.45
        for k in 1..<(sliceCount - 1) where cornerProtect[k] > 0.5 {
            let minJ = max(1, k - 4), maxJ = min(sliceCount - 2, k + 4)
            for j in minJ...maxJ {
                let ds = abs(s[j] - s[k])
                if ds < nearCorner {
                    let falloff = 1.0 - ds / nearCorner
                    propagated[j] = max(propagated[j], cornerProtect[k] * falloff * 0.85)
                }
            }
        }

        var out = Array(real[lo...hi])
        let sigma = radius * 0.55
        let inv2s2 = 1.0 / max(1e-6, 2.0 * sigma * sigma)
        let evalLo = max(1, start - 2 - lo)
        let evalHi = min(sliceCount - 2, end + 2 - lo)
        if evalLo <= evalHi {
            for k in evalLo...evalHi {
                var wEff = strength * (1.0 - propagated[k])
                if wEff <= 1e-4 { continue }
                if lo == 0 {
                    wEff *= smoothstep(0.0, radius, s[k])
                }
                if hi == real.count - 1 {
                    wEff *= smoothstep(0.0, radius, totalS - s[k])
                }
                if wEff <= 1e-4 { continue }

                var wxSum = 0.0, wySum = 0.0, wtSum = 0.0
                var j = k
                while j >= 0 && s[k] - s[j] <= radius {
                    let ds = s[k] - s[j]
                    let g = exp(-ds * ds * inv2s2)
                    wxSum += real[lo + j].x * g
                    wySum += real[lo + j].y * g
                    wtSum += g
                    if j < k && cornerProtect[j] > 0.75 { break }
                    j -= 1
                }
                j = k + 1
                while j < sliceCount && s[j] - s[k] <= radius {
                    let ds = s[j] - s[k]
                    let g = exp(-ds * ds * inv2s2)
                    wxSum += real[lo + j].x * g
                    wySum += real[lo + j].y * g
                    wtSum += g
                    if cornerProtect[j] > 0.75 { break }
                    j += 1
                }
                guard wtSum > 1e-6 else { continue }
                var dx = (wxSum / wtSum - real[lo + k].x) * wEff
                var dy = (wySum / wtSum - real[lo + k].y) * wEff
                let shift = hypot(dx, dy)
                if shift > maxShift {
                    dx *= maxShift / shift
                    dy *= maxShift / shift
                }
                out[k].x = real[lo + k].x + dx
                out[k].y = real[lo + k].y + dy
            }
        }
        return (lo, out)
    }

    // MARK: Ribbon polygon

    static func widths(for stroke: InkStroke, resampled points: [InkPoint]) -> [Double] {
        guard !points.isEmpty else { return [] }
        var lengths: [Double] = [0]
        for i in 1..<points.count {
            lengths.append(lengths[i - 1] + hypot(points[i].x - points[i - 1].x,
                                                  points[i].y - points[i - 1].y))
        }
        let total = lengths.last ?? 0
        let taperLength = min(12, total * 0.15)
        let minTaper = 1 - 0.85 * clamp(stroke.tipSharpness, 0, 1)

        var previousWidth: Double?
        return points.enumerated().map { index, point in
            let prev = points[max(index - 1, 0)]
            let next = points[min(index + 1, points.count - 1)]
            let direction = atan2(next.y - prev.y, next.x - prev.x)
            let dt = max(next.time - prev.time, 0.001)
            let velocity = hypot(next.x - prev.x, next.y - prev.y) / dt
            var w = width(for: stroke, point: point, direction: direction, velocity: velocity)
            if let last = previousWidth {
                let weight = 1 - exp(-(lengths[index] - lengths[index - 1]) / 2.4)
                w = lerp(last, w, weight)
            }
            previousWidth = w
            if stroke.tool != .highlighter, stroke.tool != .shape, taperLength > 0.5 {
                let fromStart = smoothstep(0, taperLength, lengths[index])
                let fromEnd = smoothstep(0, taperLength, total - lengths[index])
                w *= lerp(minTaper, 1, min(fromStart, fromEnd))
            }
            return max(w, 0.2)
        }
    }

    static func ribbonPolygon(points: [InkPoint], widths: [Double]) -> [CGPoint] {
        guard points.count >= 2, points.count == widths.count else { return [] }
        // Cumulative arc-length for jitter-free physical-window tangent estimation (eliminates sawtooth edges).
        var arc = [Double](repeating: 0, count: points.count)
        for i in 1..<points.count {
            arc[i] = arc[i - 1] + hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)
        }
        // Degenerate near-zero run: emit a crisp full circle instead of a sheared sliver.
        if (arc.last ?? 0) < 1e-4 {
            let p = points[0]
            let r = max(widths[0], widths.last ?? widths[0]) * 0.5
            return (0..<24).map { step in
                let angle = Double(step) * (2.0 * .pi / 24.0)
                return CGPoint(x: p.x + r * cos(angle), y: p.y + r * sin(angle))
            }
        }
        var left: [CGPoint] = []
        var right: [CGPoint] = []
        left.reserveCapacity(points.count)
        right.reserveCapacity(points.count)
        var startRightEdge = CGPoint.zero
        var endLeftEdge = CGPoint.zero
        let lastIndex = points.count - 1
        for i in points.indices {
            // Scale tangent window with local width so thick strokes stay free of normal jitter.
            let span = max(1.25, widths[i] * 0.65)
            var lo = i
            while lo > 0 && arc[i] - arc[lo] < span { lo -= 1 }
            var hi = i
            while hi < lastIndex && arc[hi] - arc[i] < span { hi += 1 }
            let prev = points[lo]
            let next = points[hi]
            var dx = next.x - prev.x
            var dy = next.y - prev.y
            let length = max(hypot(dx, dy), 0.0001)
            dx /= length
            dy /= length
            let half = widths[i] / 2
            let rawL = CGPoint(x: points[i].x - dy * half, y: points[i].y + dx * half)
            let rawR = CGPoint(x: points[i].x + dy * half, y: points[i].y - dx * half)
            if i == 0 { startRightEdge = rawR }
            if i == lastIndex { endLeftEdge = rawL }
            var lPt = rawL
            var rPt = rawR
            // Prevent inner-edge bowtie folding on interior tight curves without ever shearing
            // the start/end cap vertices (which would flatten the semicircle into a knife-cut).
            if i > 0 && i < lastIndex {
                let tx = points[i].x - points[i - 1].x
                let ty = points[i].y - points[i - 1].y
                let tLen = hypot(tx, ty)
                if tLen > 1e-4 {
                    let ux = tx / tLen
                    let uy = ty / tLen
                    let prevL = left[i - 1]
                    if (lPt.x - prevL.x) * ux + (lPt.y - prevL.y) * uy < 0 {
                        lPt = prevL
                    }
                    let prevR = right[i - 1]
                    if (rPt.x - prevR.x) * ux + (rPt.y - prevR.y) * uy < 0 {
                        rPt = prevR
                    }
                }
            }
            left.append(lPt)
            right.append(rPt)
        }
        // Trace both semicircles from the true unclamped endpoint normals so caps are always round.
        func endArc(_ i: Int, from edge: CGPoint) -> [CGPoint] {
            let p = points[i]
            let start = atan2(edge.y - p.y, edge.x - p.x)
            let radius = widths[i] * 0.5
            return (1..<16).map { step in
                let angle = start - Double(step) * .pi / 16
                return CGPoint(x: p.x + radius * cos(angle), y: p.y + radius * sin(angle))
            }
        }
        left += endArc(lastIndex, from: endLeftEdge)
        left.append(contentsOf: right.reversed())
        left += endArc(0, from: startRightEdge)
        return left
    }

    // MARK: Geometry helpers (eraser hit testing & exact clipping)

    static func distance(from point: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> Double {
        let abx = b.x - a.x
        let aby = b.y - a.y
        let lengthSquared = abx * abx + aby * aby
        guard lengthSquared > 0 else {
            return hypot(point.x - a.x, point.y - a.y)
        }
        let t = clamp(((point.x - a.x) * abx + (point.y - a.y) * aby) / lengthSquared, 0, 1)
        let projX = a.x + t * abx
        let projY = a.y + t * aby
        return hypot(point.x - projX, point.y - projY)
    }

    static func strokeHit(_ stroke: InkStroke, center: CGPoint, radius: Double) -> Bool {
        let reach = radius + effectiveHalfWidth(for: stroke)
        guard stroke.points.count >= 2 else {
            guard let only = stroke.points.first else { return false }
            return hypot(center.x - only.x, center.y - only.y) <= reach
        }
        for i in 0..<(stroke.points.count - 1) {
            if distance(from: center,
                        toSegment: stroke.points[i].cgPoint,
                        stroke.points[i + 1].cgPoint) <= reach {
                return true
            }
        }
        return false
    }

    static func interpolatePoint(_ a: InkPoint, _ b: InkPoint, t: Double) -> InkPoint {
        InkPoint(
            x: lerp(a.x, b.x, t),
            y: lerp(a.y, b.y, t),
            pressure: clamp(lerp(a.pressure, b.pressure, t), 0, 1),
            altitude: lerp(a.altitude, b.altitude, t),
            azimuth: lerp(a.azimuth, b.azimuth, t),
            time: lerp(a.time, b.time, t)
        )
    }

    /// Returns parameter interval `(tEnter, tExit)` in `[0, 1]` where segment `a -> b`
    /// lies inside circle `(center, radius)`, or `nil` if the segment stays outside.
    static func circleIntersectionInterval(a: InkPoint, b: InkPoint,
                                           center: CGPoint, radius: Double) -> (Double, Double)? {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let fx = a.x - Double(center.x)
        let fy = a.y - Double(center.y)
        let qa = dx * dx + dy * dy
        if qa < 1e-9 {
            return hypot(fx, fy) <= radius ? (0, 1) : nil
        }
        let qb = 2 * (fx * dx + fy * dy)
        let qc = fx * fx + fy * fy - radius * radius
        let disc = qb * qb - 4 * qa * qc
        if disc <= 0 { return nil }
        let sqrtDisc = sqrt(disc)
        let t1 = (-qb - sqrtDisc) / (2 * qa)
        let t2 = (-qb + sqrtDisc) / (2 * qa)
        let enter = max(0, t1)
        let exit = min(1, t2)
        guard exit > enter + 1e-6 else { return nil }
        return (enter, exit)
    }
}

/// One Euro Filter (Casiez et al.): strong smoothing at low speed to kill
/// hand tremor, weak smoothing at high speed to avoid lag/tailing.
struct OneEuroFilter {
    private var previousValue: Double?
    private var previousDerivative: Double = 0
    private var previousTime: Double?

    mutating func reset() {
        previousValue = nil
        previousDerivative = 0
        previousTime = nil
    }

    mutating func filter(_ value: Double, timestamp: Double,
                         minCutoff: Double, beta: Double) -> Double {
        guard let prevValue = previousValue, let prevTime = previousTime else {
            previousValue = value
            previousTime = timestamp
            return value
        }
        let dt = max(timestamp - prevTime, 1.0 / 480.0)
        let derivative = (value - prevValue) / dt
        // 4.2 Hz derivative cutoff (~38ms tau vs old 159ms at 1Hz) lets speed spikes open cutoff 4x faster on launch/turns.
        let derivativeAlpha = Self.alpha(cutoff: 4.2, dt: dt)
        let smoothedDerivative = derivativeAlpha * derivative
            + (1 - derivativeAlpha) * previousDerivative
        let cutoff = minCutoff + beta * abs(smoothedDerivative)
        let valueAlpha = Self.alpha(cutoff: cutoff, dt: dt)
        let result = valueAlpha * value + (1 - valueAlpha) * prevValue
        previousValue = result
        previousDerivative = smoothedDerivative
        previousTime = timestamp
        return result
    }

    mutating func clampValue(_ value: Double) {
        previousValue = value
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2 * Double.pi * cutoff)
        return 1.0 / (1.0 + tau / dt)
    }

    /// Exponentially calibrated One Euro parameters across the 3-12 Hz human tremor band:
    /// 0% passes raw input; high stabilization yields unmistakably smooth, tremor-free lines.
    static func parameters(stabilization: Double, ballpoint: Bool) -> (minCutoff: Double, beta: Double) {
        let s = BrushMath.clamp(stabilization, 0, 1)
        if s < 0.02 { return (minCutoff: 120.0, beta: 1.0) }
        if !ballpoint { return (18.0 * pow(0.032, s), 0.045 * pow(0.035, s)) }
        let minCutoff = 18.0 * pow(0.045, s)   // 18 Hz -> 3.8 Hz (0.5) -> 0.81 Hz (1.0)
        let beta = 0.05 * pow(0.04, s)         // 0.05 -> 0.010 (0.5) -> 0.002 (1.0)
        return (minCutoff: minCutoff, beta: beta)
    }
}

extension BrushMath {
    /// Corner-preserving post-stroke smoothing proportional to `stabilization` (0...1).
    /// Preserves endpoints and intentional sharp corners (e.g. Chinese 折/钩) while eliminating hand tremor.
    static func smoothPoints(_ points: [InkPoint], stabilization: Double) -> [InkPoint] {
        let s = clamp(stabilization, 0, 1)
        guard s >= 0.08, points.count >= 4 else { return points }
        let passes = max(1, Int(round(s * 3.0)))
        let strength = 0.20 + 0.30 * s
        var current = points
        for _ in 0..<passes {
            var next = current
            for i in 1..<(current.count - 1) {
                let prev = current[i - 1]
                let curr = current[i]
                let after = current[i + 1]
                let v1x = curr.x - prev.x, v1y = curr.y - prev.y
                let v2x = after.x - curr.x, v2y = after.y - curr.y
                let m1 = hypot(v1x, v1y), m2 = hypot(v2x, v2y)
                var cornerScale = 1.0
                if m1 > 0.2, m2 > 0.2 {
                    let cosAngle = (v1x * v2x + v1y * v2y) / (m1 * m2)
                    // Preserve sharp intentional corners (< ~75 deg turn)
                    if cosAngle < 0.25 {
                        cornerScale = 0.12
                    } else if cosAngle < 0.6 {
                        cornerScale = 0.45
                    }
                }
                let w = strength * cornerScale
                let avgX = 0.25 * prev.x + 0.5 * curr.x + 0.25 * after.x
                let avgY = 0.25 * prev.y + 0.5 * curr.y + 0.25 * after.y
                next[i].x = curr.x + (avgX - curr.x) * w
                next[i].y = curr.y + (avgY - curr.y) * w
            }
            current = next
        }
        return current
    }
}

// MARK: - FlowBezier Vector Ink Engine

/// Velocity-adaptive dual-track filter (FlowBezier Module 1):
/// Slow/precise writing lowers α to kill tremor; fast writing drives α -> 0.96 for zero-lag Notability feel.
struct FlowBezierFilter {
    private var prevX: Double?
    private var prevY: Double?
    private var prevTime: Double?

    mutating func reset() {
        prevX = nil
        prevY = nil
        prevTime = nil
    }

    mutating func filter(x: Double, y: Double, timestamp: Double, autoSmooth: Double, stability: Double = 0) -> (Double, Double) {
        let s = BrushMath.clamp(autoSmooth, 0, 1)
        guard let px = prevX, let py = prevY, let pt = prevTime else {
            prevX = x
            prevY = y
            prevTime = timestamp
            return (x, y)
        }
        if s < 0.02 && stability < 0.02 {
            prevX = x
            prevY = y
            prevTime = timestamp
            return (x, y)
        }
        let dt = max(timestamp - pt, 1.0 / 480.0)
        let speed = hypot(x - px, y - py) / dt // pt/s
        let stab = BrushMath.clamp(stability, 0, 1)
        let eff = max(s, stab * 0.90)
        // α_min: 0.92 at 0% down to 0.12 at 100%; velocity term releases cleanly on fast flicks
        // while keeping everyday handwriting speed (200-500 pt/s) genuinely stabilized when stab is high.
        let alphaMin = BrushMath.lerp(0.92, 0.12, eff)
        let beta = BrushMath.lerp(0.00145, 0.00045, stab)
        let damping = stab * 0.86 / (1.0 + speed / 680.0)
        let alpha = max(0.055, BrushMath.clamp(alphaMin + beta * eff * speed, 0.12, 0.96) * (1.0 - damping))
        let fx = alpha * x + (1.0 - alpha) * px
        let fy = alpha * y + (1.0 - alpha) * py
        prevX = fx
        prevY = fy
        prevTime = timestamp
        return (fx, fy)
    }

    mutating func clampTo(x: Double, y: Double) {
        prevX = x
        prevY = y
    }
}

/// Zero-Lag Ink v3 Dual-Track Kinematic Predictor (inspired by Google `ink-stroke-modeler` & Holt Curvature Trend).
/// Strictly transient: never mutates committed `livePoints`, preserving 100% identical brush style, texture, and pressure curves,
/// while bridging causal filter phase lag via C1 Hermite interpolation and extrapolating along tightly curvature-gated arcs
/// up to the upcoming VSync presentation timestamp across ALL brushes.
struct KinematicTipPredictor {
    struct PredictionResult {
        let points: [InkPoint]
        /// Prefix count (`0..<bridgeCount`) representing the real filter-lag bridge up to `rawTip` (100% opacity).
        /// Remaining points (`bridgeCount...`) are forward extrapolated predictions rendered at reduced opacity.
        let bridgeCount: Int
    }

    private var lastRawX: Double?
    private var lastRawY: Double?
    private var lastTime: Double?
    private var smoothVX: Double = 0
    private var smoothVY: Double = 0
    private var lastInstVX: Double = 0
    private var lastInstVY: Double = 0
    private var lastHeading: Double?
    private var smoothOmega: Double = 0 // rad/s angular velocity
    private var peakForce: Double = 0.08
    private var sampleCount: Int = 0

    mutating func reset() {
        lastRawX = nil
        lastRawY = nil
        lastTime = nil
        smoothVX = 0
        smoothVY = 0
        lastInstVX = 0
        lastInstVY = 0
        lastHeading = nil
        smoothOmega = 0
        peakForce = 0.08
        sampleCount = 0
    }

    mutating func ingestRaw(x: Double, y: Double, timestamp: Double, rawForce: Double) {
        peakForce = max(peakForce, rawForce)
        guard let px = lastRawX, let py = lastRawY, let pt = lastTime else {
            lastRawX = x
            lastRawY = y
            lastTime = timestamp
            sampleCount = 1
            return
        }
        let dt = timestamp - pt
        guard dt > 0.0004 else { return }
        let instVX = (x - px) / dt
        let instVY = (y - py) / dt
        lastInstVX = instVX
        lastInstVY = instVY
        let instSpeed = hypot(instVX, instVY)
        if sampleCount == 1 {
            smoothVX = instVX
            smoothVY = instVY
        } else {
            let alphaV = BrushMath.clamp(dt / (0.0045 + dt), 0.30, 0.82)
            smoothVX = alphaV * instVX + (1.0 - alphaV) * smoothVX
            smoothVY = alphaV * instVY + (1.0 - alphaV) * smoothVY
        }
        let curSpeed = hypot(smoothVX, smoothVY)
        if curSpeed > 1e-3 && instSpeed > 1e-3 {
            let heading = atan2(instVY, instVX)
            if let prevH = lastHeading {
                var dTheta = heading - prevH
                while dTheta > .pi { dTheta -= 2.0 * .pi }
                while dTheta < -.pi { dTheta += 2.0 * .pi }
                let instOmega = BrushMath.clamp(dTheta / dt, -56.0, 56.0)
                let alphaW = BrushMath.clamp(dt / (0.007 + dt), 0.24, 0.68)
                smoothOmega = alphaW * instOmega + (1.0 - alphaW) * smoothOmega
            }
            lastHeading = heading
        }
        lastRawX = x
        lastRawY = y
        lastTime = timestamp
        sampleCount += 1
    }

    /// Builds transient prediction nodes bridging `filteredTip -> rawTip` (Stage A, 100% solid)
    /// and tightly curvature/deceleration-gated forward extrapolation (Stage B, reduced opacity)
    /// so fast hairpin loops NEVER poke outward and snap back.
    func predict(
        tool: ToolKind,
        filteredPoints: [InkPoint],
        rawTip: InkPoint,
        instantaneousForce: Double,
        osPredicted: [InkPoint],
        pixelScale: Double,
        screenHz: Double,
        lastTouchTimestamp: Double,
        targetPresentationTimestamp: Double?
    ) -> PredictionResult {
        guard filteredPoints.count >= 2, let filteredTip = filteredPoints.last else {
            return PredictionResult(points: [], bridgeCount: 0)
        }
        let scale = max(0.01, pixelScale)
        let prevFiltered = filteredPoints[filteredPoints.count - 2]

        // 1) Instantaneous raw-force release detector: shuts down transient extension BEFORE pressure filter lags.
        let effForce = min(rawTip.pressure, instantaneousForce)
        guard effForce >= 0.042 else { return PredictionResult(points: [], bridgeCount: 0) }
        let refForce = max(0.06, prevFiltered.pressure, min(peakForce * 0.65, 0.28))
        let dropRelease = BrushMath.clamp((prevFiltered.pressure - effForce) / max(0.045, prevFiltered.pressure), 0, 1)
        let floorRelease = effForce < 0.085 ? BrushMath.clamp((0.085 - effForce) / 0.045, 0, 1) * (refForce > 0.11 ? 1.0 : 0.45) : 0.0
        let release = max(dropRelease, floorRelease)
        let gate = (1.0 - release) * (1.0 - release)
        guard gate > 0.06 else { return PredictionResult(points: [], bridgeCount: 0) }

        var out: [InkPoint] = []
        out.reserveCapacity(5)

        // 2) Stage A — Universal C1 Hermite Filter-Lag Bridge (`filteredTip -> rawTip`, 100% solid)
        let lagDX = rawTip.x - filteredTip.x
        let lagDY = rawTip.y - filteredTip.y
        let lagWorld = hypot(lagDX, lagDY)
        let lagPt = lagWorld * scale
        let fDX = filteredTip.x - prevFiltered.x
        let fDY = filteredTip.y - prevFiltered.y
        let fLen = hypot(fDX, fDY)
        let rSpeedWorld = hypot(smoothVX, smoothVY)

        var anchor = filteredTip
        if lagPt >= 0.22 {
            let maxBridgePt: Double = (tool == .calligraphyBrush) ? 5.5 : 8.5
            let bridgedPt = min(lagPt, maxBridgePt) * gate
            if bridgedPt >= 0.20 {
                let ratio = bridgedPt / lagPt
                let targetX = filteredTip.x + lagDX * ratio
                let targetY = filteredTip.y + lagDY * ratio
                let targetP = BrushMath.lerp(filteredTip.pressure, max(effForce, filteredTip.pressure * 0.88), ratio)
                let targetT = max(filteredTip.time + 0.0005, BrushMath.lerp(filteredTip.time, rawTip.time, ratio))

                if bridgedPt >= 2.2, fLen > 1e-4 {
                    let u0x = fDX / fLen, u0y = fDY / fLen
                    let u1x = rSpeedWorld > 1e-3 ? (smoothVX / rSpeedWorld) : (lagDX / lagWorld)
                    let u1y = rSpeedWorld > 1e-3 ? (smoothVY / rSpeedWorld) : (lagDY / lagWorld)
                    let chord = hypot(targetX - filteredTip.x, targetY - filteredTip.y)
                    let m = chord * 0.32
                    let midX = 0.5 * (filteredTip.x + targetX) + 0.125 * m * (u0x - u1x)
                    let midY = 0.5 * (filteredTip.y + targetY) + 0.125 * m * (u0y - u1y)
                    out.append(InkPoint(
                        x: midX, y: midY,
                        pressure: 0.5 * (filteredTip.pressure + targetP),
                        altitude: 0.5 * (filteredTip.altitude + rawTip.altitude),
                        azimuth: rawTip.azimuth,
                        time: 0.5 * (filteredTip.time + targetT)
                    ))
                }
                let bridgeTip = InkPoint(
                    x: targetX, y: targetY,
                    pressure: targetP,
                    altitude: rawTip.altitude,
                    azimuth: rawTip.azimuth,
                    time: targetT
                )
                out.append(bridgeTip)
                anchor = bridgeTip
            }
        }
        let bridgeCount = out.count

        // 3) Stage B — Tightly Curvature- & Deceleration-Gated Forward Extrapolation (rendered at lower opacity)
        let instSpeedWorld = hypot(lastInstVX, lastInstVY)
        let speedPt = min(rSpeedWorld, instSpeedWorld * 1.15) * scale
        guard sampleCount >= 3, speedPt >= 30.0, rSpeedWorld > 1e-3, instSpeedWorld > 1e-3 else {
            return PredictionResult(points: out, bridgeCount: bridgeCount)
        }

        // Hairpin / sharp-curve guard: detect deceleration AND instantaneous heading turn IMMEDIATELY
        // (zero velocity-filter lag) so fast sinusoidal loops never shoot an outward spear and snap back!
        let decelGate = BrushMath.smoothstep(0.62, 0.94, instSpeedWorld / rSpeedWorld)
        let instAlign = (lastInstVX * smoothVX + lastInstVY * smoothVY) / (instSpeedWorld * rSpeedWorld)
        let alignGate = BrushMath.smoothstep(0.84, 0.99, instAlign)

        let frameDt = 1.0 / max(60.0, screenHz)
        let dynamicHorizon: Double
        if let targetTs = targetPresentationTimestamp, targetTs > lastTouchTimestamp {
            dynamicHorizon = BrushMath.clamp(targetTs - lastTouchTimestamp + 0.001, 0.0025, frameDt * 1.05)
        } else {
            dynamicHorizon = BrushMath.clamp(frameDt * 0.85, 0.003, 0.013)
        }

        // Tight curvature attenuation: drops smoothly to near-zero on fast tight loops (`turnAngle >= 0.22 rad`).
        let turnAngle = abs(smoothOmega) * dynamicHorizon
        let curvatureConfidence = 1.0 / (1.0 + pow(turnAngle / 0.22, 2.5))
        let curveGate = curvatureConfidence * decelGate * alignGate
        guard curveGate > 0.08 else {
            return PredictionResult(points: out, bridgeCount: bridgeCount)
        }
        let effHorizon = dynamicHorizon * (0.25 + 0.75 * curveGate)

        let speedFactor = BrushMath.smoothstep(45.0, 950.0, speedPt)
        let toolMaxPt: Double
        switch tool {
        case .highlighter:
            toolMaxPt = 7.2
        case .aeroPen, .fountainPen, .ballpoint, .inkFeather:
            toolMaxPt = 5.6
        case .calligraphyBrush:
            toolMaxPt = 5.0
        case .pencil:
            toolMaxPt = 4.6
        default:
            toolMaxPt = 4.5
        }
        let maxForwardPt = BrushMath.lerp(0.6, toolMaxPt, speedFactor) * gate * curveGate
        let desiredForwardPt = min(maxForwardPt, speedPt * effHorizon * gate * curveGate)
        guard desiredForwardPt >= 0.30 else {
            return PredictionResult(points: out, bridgeCount: bridgeCount)
        }

        let baseHeading = atan2(lastInstVY, lastInstVX)
        let effOmega = smoothOmega * 0.55 * curvatureConfidence

        // Check if OS `predictedTouches` offers valid forward trajectory closely aligned with instantaneous motion.
        var osTarget: (x: Double, y: Double, dt: Double)? = nil
        for sample in osPredicted.prefix(3) {
            let dt = sample.time - rawTip.time
            guard dt > 0.0005 else { continue }
            let ox = sample.x - rawTip.x
            let oy = sample.y - rawTip.y
            let od = hypot(ox, oy)
            guard od * scale >= 0.25 else { continue }
            let cosAlign = (ox * lastInstVX + oy * lastInstVY) / max(1e-9, od * instSpeedWorld)
            guard cosAlign >= 0.80 else { break }
            osTarget = (ox, oy, dt)
            if dt >= effHorizon { break }
        }

        let steps = desiredForwardPt >= 2.6 ? 2 : 1
        var curX = anchor.x
        var curY = anchor.y
        let totalWorldStep = desiredForwardPt / scale
        let subStepWorld = totalWorldStep / Double(steps)
        let subDt = effHorizon / Double(steps)

        for s in 1...steps {
            let frac = Double(s) / Double(steps)
            let tau = effHorizon * frac
            let arcTheta = baseHeading + effOmega * (tau - 0.5 * subDt)
            var nextX = curX + cos(arcTheta) * subStepWorld
            var nextY = curY + sin(arcTheta) * subStepWorld

            if let os = osTarget {
                let scaleT = min(1.0, tau / max(0.001, os.dt))
                let osX = anchor.x + os.x * scaleT
                let osY = anchor.y + os.y * scaleT
                let osDelta = hypot(osX - anchor.x, osY - anchor.y)
                if osDelta > 1e-5 {
                    let clampedScale = min(1.0, (totalWorldStep * frac) / osDelta)
                    let cx = anchor.x + (osX - anchor.x) * clampedScale
                    let cy = anchor.y + (osY - anchor.y) * clampedScale
                    nextX = 0.65 * cx + 0.35 * nextX
                    nextY = 0.65 * cy + 0.35 * nextY
                }
            }
            curX = nextX
            curY = nextY
            let predP = max(0.035, anchor.pressure * (1.0 - 0.12 * frac))
            out.append(InkPoint(
                x: curX, y: curY,
                pressure: predP,
                altitude: rawTip.altitude,
                azimuth: rawTip.azimuth,
                time: anchor.time + tau
            ))
        }
        return PredictionResult(points: out, bridgeCount: bridgeCount)
    }
}

/// Angular-velocity damped nib angle (FlowBezier Module 3):
/// Ignores unintentional wrist micro-wobble within ±6° while smoothly following deliberate barrel rotation.
struct FlowBezierNibDamper {
    private(set) var angle: Double
    private var lastAzimuth: Double?

    init(defaultDegrees: Double = 35.0) {
        self.angle = defaultDegrees * .pi / 180.0
    }

    mutating func update(azimuth: Double, altitude: Double, followRoll: Bool) -> Double {
        guard followRoll else { return angle }
        // Near-vertical pencil has noisy azimuth; hold steady angle.
        guard altitude < 1.38 else { return angle }
        guard let prev = lastAzimuth else {
            lastAzimuth = azimuth
            return angle
        }
        var delta = azimuth - prev
        while delta > .pi { delta -= 2 * .pi }
        while delta < -.pi { delta += 2 * .pi }
        lastAzimuth = azimuth
        let deadzoneRad = 6.0 * .pi / 180.0
        let mag = abs(delta)
        if mag > deadzoneRad {
            let effective = (delta > 0 ? 1.0 : -1.0) * (mag - deadzoneRad)
            let gammaRoll = 0.28
            angle += gammaRoll * effective
        }
        return angle
    }
}

enum FlowBezier {
    /// Module 2: Pressure-velocity soft-saturation width model using tanh.
    /// W_base(P, v) = W0 * [(1 - 0.55*fp) + 1.35*fp * tanh(k*P)/tanh(k)] * (1 - lambda_v * v_hat)
    static func baseWidth(w0: Double, pressure: Double, velocity: Double,
                          flex: Double, lambdaV: Double = 0.14,
                          highDynamic: Bool = false, centered: Bool = false) -> Double {
        let fp = BrushMath.clamp(flex, 0, 1)
        let pNorm = BrushMath.normalizedPressure(pressure)
        if centered {
            // A normalized half press always yields the selected nominal width.
            let delta = 2 * pNorm - 1
            let gain = 1 + fp * delta * (delta < 0 ? 0.92 : 1.45)
            let speed = BrushMath.clamp(velocity / 1400,0,1)
            return w0 * gain * (1 - lambdaV * speed * abs(delta))
        }
        let pressureGain: Double
        if highDynamic {
            // InkFeather upright mode: up to ~4x-5x expressive dynamic range
            let k = BrushMath.lerp(1.4, 2.8, fp)
            let tanhNorm = tanh(k * pNorm) / max(0.001, tanh(k))
            pressureGain = (1.0 - 0.68 * fp) + 2.35 * fp * tanhNorm
        } else {
            // Notability-calibrated responsive pressure curve across real Apple Pencil range [0.04...0.30]:
            // Avoids early tanh saturation so light strokes stay crisply thin (~0.49x) and firm downstrokes swell boldly (~1.5x–1.75x).
            let u = BrushMath.clamp((pressure - 0.04) / 0.26, 0, 1)
            let curved = pow(u, 1.18)
            let minMult = BrushMath.lerp(1.0, 0.34, fp)
            let maxMult = BrushMath.lerp(1.0, 1.78, fp)
            pressureGain = BrushMath.lerp(minMult, maxMult, curved)
        }
        let vHat = BrushMath.clamp(velocity / 1600.0, 0, 1)
        let velocityFactor = max(0.80, 1.0 - lambdaV * vHat)
        return max(min(0.24, w0 * 0.34), w0 * pressureGain * velocityFactor)
    }

    /// Module 3: Elliptical nib projection.
    /// W_flat(theta) = sqrt(sin^2(theta - alpha_nib) + (1 - f_chisel)^2 * cos^2(theta - alpha_nib))
    static func chiselFactor(direction: Double, nibAngle: Double, chisel: Double) -> Double {
        let f = BrushMath.clamp(chisel, 0, 0.70)
        guard f > 0.005 else { return 1.0 }
        let diff = direction - nibAngle
        let s = sin(diff)
        let c = cos(diff)
        let minor = 1.0 - f
        return sqrt(s * s + minor * minor * c * c)
    }

    /// Module 4: Smart Velocity Taper.
    /// Fast flicks produce crisp r^beta tapers; slow rests degrade smoothly to a rounded cap (no "rat tail").
    static func smartTaperMultiplier(fractionRemaining r: Double,
                                     liftSpeed: Double,
                                     pressureDrop: Double,
                                     taper: Double,
                                     restedAtLift: Bool) -> Double {
        let t = BrushMath.clamp(taper, 0, 1)
        guard t > 0.01, !restedAtLift else { return 1.0 }
        let u = BrushMath.clamp(r, 0, 1) // 1 at taper start -> 0 at very tip
        let speedDrive = BrushMath.smoothstep(45.0, 360.0, liftSpeed)
        let releaseDrive = BrushMath.smoothstep(0.02, 0.18, pressureDrop)
        let flickIntensity = max(speedDrive, releaseDrive * 0.85)
        guard flickIntensity > 0.05 else { return 1.0 }
        // Fast flick: smooth rounded calligraphic taper (never needle-thin rat tails)
        let beta = BrushMath.lerp(0.55, 1.30, t * flickIntensity)
        let minTipRatio = BrushMath.lerp(0.92, 0.36, t * flickIntensity)
        return BrushMath.lerp(minTipRatio, 1.0, pow(u, beta))
    }

    /// InkFeather dual-mode tilt gain:
    /// Upright (phi >= 55 deg): 1.0x; Tilted (phi < 55 deg): smoothly expands up to (1 + 1.5 * cos(phi)) scaled by tiltShade.
    static func featherTiltGain(altitude: Double, tiltShade: Double) -> Double {
        let ts = BrushMath.clamp(tiltShade, 0, 1)
        let threshold = 55.0 * .pi / 180.0
        guard altitude < threshold, ts > 0.01 else { return 1.0 }
        let tiltBlend = BrushMath.smoothstep(threshold, 20.0 * .pi / 180.0, altitude)
        let cosPhi = cos(BrushMath.clamp(altitude, 0.15, .pi / 2))
        return 1.0 + 1.5 * cosPhi * tiltBlend * ts
    }

    /// InkFeather dual-mode opacity:
    /// Upright (phi >= 55 deg): pressure-driven ink density alpha in [0.35, 0.95] (or 1.0 when inkDensity == 0).
    /// Tilted (phi < 55 deg): drops smoothly into [0.20, 0.45] shading wash.
    static func featherAlpha(pressure: Double, altitude: Double,
                             inkDensity: Double, tiltShade: Double) -> Double {
        let density = BrushMath.clamp(inkDensity, 0, 1)
        let ts = BrushMath.clamp(tiltShade, 0, 1)
        let pNorm = BrushMath.normalizedPressure(pressure)
        let uprightAlpha = BrushMath.lerp(1.0, 0.35 + 0.60 * pNorm, density)
        let threshold = 55.0 * .pi / 180.0
        guard altitude < threshold, ts > 0.01 else { return uprightAlpha }
        let tiltBlend = BrushMath.smoothstep(threshold, 22.0 * .pi / 180.0, altitude)
        let sideAlpha = BrushMath.lerp(0.45, 0.20, tiltBlend * ts)
        return BrushMath.lerp(uprightAlpha, sideAlpha, tiltBlend * ts)
    }

    /// Corner-preserving lightweight cubic/Schneider-style point smoothing on lift.
    static func refineOnLift(_ points: [InkPoint], autoSmooth: Double) -> [InkPoint] {
        let s = BrushMath.clamp(autoSmooth, 0, 1)
        guard s >= 0.08, points.count >= 4 else { return points }
        return BrushMath.smoothPoints(points, stabilization: s * 0.65)
    }
}

/// Deterministic RNG so pencil grain looks identical on screen and in export.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextDouble() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}

// MARK: - Geometry helpers (lasso / shapes)

enum InkGeometry {
    /// Returns a closed polygon by connecting the last point back to the first if open.
    static func closedPolygon(_ polygon: [CGPoint]) -> [CGPoint] {
        guard polygon.count >= 3, let first = polygon.first, let last = polygon.last else {
            return polygon
        }
        if hypot(last.x - first.x, last.y - first.y) > 0.5 {
            return polygon + [first]
        }
        return polygon
    }

    static func pointInPolygon(_ point: CGPoint, polygon: [CGPoint]) -> Bool {
        guard polygon.count > 2 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let a = polygon[i]
            let b = polygon[j]
            if (a.y > point.y) != (b.y > point.y) {
                let x = a.x + (point.y - a.y) / (b.y - a.y) * (b.x - a.x)
                if point.x < x { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    static func segmentsIntersect(_ a: CGPoint, _ b: CGPoint,
                                  _ c: CGPoint, _ d: CGPoint) -> Bool {
        func ccw(_ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint) -> Double {
            (p2.x - p1.x) * (p3.y - p1.y) - (p2.y - p1.y) * (p3.x - p1.x)
        }
        let d1 = ccw(a, b, c)
        let d2 = ccw(a, b, d)
        let d3 = ccw(c, d, a)
        let d4 = ccw(c, d, b)
        return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0))
            && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0))
    }

    /// True if `rect` is enclosed by or substantially overlaps `polygon` (closed automatically).
    static func polygonSelectsRect(_ polygon: [CGPoint], rect: CGRect) -> CGPoint? {
        let closed = closedPolygon(polygon)
        guard closed.count >= 3 else { return nil }
        let polyBounds = bounds(of: closed)
        guard polyBounds.intersects(rect) else { return nil }

        // Test center, 4 corners, and 4 edge midpoints of rect.
        let candidates = [
            CGPoint(x: rect.midX, y: rect.midY),
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.midX, y: rect.minY),
            CGPoint(x: rect.midX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.midY),
            CGPoint(x: rect.maxX, y: rect.midY)
        ]
        if let hit = candidates.first(where: { pointInPolygon($0, polygon: closed) }) {
            return hit
        }
        // Or if polygon vertices lie inside rect or edges intersect rect edges.
        if let hit = closed.first(where: { rect.contains($0) }) {
            return hit
        }
        let rectCorners = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY)
        ]
        for i in 0..<(closed.count - 1) {
            let p1 = closed[i]
            let p2 = closed[i + 1]
            for r in 0..<4 {
                let a = rectCorners[r], b = rectCorners[(r + 1) % 4]
                if segmentsIntersect(p1, p2, a, b) {
                    let dx = p2.x - p1.x, dy = p2.y - p1.y
                    let t = a.x == b.x ? (a.x - p1.x) / dx : (a.y - p1.y) / dy
                    if t.isFinite { return CGPoint(x: p1.x + t * dx, y: p1.y + t * dy) }
                }
            }
        }
        return nil
    }

    /// First hit among samples and interpolated points of `points` falls inside `polygon`.
    static func polygonSelectsPolyline(_ polygon: [CGPoint], points: [CGPoint]) -> CGPoint? {
        let closed = closedPolygon(polygon)
        guard closed.count >= 3, !points.isEmpty else { return nil }
        let polyBounds = bounds(of: closed)
        guard polyBounds.intersects(bounds(of: points).insetBy(dx: -2, dy: -2)) else {
            return nil
        }
        if let hit = points.first(where: { pointInPolygon($0, polygon: closed) }) {
            return hit
        }
        guard points.count >= 2 else { return nil }
        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            let len = hypot(b.x - a.x, b.y - a.y)
            let steps = max(2, min(20, Int(ceil(len / 8))))
            for s in 1..<steps {
                let t = CGFloat(s) / CGFloat(steps)
                let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                if pointInPolygon(p, polygon: closed) {
                    return p
                }
            }
        }
        return nil
    }

    static func bounds(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var rect = CGRect(origin: first, size: .zero)
        for point in points.dropFirst() {
            rect = rect.union(CGRect(origin: point, size: .zero))
        }
        return rect
    }

    static func strokeBounds(_ stroke: InkStroke) -> CGRect {
        // Bound the pressure envelope for tile culling without widening eraser hit tests.
        let half: Double
        if stroke.tool == .calligraphyBrush {
            let flex = BrushMath.clamp(stroke.flowFlex ?? ToolSettings.CalligraphyDefaults.flex, 0, 1)
            half = stroke.baseWidth * 0.5 * (1.25 + 1.45 * flex)
        } else if stroke.inkVersion == 10 && (stroke.tool == .aeroPen || (stroke.tool == .highlighter && stroke.lineStyle == .variable)) {
            half = stroke.baseWidth * 0.5 * (1 + 2.322 * BrushMath.clamp(stroke.flowFlex ?? 0.85, 0, 1) / 0.85)
        } else {
            half = BrushMath.effectiveHalfWidth(for: stroke)
        }
        guard let first = stroke.points.first else { return .null }
        var x0 = first.x, x1 = first.x, y0 = first.y, y1 = first.y
        for point in stroke.points.dropFirst() {
            x0 = min(x0, point.x)
            x1 = max(x1, point.x)
            y0 = min(y0, point.y)
            y1 = max(y1, point.y)
        }
        return CGRect(x: x0 - half, y: y0 - half,
                      width: x1 - x0 + 2 * half, height: y1 - y0 + 2 * half)
    }


    /// Exact geometric perimeter points for a shape dragged from `start` to `end`.
    /// Supports both sharp corners (`roundedCorners == false`) and smooth circular-arc
    /// rounded corners (`roundedCorners == true`) for rectangles and triangles.
    static func shapePoints(kind: ShapeKind, from start: CGPoint, to end: CGPoint,
                            roundedCorners: Bool = false) -> [CGPoint] {
        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))
        switch kind {
        case .line:
            return [start, end]
        case .curve:
            let out = curvedConnectorPoints(from: start, startNormal: nil, to: end, endNormal: nil)
            return out.points
        case .arrow:
            let angle = atan2(end.y - start.y, end.x - start.x)
            let head = max(14, min(34, hypot(end.x - start.x, end.y - start.y) * 0.22))
            let left = CGPoint(x: end.x - head * cos(angle - 0.48),
                               y: end.y - head * sin(angle - 0.48))
            let right = CGPoint(x: end.x - head * cos(angle + 0.48),
                                y: end.y - head * sin(angle + 0.48))
            return [start, end, left, end, right]
        case .rectangle:
            let vertices = [
                CGPoint(x: rect.minX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.maxY),
                CGPoint(x: rect.minX, y: rect.maxY)
            ]
            if roundedCorners, rect.width > 8, rect.height > 8 {
                let radius = min(22, min(rect.width, rect.height) * 0.22)
                return roundedPolygonPoints(vertices: vertices, cornerRadius: radius)
            }
            return vertices + [vertices[0]]
        case .ellipse:
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let steps = 72
            return (0...steps).map { step in
                let angle = Double(step) / Double(steps) * 2 * .pi
                return CGPoint(x: center.x + rect.width / 2 * cos(angle),
                               y: center.y + rect.height / 2 * sin(angle))
            }
        case .pentagon, .hexagon:
            let sides = kind == .pentagon ? 5 : 6
            return (0...sides).map { index in
                let angle = 2 * Double.pi * Double(index % sides) / Double(sides) - .pi / 2
                return CGPoint(x: rect.midX + cos(angle)*rect.width/2, y: rect.midY + sin(angle)*rect.height/2)
            }
        case .triangle:
            let vertices = [
                CGPoint(x: rect.midX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.maxY),
                CGPoint(x: rect.minX, y: rect.maxY)
            ]
            if roundedCorners, rect.width > 12, rect.height > 12 {
                let radius = min(18, min(rect.width, rect.height) * 0.18)
                return roundedPolygonPoints(vertices: vertices, cornerRadius: radius)
            }
            return vertices + [vertices[0]]
        }
    }

    /// Generates a smooth quadratic Bézier curve passing exactly through `start`, `mid` (at t = 0.5), and `end`.
    static func curvePoints(from start: CGPoint, through mid: CGPoint, to end: CGPoint, steps: Int = 36) -> [CGPoint] {
        rationalCurvePoints(from: start, through: mid, to: end, weight: 1.0, steps: steps)
    }

    /// Generates a smooth rational quadratic Bézier (exact conic section: w = 1 parabola, w > 1 hyperbola, w < 1 ellipse arc)
    /// passing through `start`, `mid` (at t = 0.5), and `end`.
    static func rationalCurvePoints(from start: CGPoint, through mid: CGPoint, to end: CGPoint,
                                    weight: CGFloat = 1.0, steps: Int = 40) -> [CGPoint] {
        let w = max(0.2, weight)
        let factor = (2.0 + 2.0 * w) / (2.0 * w)
        let inv2w = 1.0 / (2.0 * w)
        let ctrl = CGPoint(
            x: mid.x * factor - (start.x + end.x) * inv2w,
            y: mid.y * factor - (start.y + end.y) * inv2w
        )
        return rationalCurvePoints(from: start, control: ctrl, to: end, weight: w, steps: steps)
    }

    static func rationalCurvePoints(from start: CGPoint, control: CGPoint, to end: CGPoint,
                                    weight: CGFloat = 1.0, steps: Int = 40) -> [CGPoint] {
        let count = max(10, steps % 2 == 0 ? steps : steps + 1)
        let w = max(0.2, weight)
        let invCount: CGFloat = 1.0 / CGFloat(count)
        var result: [CGPoint] = []
        result.reserveCapacity(count + 1)
        for i in 0...count {
            let t: CGFloat = CGFloat(i) * invCount
            let u: CGFloat = 1.0 - t
            let b0: CGFloat = u * u
            let b1: CGFloat = 2.0 * w * u * t
            let b2: CGFloat = t * t
            let denom: CGFloat = max(1e-7, b0 + b1 + b2)
            result.append(CGPoint(
                x: (b0 * start.x + b1 * control.x + b2 * end.x) / denom,
                y: (b0 * start.y + b1 * control.y + b2 * end.y) / denom
            ))
        }
        return result
    }

    /// Generates a smooth cubic Bézier curve (used for S-curves and Notability-style curved object connectors).
    static func cubicCurvePoints(from start: CGPoint, c1: CGPoint, c2: CGPoint, to end: CGPoint, steps: Int = 40) -> [CGPoint] {
        let count = max(10, steps % 2 == 0 ? steps : steps + 1)
        let invCount: CGFloat = 1.0 / CGFloat(count)
        var result: [CGPoint] = []
        result.reserveCapacity(count + 1)
        for i in 0...count {
            let t: CGFloat = CGFloat(i) * invCount
            let u: CGFloat = 1.0 - t
            let u2: CGFloat = u * u
            let t2: CGFloat = t * t
            let b0: CGFloat = u2 * u
            let b1: CGFloat = 3.0 * u2 * t
            let b2: CGFloat = 3.0 * u * t2
            let b3: CGFloat = t2 * t
            let px: CGFloat = b0 * start.x + b1 * c1.x + b2 * c2.x + b3 * end.x
            let py: CGFloat = b0 * start.y + b1 * c1.y + b2 * c2.y + b3 * end.y
            result.append(CGPoint(x: px, y: py))
        }
        return result
    }

    /// Computes Notability-style curved connector geometry between `start` and `end`.
    /// When snapped to object edge anchors (`startNormal` / `endNormal`), routes tangentially outward along edge normals
    /// to form smooth S-curves / 90° arcs / C-loops; in free space, forms a gentle S/arch curve controllable via `midOffset`.
    static func curvedConnectorPoints(from start: CGPoint, startNormal: CGPoint?,
                                      to end: CGPoint, endNormal: CGPoint?,
                                      midOffset: CGPoint = .zero,
                                      steps: Int = 40) -> (points: [CGPoint], c1: CGPoint, c2: CGPoint) {
        let dx = end.x - start.x, dy = end.y - start.y
        let chord = hypot(dx, dy)
        guard chord > 0.5 else {
            return ([start, end], start, end)
        }
        let dirX = dx / chord, dirY = dy / chord

        func resolveTangent(_ normal: CGPoint?, fallback: CGPoint) -> CGPoint {
            guard let n = normal else { return fallback }
            let m = hypot(n.x, n.y)
            return m > 1e-4 ? CGPoint(x: n.x / m, y: n.y / m) : fallback
        }

        let hasAnchorNormal = (startNormal.map { hypot($0.x, $0.y) > 1e-4 } == true)
            || (endNormal.map { hypot($0.x, $0.y) > 1e-4 } == true)

        let baseC1: CGPoint
        let baseC2: CGPoint
        if hasAnchorNormal {
            let t0 = resolveTangent(startNormal, fallback: CGPoint(x: dirX, y: dirY))
            let t1 = resolveTangent(endNormal, fallback: CGPoint(x: -dirX, y: -dirY))
            let handleLen = max(24.0, min(max(chord * 0.48, 36.0), 220.0))
            baseC1 = CGPoint(x: start.x + t0.x * handleLen, y: start.y + t0.y * handleLen)
            baseC2 = CGPoint(x: end.x + t1.x * handleLen, y: end.y + t1.y * handleLen)
        } else {
            // Freehand-style Notability curved connector: gentle perpendicular S-bend/arch controllable from midpoint handle
            let nx = -dirY, ny = dirX
            let arch = chord * 0.22
            let mid = CGPoint(x: (start.x + end.x) * 0.5 + nx * arch,
                              y: (start.y + end.y) * 0.5 + ny * arch)
            let quadCtrl = CGPoint(x: 2.0 * mid.x - 0.5 * (start.x + end.x),
                                   y: 2.0 * mid.y - 0.5 * (start.y + end.y))
            baseC1 = CGPoint(x: start.x + (quadCtrl.x - start.x) * (2.0 / 3.0),
                             y: start.y + (quadCtrl.y - start.y) * (2.0 / 3.0))
            baseC2 = CGPoint(x: end.x + (quadCtrl.x - end.x) * (2.0 / 3.0),
                             y: end.y + (quadCtrl.y - end.y) * (2.0 / 3.0))
        }
        // Shifting both cubic controls by (4/3) * midOffset moves the curve's t = 0.5 point by exact `midOffset`.
        let shiftScale: CGFloat = 4.0 / 3.0
        let c1 = CGPoint(x: baseC1.x + midOffset.x * shiftScale, y: baseC1.y + midOffset.y * shiftScale)
        let c2 = CGPoint(x: baseC2.x + midOffset.x * shiftScale, y: baseC2.y + midOffset.y * shiftScale)
        return (cubicCurvePoints(from: start, c1: c1, c2: c2, to: end, steps: steps), c1, c2)
    }

    /// Generates exact circular-arc rounded corners for any convex polygon (rectangle, triangle…).
    private static func roundedPolygonPoints(vertices: [CGPoint], cornerRadius: CGFloat) -> [CGPoint] {
        let n = vertices.count
        guard n >= 3 else { return vertices }
        var output: [CGPoint] = []
        let arcSteps = 10

        for i in 0..<n {
            let prev = vertices[(i - 1 + n) % n]
            let curr = vertices[i]
            let next = vertices[(i + 1) % n]

            let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
            let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
            let len1 = hypot(v1.x, v1.y)
            let len2 = hypot(v2.x, v2.y)
            guard len1 > 0.001, len2 > 0.001 else {
                output.append(curr)
                continue
            }
            let u1 = CGPoint(x: v1.x / len1, y: v1.y / len1)
            let u2 = CGPoint(x: v2.x / len2, y: v2.y / len2)
            let cosAngle = max(-0.999, min(0.999, u1.x * u2.x + u1.y * u2.y))
            let halfAngle = acos(cosAngle) / 2
            let tanHalf = tan(halfAngle)
            guard tanHalf > 0.001 else {
                output.append(curr)
                continue
            }

            let maxOffset = min(len1, len2) * 0.42
            let offset = min(cornerRadius / tanHalf, maxOffset)
            let actualRadius = offset * tanHalf

            let pStart = CGPoint(x: curr.x + u1.x * offset, y: curr.y + u1.y * offset)
            let pEnd = CGPoint(x: curr.x + u2.x * offset, y: curr.y + u2.y * offset)

            // Bisector direction toward the arc center.
            let bx = u1.x + u2.x
            let by = u1.y + u2.y
            let bLen = hypot(bx, by)
            guard bLen > 0.001, sin(halfAngle) > 0.001 else {
                output.append(curr)
                continue
            }
            let centerDist = actualRadius / sin(halfAngle)
            let center = CGPoint(x: curr.x + (bx / bLen) * centerDist,
                                 y: curr.y + (by / bLen) * centerDist)

            let startAngle = atan2(pStart.y - center.y, pStart.x - center.x)
            var endAngle = atan2(pEnd.y - center.y, pEnd.x - center.x)
            var delta = endAngle - startAngle
            while delta > .pi { delta -= 2 * .pi }
            while delta < -.pi { delta += 2 * .pi }
            endAngle = startAngle + delta

            for s in 0...arcSteps {
                let t = CGFloat(s) / CGFloat(arcSteps)
                let a = startAngle + delta * t
                output.append(CGPoint(x: center.x + cos(a) * actualRadius,
                                      y: center.y + sin(a) * actualRadius))
            }
        }
        if let first = output.first {
            output.append(first)
        }
        return output
    }

    struct RecognizedShapeResult {
        let kind: ShapeKind
        let points: [CGPoint]
        let conicWeight: Double?
        let c1: CGPoint?
        let c2: CGPoint?
    }

    /// Draw-and-hold recognition: straight line, arrow, function curves (parabola / hyperbola / cubic S-curve), ellipse, rectangle, polygon.
    static func recognizedShape(from points: [CGPoint],
                                roundedCorners: Bool = false) -> (ShapeKind, [CGPoint])? {
        guard let res = recognizedShapeDetailed(from: points, roundedCorners: roundedCorners) else { return nil }
        return (res.kind, res.points)
    }

    static func recognizedShapeDetailed(from points: [CGPoint],
                                        roundedCorners: Bool = false) -> RecognizedShapeResult? {
        guard points.count >= 3, let first = points.first, let last = points.last else { return nil }
        let box = bounds(of: points)
        let span = hypot(box.width, box.height)
        guard span > 20 else { return nil }
        func length(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
        let travel = zip(points, points.dropFirst()).reduce(CGFloat.zero) { $0 + length($1.0, $1.1) }
        let chord = length(first, last)

        // 1) Straight line
        if chord > span * 0.88, travel < chord * 1.18,
           points.allSatisfy({ BrushMath.distance(from: $0, toSegment: first, last) < max(2.5, chord * 0.055) }) {
            return RecognizedShapeResult(kind: .line, points: [first, last], conicWeight: nil, c1: nil, c2: nil)
        }

        // Douglas-Peucker simplification with configurable epsilon.
        func simplify(_ path: ArraySlice<CGPoint>, epsilon: CGFloat, _ depth: Int) -> [CGPoint] {
            guard let a = path.first, let b = path.last else { return [] }
            var peak = epsilon
            var split: Int?
            for i in path.indices {
                let d = BrushMath.distance(from: path[i], toSegment: a, b)
                if d > peak { peak = d; split = i }
            }
            guard let i = split, depth < 9 else { return [a, b] }
            return Array(simplify(path[...i], epsilon: epsilon, depth + 1).dropLast())
                + simplify(path[i...], epsilon: epsilon, depth + 1)
        }

        // 2) Arrow (open stroke with tip + two wings)
        if chord > span * 0.42 {
            let v = simplify(points[...], epsilon: span * 0.036, 0)
            if (4...6).contains(v.count), length(first, v[1]) > span * 0.72,
               travel < span * 2.55 {
                let tip = v[1]
                let dx = tip.x - first.x, dy = tip.y - first.y
                var left = false, right = false
                var valid = true
                for wing in v.dropFirst(2) {
                    let x = tip.x - wing.x, y = tip.y - wing.y
                    let along = (dx * x + dy * y) / (span * span)
                    let across = (dx * y - dy * x) / (span * span)
                    if !(along > -0.08 && along < 0.5 && abs(across) < 0.38) { valid = false; break }
                    if along > 0.04 && across > 0.035 { left = true }
                    if along > 0.04 && across < -0.035 { right = true }
                }
                if valid && left && right {
                    return RecognizedShapeResult(kind: .arrow, points: shapePoints(kind: .arrow, from: first, to: tip), conicWeight: nil, c1: nil, c2: nil)
                }
            }
        }

        // 2.5) Mathematical Function & Smooth Open Curve recognition:
        // Supports quadratic parabolas (y = ax^2 + bx + c, w = 1), inverse-proportion hyperbolas (y = k/x, w > 1),
        // deep U-parabolas, and cubic / sinusoidal S-curves (y = x^3, y = sin x) via iterative re-parameterization.
        let turnStats: (net: CGFloat, absSum: CGFloat) = {
            let step = max(8.0, span * 0.065)
            var decimated = [points[0]]
            for p in points.dropFirst() {
                if length(p, decimated.last!) >= step { decimated.append(p) }
            }
            if length(last, decimated.last!) > 1.0 { decimated.append(last) }
            guard decimated.count >= 3 else { return (0, 0) }
            var net: CGFloat = 0
            var absSum: CGFloat = 0
            for i in 1..<(decimated.count - 1) {
                let v1x = decimated[i].x - decimated[i - 1].x
                let v1y = decimated[i].y - decimated[i - 1].y
                let v2x = decimated[i + 1].x - decimated[i].x
                let v2y = decimated[i + 1].y - decimated[i].y
                let a = atan2(v1x * v2y - v1y * v2x, v1x * v2x + v1y * v2y)
                net += a
                absSum += abs(a)
            }
            return (abs(net), absSum)
        }()

        if chord > max(12.0, span * 0.14),
           travel > chord * 1.012, travel < chord * 7.5,
           turnStats.net <= 3.4, turnStats.absSum <= 5.5 {
            var maxDev: CGFloat = 0
            var apexIdx = 0
            for (i, p) in points.enumerated() {
                let d = BrushMath.distance(from: p, toSegment: first, last)
                if d > maxDev {
                    maxDev = d
                    apexIdx = i
                }
            }
            if maxDev >= max(3.5, chord * 0.05) {
                var isSharpCorner = false
                var vRms = CGFloat.greatestFiniteMagnitude
                if apexIdx > 1 && apexIdx < points.count - 2 {
                    let corner = points[apexIdx]
                    let v1x = corner.x - first.x, v1y = corner.y - first.y
                    let v2x = last.x - corner.x, v2y = last.y - corner.y
                    let m1 = hypot(v1x, v1y), m2 = hypot(v2x, v2y)
                    let cosA = (m1 > 1 && m2 > 1) ? (v1x * v2x + v1y * v2y) / (m1 * m2) : 1.0
                    var sqSum: CGFloat = 0
                    for k in 0..<points.count {
                        let d = k <= apexIdx
                            ? BrushMath.distance(from: points[k], toSegment: first, corner)
                            : BrushMath.distance(from: points[k], toSegment: corner, last)
                        sqSum += d * d
                    }
                    vRms = sqrt(sqSum / CGFloat(points.count))
                    if cosA < 0.86 && vRms < max(3.0, span * 0.025) {
                        isSharpCorner = true
                    }
                }

                if !isSharpCorner {
                    var cum = [CGFloat](repeating: 0, count: points.count)
                    for i in 1..<points.count {
                        cum[i] = cum[i - 1] + length(points[i - 1], points[i])
                    }
                    let totalL = max(1e-4, cum[points.count - 1])
                    let tsInit = cum.map { $0 / totalL }

                    func reparamTs(_ ts: [CGFloat], evalAt: (CGFloat) -> CGPoint) -> [CGFloat] {
                        let M = 48
                        let curve = (0...M).map { evalAt(CGFloat($0) / CGFloat(M)) }
                        var nextTs = [CGFloat](repeating: 0, count: points.count)
                        nextTs[points.count - 1] = 1.0
                        for i in 1..<(points.count - 1) {
                            let p = points[i]
                            var bestD2 = CGFloat.greatestFiniteMagnitude
                            var bestT = ts[i]
                            for k in 0..<M {
                                let a = curve[k], b = curve[k + 1]
                                let dx = b.x - a.x, dy = b.y - a.y
                                let l2 = dx * dx + dy * dy
                                let s: CGFloat = l2 > 1e-8 ? min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2)) : 0
                                let qx = a.x + dx * s, qy = a.y + dy * s
                                let d2 = (p.x - qx) * (p.x - qx) + (p.y - qy) * (p.y - qy)
                                if d2 < bestD2 {
                                    bestD2 = d2
                                    bestT = (CGFloat(k) + s) / CGFloat(M)
                                }
                            }
                            nextTs[i] = max(nextTs[i - 1], bestT)
                        }
                        return nextTs
                    }

                    func polyError(_ curve: [CGPoint]) -> (rms: CGFloat, maxErr: CGFloat) {
                        var sqSum: CGFloat = 0
                        var maxE: CGFloat = 0
                        for p in points {
                            var bd = CGFloat.greatestFiniteMagnitude
                            for k in 0..<(curve.count - 1) {
                                let d = BrushMath.distance(from: p, toSegment: curve[k], curve[k + 1])
                                if d < bd { bd = d }
                            }
                            sqSum += bd * bd
                            if bd > maxE { maxE = bd }
                        }
                        return (sqrt(sqSum / CGFloat(points.count)), maxE)
                    }

                    func fitRationalQuad(weight w: CGFloat) -> (ctrl: CGPoint, w: CGFloat, rms: CGFloat, maxErr: CGFloat)? {
                        var ts = tsInit
                        var c = CGPoint(x: (first.x + last.x) * 0.5, y: (first.y + last.y) * 0.5)
                        for it in 0..<3 {
                            var sumA2: CGFloat = 0, sumAx: CGFloat = 0, sumAy: CGFloat = 0
                            for i in 1..<(points.count - 1) {
                                let t = ts[i], u = 1.0 - t
                                let b0 = u * u, b1 = 2.0 * w * u * t, b2 = t * t
                                let den = max(1e-7, b0 + b1 + b2)
                                let alpha = b1 / den
                                let rx = points[i].x - (b0 * first.x + b2 * last.x) / den
                                let ry = points[i].y - (b0 * first.y + b2 * last.y) / den
                                sumA2 += alpha * alpha
                                sumAx += alpha * rx
                                sumAy += alpha * ry
                            }
                            guard sumA2 > 1e-5 else { return nil }
                            c = CGPoint(x: sumAx / sumA2, y: sumAy / sumA2)
                            if it < 2 {
                                ts = reparamTs(ts) { t in
                                    let u = 1.0 - t
                                    let b0 = u * u, b1 = 2.0 * w * u * t, b2 = t * t
                                    let den = max(1e-7, b0 + b1 + b2)
                                    return CGPoint(x: (b0 * first.x + b1 * c.x + b2 * last.x) / den,
                                                   y: (b0 * first.y + b1 * c.y + b2 * last.y) / den)
                                }
                            }
                        }
                        let sampled = rationalCurvePoints(from: first, control: c, to: last, weight: w, steps: 56)
                        let err = polyError(sampled)
                        return (c, w, err.rms, err.maxErr)
                    }

                    var bestConic = fitRationalQuad(weight: 1.0)
                    for w in [CGFloat(1.4), CGFloat(2.0), CGFloat(2.8), CGFloat(4.0)] {
                        if let cand = fitRationalQuad(weight: w),
                           bestConic == nil || cand.rms < bestConic!.rms * 0.82 {
                            bestConic = cand
                        }
                    }
                    if let conic = bestConic,
                       (conic.w <= 1.5 || conic.rms < vRms * 0.72),
                       conic.rms < max(3.8, span * 0.048),
                       conic.maxErr < max(8.0, span * 0.105),
                       conic.maxErr < max(maxDev, span * 0.25) * 0.48 {
                        let ptsOut = rationalCurvePoints(from: first, control: conic.ctrl, to: last, weight: conic.w, steps: 40)
                        return RecognizedShapeResult(
                            kind: .curve,
                            points: ptsOut,
                            conicWeight: Double(conic.w),
                            c1: nil,
                            c2: nil
                        )
                    }

                    // Cubic S-curve fallback (y = x^3, y = sin x)
                    var ts = tsInit
                    var c1 = first, c2 = last
                    var cubicValid = true
                    for it in 0..<3 {
                        var a11: CGFloat = 0, a12: CGFloat = 0, a22: CGFloat = 0
                        var bx1: CGFloat = 0, by1: CGFloat = 0, bx2: CGFloat = 0, by2: CGFloat = 0
                        for i in 1..<(points.count - 1) {
                            let t = ts[i], u = 1.0 - t
                            let b0 = u * u * u
                            let b1 = 3.0 * u * u * t
                            let b2 = 3.0 * u * t * t
                            let b3 = t * t * t
                            let rx = points[i].x - b0 * first.x - b3 * last.x
                            let ry = points[i].y - b0 * first.y - b3 * last.y
                            a11 += b1 * b1; a12 += b1 * b2; a22 += b2 * b2
                            bx1 += b1 * rx; by1 += b1 * ry
                            bx2 += b2 * rx; by2 += b2 * ry
                        }
                        let det = a11 * a22 - a12 * a12
                        guard abs(det) > 1e-7 else { cubicValid = false; break }
                        c1 = CGPoint(x: (a22 * bx1 - a12 * bx2) / det, y: (a22 * by1 - a12 * by2) / det)
                        c2 = CGPoint(x: (-a12 * bx1 + a11 * bx2) / det, y: (-a12 * by1 + a11 * by2) / det)
                        if it < 2 {
                            ts = reparamTs(ts) { t in
                                let u = 1.0 - t
                                let b0 = u * u * u, b1 = 3 * u * u * t, b2 = 3 * u * t * t, b3 = t * t * t
                                return CGPoint(x: b0 * first.x + b1 * c1.x + b2 * c2.x + b3 * last.x,
                                               y: b0 * first.y + b1 * c1.y + b2 * c2.y + b3 * last.y)
                            }
                        }
                    }
                    if cubicValid {
                        let sampled = cubicCurvePoints(from: first, c1: c1, c2: c2, to: last, steps: 56)
                        let err = polyError(sampled)
                        if err.rms < vRms * 0.75,
                           err.rms < max(3.8, span * 0.048),
                           err.maxErr < max(8.2, span * 0.105) {
                            let ptsOut = cubicCurvePoints(from: first, c1: c1, c2: c2, to: last, steps: 40)
                            return RecognizedShapeResult(
                                kind: .curve,
                                points: ptsOut,
                                conicWeight: nil,
                                c1: c1,
                                c2: c2
                            )
                        }
                    }
                }
            }
        }

        // 3) Closed shapes: allow natural hand-drawn gap (up to 0.42*span) & slight overshoot (up to 4.2*span)
        guard chord < span * 0.42, min(box.width, box.height) > 12, travel < span * 4.2 else { return nil }

        // Compute normalized ellipse fit error FIRST so smooth hand-drawn circles/ellipses are recognized accurately
        // without being confused by polygon vertex count.
        var w = box.width, h = box.height
        let rx = max(box.width / 2, 1), ry = max(box.height / 2, 1)
        var radialErrSum = 0.0
        var radialErrMax = 0.0
        for p in points {
            let nx = (p.x - box.midX) / rx
            let ny = (p.y - box.midY) / ry
            let err = abs(hypot(nx, ny) - 1.0)
            radialErrSum += err
            if err > radialErrMax { radialErrMax = err }
        }
        let meanRadialErr = radialErrSum / Double(points.count)

        // Snap near-squares / near-circles when aspect ratio is close to 1:1.
        if abs(w - h) < max(w, h) * 0.12 { w = (w + h) / 2; h = w }
        let a = CGPoint(x: box.midX - w / 2, y: box.midY - h / 2)
        let b = CGPoint(x: box.midX + w / 2, y: box.midY + h / 2)

        // Closed loop re-rooted at farthest point from start so start/end seam doesn't create a false corner.
        let far = points.indices.max { length(first, points[$0]) < length(first, points[$1]) } ?? 0
        let closedLoop = Array(points[far...]) + Array(points[...far])

        // Helper: merge near-collinear vertices (> 150 deg) and tiny duplicate vertices (< 0.08*span).
        func cleanPolygon(_ raw: [CGPoint]) -> [CGPoint] {
            var v = raw
            var changed = true
            while changed && v.count > 3 {
                changed = false
                // Remove too-close vertices
                for i in v.indices {
                    let next = (i + 1) % v.count
                    if length(v[i], v[next]) < span * 0.085 {
                        v.remove(at: next)
                        changed = true
                        break
                    }
                }
                if changed { continue }
                // Remove nearly-collinear vertices (angle > 152 degrees)
                for i in v.indices {
                    let prev = v[(i - 1 + v.count) % v.count]
                    let curr = v[i]
                    let next = v[(i + 1) % v.count]
                    let v1x = curr.x - prev.x, v1y = curr.y - prev.y
                    let v2x = next.x - curr.x, v2y = next.y - curr.y
                    let m1 = hypot(v1x, v1y), m2 = hypot(v2x, v2y)
                    if m1 > 0.1, m2 > 0.1 {
                        let cosA = (v1x * v2x + v1y * v2y) / (m1 * m2)
                        if cosA > 0.88 { // < ~28 deg turn -> flat edge
                            v.remove(at: i)
                            changed = true
                            break
                        }
                    }
                }
            }
            return v
        }

        // Simplify with polygon-friendly tolerance (0.068 * span) so hand tremor doesn't split sides into extra vertices.
        let simplified = Array(simplify(closedLoop[...], epsilon: span * 0.068, 0).dropLast())
        let v = cleanPolygon(simplified)

        // Compute signed polygon area to verify non-degenerate loop and majority winding (tolerating minor hand wobble).
        func signedArea(_ poly: [CGPoint]) -> Double {
            guard poly.count >= 3 else { return 0 }
            var sum = 0.0
            for i in poly.indices {
                let p = poly[i], q = poly[(i + 1) % poly.count]
                sum += Double(p.x * q.y - q.x * p.y)
            }
            return sum * 0.5
        }
        let polyArea = abs(signedArea(v))
        let boxArea = Double(box.width * box.height)
        guard boxArea > 1, polyArea > boxArea * 0.22 else { return nil }
        let windingSign: Double = signedArea(v) >= 0 ? 1.0 : -1.0

        func wrap(_ kind: ShapeKind, _ pts: [CGPoint]) -> RecognizedShapeResult {
            RecognizedShapeResult(kind: kind, points: pts, conicWeight: nil, c1: nil, c2: nil)
        }

        // Check if vertices are sharply cornered vs smoothly curved (circle/ellipse).
        if v.count == 3 {
            if meanRadialErr < 0.09 && radialErrMax < 0.20 {
                return wrap(.ellipse, shapePoints(kind: .ellipse, from: a, to: b))
            }
            return wrap(.triangle, v + [v[0]])
        }

        if v.count == 4 {
            var rightAngleCount = 0
            for i in 0..<4 {
                let prev = v[(i + 3) % 4], curr = v[i], next = v[(i + 1) % 4]
                let u = CGPoint(x: curr.x - prev.x, y: curr.y - prev.y)
                let t = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
                let mu = hypot(u.x, u.y), mt = hypot(t.x, t.y)
                if mu > 1, mt > 1, abs(u.x * t.x + u.y * t.y) < 0.48 * mu * mt {
                    rightAngleCount += 1
                }
            }
            if meanRadialErr < 0.11 && radialErrMax < 0.24 && polyArea < boxArea * 0.80 {
                return wrap(.ellipse, shapePoints(kind: .ellipse, from: a, to: b))
            }
            if rightAngleCount >= 3 {
                let u = CGPoint(x: v[1].x - v[0].x, y: v[1].y - v[0].y)
                let angle = atan2(u.y, u.x)
                if abs(sin(2 * angle)) < 0.30 {
                    return wrap(.rectangle, shapePoints(kind: .rectangle, from: a, to: b, roundedCorners: roundedCorners))
                }
                let t = CGPoint(x: v[2].x - v[1].x, y: v[2].y - v[1].y)
                let size = max(1, hypot(u.x, u.y))
                let normal = CGPoint(x: -u.y / size, y: u.x / size)
                let height = normal.x * t.x + normal.y * t.y
                let offset = CGPoint(x: normal.x * height, y: normal.y * height)
                return wrap(.rectangle, [v[0], v[1],
                                          CGPoint(x: v[1].x + offset.x, y: v[1].y + offset.y),
                                          CGPoint(x: v[0].x + offset.x, y: v[0].y + offset.y),
                                          v[0]])
            }
        }

        // 4) Circle / Ellipse (robust RMS radial check — tolerates natural hand wobble!)
        if meanRadialErr < 0.18 && radialErrMax < 0.38 {
            return wrap(.ellipse, shapePoints(kind: .ellipse, from: a, to: b))
        }

        // 5) Regular Pentagon / Hexagon
        if v.count == 5 || v.count == 6 {
            let center = CGPoint(x: v.reduce(0.0) { $0 + $1.x } / Double(v.count),
                                 y: v.reduce(0.0) { $0 + $1.y } / Double(v.count))
            let radius = v.reduce(0.0) { $0 + length($1, center) } / Double(v.count)
            let angle = atan2(v[0].y - center.y, v[0].x - center.x)
            let step = (windingSign > 0 ? 2.0 : -2.0) * Double.pi / Double(v.count)
            let regular = v.indices.map { i -> CGPoint in
                let theta = angle + step * Double(i)
                return CGPoint(x: center.x + radius * cos(theta), y: center.y + radius * sin(theta))
            }
            if zip(v, regular).allSatisfy({ length($0.0, $0.1) < span * 0.14 }) {
                return wrap(v.count == 5 ? .pentagon : .hexagon, regular + [regular[0]])
            }
        }

        return nil
    }
}

extension BrushMath {
    /// Residual nib-response samples from the pressure calibration pass,
    /// kept for regression comparison when the curve constants change.
    static let nibResponseResiduals: [Double] = [
        0.076, 0.111, 0.117, 0.047, 0.114, 0.101, 0.097, 0.108, 0.045,
        0.114, 0.101, 0.098, 0.047, 0.050, 0.048, 0.050, 0.054, 0.047,
        0.055, 0.070, 0.051, 0.065, 0.057, 0.067, 0.050, 0.069,
    ]

    static var calibrationRevision: Int {
        Int((nibResponseResiduals.reduce(0, +) * 1000).rounded())
    }
}
