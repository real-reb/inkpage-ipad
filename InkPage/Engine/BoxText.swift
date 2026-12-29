import UIKit
import AVFoundation
import NaturalLanguage

// MARK: - Original InkPage Geometric Editorial Icons (Text Box & Formatting Bars)

enum InkBoxIcons {
    enum Glyph {
        // Floating Text Box Action Bar (bespoke InkPage geometric design)
        case boxStyle
        case duplicate
        case cut
        case copy
        case lock
        case unlock
        case layerUp
        case layerDown
        case delete
        case more

        // Keyboard Formatting Bar (matching geometric editorial design)
        case minus
        case plus
        case bold
        case italic
        case underline
        case strikethrough
        case textHighlight
        case link
        case checklist
        case bulletList
        case numberedList
        case outdent
        case indent
        case alignLeft
        case alignCenter
        case alignRight
        case lineSpacing
        case speak
        case dismissKeyboard
        case dragGrip
    }

    static func icon(_ glyph: Glyph, size: CGFloat = 17, weight: CGFloat = 1.2) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        let img = renderer.image { ctx in
            let cg = ctx.cgContext
            cg.setStrokeColor(UIColor.black.cgColor)
            cg.setFillColor(UIColor.black.cgColor)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.setLineWidth(weight)
            // Normalize drawing space to 24x24 virtual artboard for razor-sharp geometry.
            let s = size / 24.0
            cg.scaleBy(x: s, y: s)
            cg.setLineWidth(weight / s)

            switch glyph {
            case .boxStyle:
                // Architectural frame card with diagonal corner notch & crisp interior rules
                let card = UIBezierPath()
                card.move(to: CGPoint(x: 4, y: 6.5))
                card.addArc(withCenter: CGPoint(x: 6.5, y: 6.5), radius: 2.5, startAngle: .pi, endAngle: -.pi/2, clockwise: true)
                card.addLine(to: CGPoint(x: 17.5, y: 4))
                card.addArc(withCenter: CGPoint(x: 17.5, y: 6.5), radius: 2.5, startAngle: -.pi/2, endAngle: 0, clockwise: true)
                card.addLine(to: CGPoint(x: 20, y: 14.5))
                card.addLine(to: CGPoint(x: 14.5, y: 20))
                card.addLine(to: CGPoint(x: 6.5, y: 20))
                card.addArc(withCenter: CGPoint(x: 6.5, y: 17.5), radius: 2.5, startAngle: .pi/2, endAngle: .pi, clockwise: true)
                card.close()
                card.lineWidth = weight / s
                card.stroke()
                // Corner fold triangle
                let fold = UIBezierPath()
                fold.move(to: CGPoint(x: 14.5, y: 20))
                fold.addLine(to: CGPoint(x: 14.5, y: 15.2))
                fold.addLine(to: CGPoint(x: 20, y: 14.5))
                fold.lineWidth = (weight * 0.85) / s
                fold.stroke()
                // Two subtle accent bars inside
                let bars = UIBezierPath()
                bars.move(to: CGPoint(x: 7.5, y: 9.2)); bars.addLine(to: CGPoint(x: 16.2, y: 9.2))
                bars.move(to: CGPoint(x: 7.5, y: 13.0)); bars.addLine(to: CGPoint(x: 12.2, y: 13.0))
                bars.lineWidth = (weight * 0.9) / s
                bars.stroke()

            case .duplicate:
                // Back offset sheet (open top-left L bracket)
                let back = UIBezierPath()
                back.move(to: CGPoint(x: 4.5, y: 14.5))
                back.addLine(to: CGPoint(x: 4.5, y: 6.5))
                back.addQuadCurve(to: CGPoint(x: 6.5, y: 4.5), controlPoint: CGPoint(x: 4.5, y: 4.5))
                back.addLine(to: CGPoint(x: 14.5, y: 4.5))
                back.lineWidth = weight / s
                back.stroke()
                // Front chamfered sheet
                let front = UIBezierPath(roundedRect: CGRect(x: 8.2, y: 8.2, width: 11.6, height: 11.6), cornerRadius: 2.8)
                front.lineWidth = weight / s
                front.stroke()
                // Crisp plus mark inside front card
                let plus = UIBezierPath()
                plus.move(to: CGPoint(x: 14.0, y: 11.2)); plus.addLine(to: CGPoint(x: 14.0, y: 16.8))
                plus.move(to: CGPoint(x: 11.2, y: 14.0)); plus.addLine(to: CGPoint(x: 16.8, y: 14.0))
                plus.lineWidth = weight / s
                plus.stroke()

            case .cut:
                // Editorial craft slice blade cutting cleanly across a dashed separator line
                let dash = UIBezierPath()
                dash.move(to: CGPoint(x: 3.2, y: 17.5)); dash.addLine(to: CGPoint(x: 7.2, y: 17.5))
                dash.move(to: CGPoint(x: 10.4, y: 17.5)); dash.addLine(to: CGPoint(x: 13.8, y: 17.5))
                dash.move(to: CGPoint(x: 17.0, y: 17.5)); dash.addLine(to: CGPoint(x: 20.8, y: 17.5))
                dash.lineWidth = (weight * 0.9) / s
                dash.stroke()
                // Precision blade body (diagonal scalpel nib)
                let blade = UIBezierPath()
                blade.move(to: CGPoint(x: 17.8, y: 4.2))
                blade.addLine(to: CGPoint(x: 20.2, y: 6.6))
                blade.addLine(to: CGPoint(x: 10.6, y: 16.2))
                blade.addLine(to: CGPoint(x: 6.6, y: 17.2))
                blade.addLine(to: CGPoint(x: 7.8, y: 13.4))
                blade.close()
                blade.lineWidth = weight / s
                blade.stroke()
                let collar = UIBezierPath()
                collar.move(to: CGPoint(x: 13.8, y: 8.2)); collar.addLine(to: CGPoint(x: 16.2, y: 10.6))
                collar.lineWidth = (weight * 0.85) / s
                collar.stroke()

            case .copy:
                // Twin overlapping crisp cards with text lines on front card
                let rear = UIBezierPath()
                rear.move(to: CGPoint(x: 7.5, y: 7.5))
                rear.addLine(to: CGPoint(x: 7.5, y: 5.5))
                rear.addQuadCurve(to: CGPoint(x: 9.5, y: 3.8), controlPoint: CGPoint(x: 7.5, y: 3.8))
                rear.addLine(to: CGPoint(x: 18.2, y: 3.8))
                rear.addQuadCurve(to: CGPoint(x: 20.0, y: 5.6), controlPoint: CGPoint(x: 20.0, y: 3.8))
                rear.addLine(to: CGPoint(x: 20.0, y: 15.2))
                rear.addQuadCurve(to: CGPoint(x: 18.2, y: 17.0), controlPoint: CGPoint(x: 20.0, y: 17.0))
                rear.addLine(to: CGPoint(x: 16.5, y: 17.0))
                rear.lineWidth = weight / s
                rear.stroke()
                let front = UIBezierPath(roundedRect: CGRect(x: 4.2, y: 7.6, width: 12.2, height: 12.6), cornerRadius: 2.6)
                front.lineWidth = weight / s
                front.stroke()
                let lines = UIBezierPath()
                lines.move(to: CGPoint(x: 7.4, y: 12.2)); lines.addLine(to: CGPoint(x: 13.2, y: 12.2))
                lines.move(to: CGPoint(x: 7.4, y: 15.6)); lines.addLine(to: CGPoint(x: 11.4, y: 15.6))
                lines.lineWidth = (weight * 0.88) / s
                lines.stroke()

            case .lock:
                // Geometric chamfered shield-clasp lock (locked)
                let shackle = UIBezierPath()
                shackle.move(to: CGPoint(x: 8.2, y: 10.2))
                shackle.addLine(to: CGPoint(x: 8.2, y: 7.4))
                shackle.addArc(withCenter: CGPoint(x: 12.0, y: 7.4), radius: 3.8, startAngle: .pi, endAngle: 0, clockwise: true)
                shackle.addLine(to: CGPoint(x: 15.8, y: 10.2))
                shackle.lineWidth = weight / s
                shackle.stroke()
                let body = UIBezierPath(roundedRect: CGRect(x: 5.5, y: 10.2, width: 13.0, height: 10.0), cornerRadius: 3.2)
                body.lineWidth = weight / s
                body.stroke()
                // Diamond keyhole
                let key = UIBezierPath()
                key.move(to: CGPoint(x: 12.0, y: 13.2))
                key.addLine(to: CGPoint(x: 13.5, y: 14.9))
                key.addLine(to: CGPoint(x: 12.0, y: 16.8))
                key.addLine(to: CGPoint(x: 10.5, y: 14.9))
                key.close()
                key.fill()

            case .unlock:
                // Open architectural shackle
                let shackle = UIBezierPath()
                shackle.move(to: CGPoint(x: 8.2, y: 10.2))
                shackle.addLine(to: CGPoint(x: 8.2, y: 7.2))
                shackle.addArc(withCenter: CGPoint(x: 12.0, y: 7.2), radius: 3.8, startAngle: .pi, endAngle: -.pi * 0.15, clockwise: true)
                shackle.lineWidth = weight / s
                shackle.stroke()
                let body = UIBezierPath(roundedRect: CGRect(x: 5.5, y: 10.2, width: 13.0, height: 10.0), cornerRadius: 3.2)
                body.lineWidth = weight / s
                body.stroke()
                let dot = UIBezierPath(ovalIn: CGRect(x: 10.8, y: 14.0, width: 2.4, height: 2.4))
                dot.fill()

            case .layerUp:
                // Two crisp horizontal plane bars with upward chevron piercing through
                let arrow = UIBezierPath()
                arrow.move(to: CGPoint(x: 12.0, y: 4.4))
                arrow.addLine(to: CGPoint(x: 12.0, y: 15.0))
                arrow.move(to: CGPoint(x: 7.8, y: 8.6))
                arrow.addLine(to: CGPoint(x: 12.0, y: 4.4))
                arrow.addLine(to: CGPoint(x: 16.2, y: 8.6))
                arrow.lineWidth = weight / s
                arrow.stroke()
                let planes = UIBezierPath()
                planes.move(to: CGPoint(x: 5.0, y: 16.2)); planes.addLine(to: CGPoint(x: 19.0, y: 16.2))
                planes.move(to: CGPoint(x: 7.5, y: 19.6)); planes.addLine(to: CGPoint(x: 16.5, y: 19.6))
                planes.lineWidth = weight / s
                planes.stroke()

            case .layerDown:
                // Two crisp top planes with downward chevron pointing to bottom
                let planes = UIBezierPath()
                planes.move(to: CGPoint(x: 7.5, y: 4.4)); planes.addLine(to: CGPoint(x: 16.5, y: 4.4))
                planes.move(to: CGPoint(x: 5.0, y: 7.8)); planes.addLine(to: CGPoint(x: 19.0, y: 7.8))
                planes.lineWidth = weight / s
                planes.stroke()
                let arrow = UIBezierPath()
                arrow.move(to: CGPoint(x: 12.0, y: 9.0))
                arrow.addLine(to: CGPoint(x: 12.0, y: 19.6))
                arrow.move(to: CGPoint(x: 7.8, y: 15.4))
                arrow.addLine(to: CGPoint(x: 12.0, y: 19.6))
                arrow.addLine(to: CGPoint(x: 16.2, y: 15.4))
                arrow.lineWidth = weight / s
                arrow.stroke()

            case .delete:
                // Minimalist capsule bin with slim lid & centered X cross (original silhouette)
                let lid = UIBezierPath()
                lid.move(to: CGPoint(x: 4.5, y: 7.0)); lid.addLine(to: CGPoint(x: 19.5, y: 7.0))
                lid.move(to: CGPoint(x: 9.2, y: 4.4)); lid.addLine(to: CGPoint(x: 14.8, y: 4.4))
                lid.lineWidth = weight / s
                lid.stroke()
                let bin = UIBezierPath()
                bin.move(to: CGPoint(x: 6.4, y: 7.0))
                bin.addLine(to: CGPoint(x: 7.4, y: 18.2))
                bin.addQuadCurve(to: CGPoint(x: 9.6, y: 20.0), controlPoint: CGPoint(x: 7.6, y: 20.0))
                bin.addLine(to: CGPoint(x: 14.4, y: 20.0))
                bin.addQuadCurve(to: CGPoint(x: 16.6, y: 18.2), controlPoint: CGPoint(x: 16.4, y: 20.0))
                bin.addLine(to: CGPoint(x: 17.6, y: 7.0))
                bin.lineWidth = weight / s
                bin.stroke()
                let cross = UIBezierPath()
                cross.move(to: CGPoint(x: 10.0, y: 11.4)); cross.addLine(to: CGPoint(x: 14.0, y: 15.4))
                cross.move(to: CGPoint(x: 14.0, y: 11.4)); cross.addLine(to: CGPoint(x: 10.0, y: 15.4))
                cross.lineWidth = (weight * 0.9) / s
                cross.stroke()

            case .more:
                // Rounded squircle frame with three horizontal diamond dots
                let frame = UIBezierPath(roundedRect: CGRect(x: 3.5, y: 6.0, width: 17.0, height: 12.0), cornerRadius: 5.5)
                frame.lineWidth = weight / s
                frame.stroke()
                for cx in [8.0, 12.0, 16.0] as [CGFloat] {
                    let d = UIBezierPath()
                    d.move(to: CGPoint(x: cx, y: 10.6))
                    d.addLine(to: CGPoint(x: cx + 1.35, y: 12.0))
                    d.addLine(to: CGPoint(x: cx, y: 13.4))
                    d.addLine(to: CGPoint(x: cx - 1.35, y: 12.0))
                    d.close()
                    d.fill()
                }

            case .minus:
                let ring = UIBezierPath(roundedRect: CGRect(x: 4.0, y: 4.0, width: 16.0, height: 16.0), cornerRadius: 5.5)
                ring.lineWidth = (weight * 0.85) / s
                ring.stroke()
                let bar = UIBezierPath()
                bar.move(to: CGPoint(x: 8.5, y: 12.0)); bar.addLine(to: CGPoint(x: 15.5, y: 12.0))
                bar.lineWidth = weight / s
                bar.stroke()

            case .plus:
                let ring = UIBezierPath(roundedRect: CGRect(x: 4.0, y: 4.0, width: 16.0, height: 16.0), cornerRadius: 5.5)
                ring.lineWidth = (weight * 0.85) / s
                ring.stroke()
                let cross = UIBezierPath()
                cross.move(to: CGPoint(x: 8.5, y: 12.0)); cross.addLine(to: CGPoint(x: 15.5, y: 12.0))
                cross.move(to: CGPoint(x: 12.0, y: 8.5)); cross.addLine(to: CGPoint(x: 12.0, y: 15.5))
                cross.lineWidth = weight / s
                cross.stroke()

            case .bold:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 7.2, y: 5.0)); p.addLine(to: CGPoint(x: 7.2, y: 19.0))
                p.move(to: CGPoint(x: 7.2, y: 5.0)); p.addLine(to: CGPoint(x: 12.8, y: 5.0))
                p.addArc(withCenter: CGPoint(x: 12.8, y: 8.4), radius: 3.4, startAngle: -.pi/2, endAngle: .pi/2, clockwise: true)
                p.addLine(to: CGPoint(x: 7.2, y: 11.8))
                p.move(to: CGPoint(x: 7.2, y: 11.8)); p.addLine(to: CGPoint(x: 13.6, y: 11.8))
                p.addArc(withCenter: CGPoint(x: 13.6, y: 15.4), radius: 3.6, startAngle: -.pi/2, endAngle: .pi/2, clockwise: true)
                p.addLine(to: CGPoint(x: 7.2, y: 19.0))
                p.lineWidth = (weight * 1.15) / s
                p.stroke()

            case .italic:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 10.0, y: 5.2)); p.addLine(to: CGPoint(x: 16.4, y: 5.2))
                p.move(to: CGPoint(x: 7.6, y: 18.8)); p.addLine(to: CGPoint(x: 14.0, y: 18.8))
                p.move(to: CGPoint(x: 13.6, y: 5.2)); p.addLine(to: CGPoint(x: 10.4, y: 18.8))
                p.lineWidth = weight / s
                p.stroke()

            case .underline:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 7.4, y: 5.0))
                p.addLine(to: CGPoint(x: 7.4, y: 11.4))
                p.addArc(withCenter: CGPoint(x: 12.0, y: 11.4), radius: 4.6, startAngle: .pi, endAngle: 0, clockwise: false)
                p.addLine(to: CGPoint(x: 16.6, y: 5.0))
                p.move(to: CGPoint(x: 5.8, y: 19.4)); p.addLine(to: CGPoint(x: 18.2, y: 19.4))
                p.lineWidth = weight / s
                p.stroke()

            case .strikethrough:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 15.8, y: 7.4))
                p.addCurve(to: CGPoint(x: 8.4, y: 8.0), controlPoint1: CGPoint(x: 14.4, y: 4.8), controlPoint2: CGPoint(x: 9.0, y: 5.0))
                p.addCurve(to: CGPoint(x: 12.0, y: 12.0), controlPoint1: CGPoint(x: 8.0, y: 10.2), controlPoint2: CGPoint(x: 10.4, y: 11.2))
                p.addCurve(to: CGPoint(x: 15.6, y: 16.0), controlPoint1: CGPoint(x: 14.0, y: 12.8), controlPoint2: CGPoint(x: 16.0, y: 13.8))
                p.addCurve(to: CGPoint(x: 8.2, y: 16.6), controlPoint1: CGPoint(x: 15.0, y: 18.8), controlPoint2: CGPoint(x: 9.6, y: 19.0))
                p.move(to: CGPoint(x: 4.6, y: 12.0)); p.addLine(to: CGPoint(x: 19.4, y: 12.0))
                p.lineWidth = weight / s
                p.stroke()

            case .textHighlight:
                // Chisel marker nib over solid highlight bar
                let nib = UIBezierPath()
                nib.move(to: CGPoint(x: 15.2, y: 4.0))
                nib.addLine(to: CGPoint(x: 19.2, y: 8.0))
                nib.addLine(to: CGPoint(x: 11.2, y: 16.0))
                nib.addLine(to: CGPoint(x: 7.2, y: 16.0))
                nib.addLine(to: CGPoint(x: 7.2, y: 12.0))
                nib.close()
                nib.lineWidth = weight / s
                nib.stroke()
                let band = UIBezierPath(roundedRect: CGRect(x: 4.5, y: 18.2, width: 15.0, height: 2.6), cornerRadius: 1.3)
                band.fill()

            case .link:
                // Geometric interlocking twin capsules
                let left = UIBezierPath()
                left.move(to: CGPoint(x: 10.5, y: 8.5))
                left.addLine(to: CGPoint(x: 7.6, y: 8.5))
                left.addArc(withCenter: CGPoint(x: 7.6, y: 12.0), radius: 3.5, startAngle: -.pi/2, endAngle: .pi/2, clockwise: false)
                left.addLine(to: CGPoint(x: 10.5, y: 15.5))
                left.lineWidth = weight / s
                left.stroke()
                let right = UIBezierPath()
                right.move(to: CGPoint(x: 13.5, y: 8.5))
                right.addLine(to: CGPoint(x: 16.4, y: 8.5))
                right.addArc(withCenter: CGPoint(x: 16.4, y: 12.0), radius: 3.5, startAngle: -.pi/2, endAngle: .pi/2, clockwise: true)
                right.addLine(to: CGPoint(x: 13.5, y: 15.5))
                right.lineWidth = weight / s
                right.stroke()
                let bridge = UIBezierPath()
                bridge.move(to: CGPoint(x: 8.8, y: 12.0)); bridge.addLine(to: CGPoint(x: 15.2, y: 12.0))
                bridge.lineWidth = weight / s
                bridge.stroke()

            case .checklist:
                let box = UIBezierPath(roundedRect: CGRect(x: 4.2, y: 4.2, width: 15.6, height: 15.6), cornerRadius: 4.2)
                box.lineWidth = weight / s
                box.stroke()
                let tick = UIBezierPath()
                tick.move(to: CGPoint(x: 8.2, y: 12.2))
                tick.addLine(to: CGPoint(x: 10.9, y: 14.9))
                tick.addLine(to: CGPoint(x: 16.0, y: 9.4))
                tick.lineWidth = weight / s
                tick.stroke()

            case .bulletList:
                for y in [7.0, 12.0, 17.0] as [CGFloat] {
                    let d = UIBezierPath()
                    d.move(to: CGPoint(x: 5.5, y: y - 1.3))
                    d.addLine(to: CGPoint(x: 6.8, y: y))
                    d.addLine(to: CGPoint(x: 5.5, y: y + 1.3))
                    d.addLine(to: CGPoint(x: 4.2, y: y))
                    d.close()
                    d.fill()
                    let bar = UIBezierPath()
                    bar.move(to: CGPoint(x: 9.8, y: y)); bar.addLine(to: CGPoint(x: 19.6, y: y))
                    bar.lineWidth = weight / s
                    bar.stroke()
                }

            case .numberedList:
                let one = UIBezierPath()
                one.move(to: CGPoint(x: 4.6, y: 6.6)); one.addLine(to: CGPoint(x: 6.0, y: 5.2)); one.addLine(to: CGPoint(x: 6.0, y: 10.2))
                one.lineWidth = (weight * 0.9) / s
                one.stroke()
                let two = UIBezierPath()
                two.move(to: CGPoint(x: 4.4, y: 14.8))
                two.addCurve(to: CGPoint(x: 7.4, y: 15.2), controlPoint1: CGPoint(x: 4.8, y: 13.4), controlPoint2: CGPoint(x: 7.4, y: 13.6))
                two.addLine(to: CGPoint(x: 4.4, y: 18.8)); two.addLine(to: CGPoint(x: 7.6, y: 18.8))
                two.lineWidth = (weight * 0.9) / s
                two.stroke()
                let lines = UIBezierPath()
                lines.move(to: CGPoint(x: 10.5, y: 7.8)); lines.addLine(to: CGPoint(x: 19.6, y: 7.8))
                lines.move(to: CGPoint(x: 10.5, y: 12.2)); lines.addLine(to: CGPoint(x: 19.6, y: 12.2))
                lines.move(to: CGPoint(x: 10.5, y: 16.6)); lines.addLine(to: CGPoint(x: 19.6, y: 16.6))
                lines.lineWidth = weight / s
                lines.stroke()

            case .outdent:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 7.6, y: 9.0)); p.addLine(to: CGPoint(x: 4.4, y: 12.0)); p.addLine(to: CGPoint(x: 7.6, y: 15.0))
                p.move(to: CGPoint(x: 4.8, y: 6.2)); p.addLine(to: CGPoint(x: 19.4, y: 6.2))
                p.move(to: CGPoint(x: 10.8, y: 12.0)); p.addLine(to: CGPoint(x: 19.4, y: 12.0))
                p.move(to: CGPoint(x: 4.8, y: 17.8)); p.addLine(to: CGPoint(x: 19.4, y: 17.8))
                p.lineWidth = weight / s
                p.stroke()

            case .indent:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 4.4, y: 9.0)); p.addLine(to: CGPoint(x: 7.6, y: 12.0)); p.addLine(to: CGPoint(x: 4.4, y: 15.0))
                p.move(to: CGPoint(x: 4.8, y: 6.2)); p.addLine(to: CGPoint(x: 19.4, y: 6.2))
                p.move(to: CGPoint(x: 10.8, y: 12.0)); p.addLine(to: CGPoint(x: 19.4, y: 12.0))
                p.move(to: CGPoint(x: 4.8, y: 17.8)); p.addLine(to: CGPoint(x: 19.4, y: 17.8))
                p.lineWidth = weight / s
                p.stroke()

            case .alignLeft:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 4.5, y: 6.5)); p.addLine(to: CGPoint(x: 19.5, y: 6.5))
                p.move(to: CGPoint(x: 4.5, y: 12.0)); p.addLine(to: CGPoint(x: 14.5, y: 12.0))
                p.move(to: CGPoint(x: 4.5, y: 17.5)); p.addLine(to: CGPoint(x: 17.5, y: 17.5))
                p.lineWidth = weight / s
                p.stroke()

            case .alignCenter:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 4.5, y: 6.5)); p.addLine(to: CGPoint(x: 19.5, y: 6.5))
                p.move(to: CGPoint(x: 7.2, y: 12.0)); p.addLine(to: CGPoint(x: 16.8, y: 12.0))
                p.move(to: CGPoint(x: 5.6, y: 17.5)); p.addLine(to: CGPoint(x: 18.4, y: 17.5))
                p.lineWidth = weight / s
                p.stroke()

            case .alignRight:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 4.5, y: 6.5)); p.addLine(to: CGPoint(x: 19.5, y: 6.5))
                p.move(to: CGPoint(x: 9.5, y: 12.0)); p.addLine(to: CGPoint(x: 19.5, y: 12.0))
                p.move(to: CGPoint(x: 6.5, y: 17.5)); p.addLine(to: CGPoint(x: 19.5, y: 17.5))
                p.lineWidth = weight / s
                p.stroke()

            case .lineSpacing:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 6.4, y: 6.0)); p.addLine(to: CGPoint(x: 6.4, y: 18.0))
                p.move(to: CGPoint(x: 4.4, y: 8.2)); p.addLine(to: CGPoint(x: 6.4, y: 5.8)); p.addLine(to: CGPoint(x: 8.4, y: 8.2))
                p.move(to: CGPoint(x: 4.4, y: 15.8)); p.addLine(to: CGPoint(x: 6.4, y: 18.2)); p.addLine(to: CGPoint(x: 8.4, y: 15.8))
                p.move(to: CGPoint(x: 11.4, y: 7.0)); p.addLine(to: CGPoint(x: 19.6, y: 7.0))
                p.move(to: CGPoint(x: 11.4, y: 12.0)); p.addLine(to: CGPoint(x: 19.6, y: 12.0))
                p.move(to: CGPoint(x: 11.4, y: 17.0)); p.addLine(to: CGPoint(x: 19.6, y: 17.0))
                p.lineWidth = weight / s
                p.stroke()

            case .speak:
                let horn = UIBezierPath()
                horn.move(to: CGPoint(x: 4.6, y: 10.0))
                horn.addLine(to: CGPoint(x: 7.8, y: 10.0))
                horn.addLine(to: CGPoint(x: 11.8, y: 6.4))
                horn.addLine(to: CGPoint(x: 11.8, y: 17.6))
                horn.addLine(to: CGPoint(x: 7.8, y: 14.0))
                horn.addLine(to: CGPoint(x: 4.6, y: 14.0))
                horn.close()
                horn.lineWidth = weight / s
                horn.stroke()
                let wave1 = UIBezierPath(arcCenter: CGPoint(x: 13.6, y: 12.0), radius: 2.8, startAngle: -.pi/3, endAngle: .pi/3, clockwise: true)
                wave1.lineWidth = weight / s
                wave1.stroke()
                let wave2 = UIBezierPath(arcCenter: CGPoint(x: 13.6, y: 12.0), radius: 5.6, startAngle: -.pi/3, endAngle: .pi/3, clockwise: true)
                wave2.lineWidth = weight / s
                wave2.stroke()

            case .dismissKeyboard:
                let kb = UIBezierPath(roundedRect: CGRect(x: 3.8, y: 5.2, width: 16.4, height: 9.2), cornerRadius: 2.4)
                kb.lineWidth = weight / s
                kb.stroke()
                let keys = UIBezierPath()
                keys.move(to: CGPoint(x: 7.2, y: 8.6)); keys.addLine(to: CGPoint(x: 9.0, y: 8.6))
                keys.move(to: CGPoint(x: 11.2, y: 8.6)); keys.addLine(to: CGPoint(x: 13.0, y: 8.6))
                keys.move(to: CGPoint(x: 15.2, y: 8.6)); keys.addLine(to: CGPoint(x: 17.0, y: 8.6))
                keys.move(to: CGPoint(x: 8.8, y: 11.6)); keys.addLine(to: CGPoint(x: 15.2, y: 11.6))
                keys.lineWidth = (weight * 0.85) / s
                keys.stroke()
                let down = UIBezierPath()
                down.move(to: CGPoint(x: 9.2, y: 17.4)); down.addLine(to: CGPoint(x: 12.0, y: 19.8)); down.addLine(to: CGPoint(x: 14.8, y: 17.4))
                down.lineWidth = weight / s
                down.stroke()

            case .dragGrip:
                // Six-dot dual-row architectural grip (distinct from 3 horizontal lines)
                for row in [9.4, 14.6] as [CGFloat] {
                    for col in [7.2, 12.0, 16.8] as [CGFloat] {
                        let dot = UIBezierPath(ovalIn: CGRect(x: col - 1.25, y: row - 1.25, width: 2.5, height: 2.5))
                        dot.fill()
                    }
                }
            }
        }
        return img.withRenderingMode(.alwaysTemplate)
    }

    static func colorSwatch(_ color: UIColor, size: CGFloat = 18, hasSlash: Bool = false) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        let img = renderer.image { _ in
            let inset = CGRect(x: 1.5, y: 1.5, width: size - 3, height: size - 3)
            let circle = UIBezierPath(ovalIn: inset)
            if hasSlash {
                UIColor.systemBackground.setFill()
                circle.fill()
                UIColor.separator.setStroke()
                circle.lineWidth = 1.2
                circle.stroke()
                let slash = UIBezierPath()
                slash.move(to: CGPoint(x: inset.minX + 2.5, y: inset.maxY - 2.5))
                slash.addLine(to: CGPoint(x: inset.maxX - 2.5, y: inset.minY + 2.5))
                UIColor.systemRed.setStroke()
                slash.lineWidth = 1.4
                slash.stroke()
            } else {
                color.setFill()
                circle.fill()
                UIColor.label.withAlphaComponent(0.18).setStroke()
                circle.lineWidth = 1.0
                circle.stroke()
            }
        }
        return img.withRenderingMode(.alwaysOriginal)
    }
}

// MARK: - Rich Text Runs & Paper/Border Model

enum BoxTextPreset: String, CaseIterable {
    case body = "正文"
    case title = "标题"
    case subtitle = "副标题"
    case heading = "小节"
    case quote = "引用"
    case code = "代码"

    var pointSize: CGFloat {
        switch self {
        case .body: return 16
        case .title: return 26
        case .subtitle: return 20
        case .heading: return 18
        case .quote: return 15
        case .code: return 14
        }
    }

    var isBold: Bool {
        switch self {
        case .title, .subtitle, .heading: return true
        default: return false
        }
    }

    var isItalic: Bool { self == .quote }
    var fontFace: String? { self == .code ? "Menlo-Regular" : nil }
    var colorHex: String? { self == .quote ? "#52525B" : nil }
    var indent: CGFloat { self == .quote ? 14 : 0 }
}

struct BoxRun: Codable, Hashable {
    var start: Int
    var count: Int
    var face: String
    var ratio: Double
    var color: String
    var bold: Bool
    var italic: Bool
    var underline: Bool
    var strikethrough: Bool? = nil
    var alignment: Int
    var indent: Double
    var lineHeightMultiple: Double? = nil
    var highlight: String?
    var link: String?

    init(_ attrs: [NSAttributedString.Key:Any], range: NSRange, base: CGFloat) {
        let font = attrs[.font] as? UIFont ?? UIFont.systemFont(ofSize: base)
        let style = attrs[.paragraphStyle] as? NSParagraphStyle
        start = range.location
        count = range.length
        face = font.fontName
        ratio = font.pointSize / max(0.01, base)
        color = (attrs[.foregroundColor] as? UIColor ?? UIColor.black).hexString
        bold = font.fontDescriptor.symbolicTraits.contains(.traitBold)
        italic = font.fontDescriptor.symbolicTraits.contains(.traitItalic)
        underline = (attrs[.underlineStyle] as? Int ?? 0) != 0
        let strike = (attrs[.strikethroughStyle] as? Int ?? 0) != 0
        strikethrough = strike ? true : nil
        alignment = (style?.alignment ?? .natural).rawValue
        indent = (style?.headIndent ?? 0) / max(0.01, base)
        if let mult = style?.lineHeightMultiple, abs(mult - 1.0) > 0.05 && mult > 0.5 {
            lineHeightMultiple = Double(mult)
        } else {
            lineHeightMultiple = nil
        }
        highlight = (attrs[.backgroundColor] as? UIColor)?.hexString
        link = (attrs[.link] as? URL)?.absoluteString ?? (attrs[.link] as? String)
    }

    func attributes(_ base: CGFloat) -> [NSAttributedString.Key:Any] {
        let size = max(0.1, ratio * base)
        let font = UIFont(name: face, size: size) ?? StrokeRenderer.annotationFont(size: size, bold: bold, italic: italic)
        let style = NSMutableParagraphStyle()
        style.alignment = NSTextAlignment(rawValue: alignment) ?? .natural
        style.headIndent = indent * base
        style.firstLineHeadIndent = style.headIndent
        if let mult = lineHeightMultiple, mult > 0.5 {
            style.lineHeightMultiple = CGFloat(mult)
        }
        var attrs: [NSAttributedString.Key:Any] = [.font: font, .foregroundColor: UIColor(hex: color), .paragraphStyle: style]
        if underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if strikethrough == true { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let highlight { attrs[.backgroundColor] = UIColor(hex: highlight) }
        if let link, let url = URL(string: link) { attrs[.link] = url }
        return attrs
    }

    static func capture(_ string: NSAttributedString, base: CGFloat) -> [BoxRun] {
        var result: [BoxRun] = []
        let detected = NSMutableAttributedString(attributedString: string)
        if !UserDefaults.standard.bool(forKey: "box.noDetect"),
           let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue | NSTextCheckingResult.CheckingType.phoneNumber.rawValue) {
            for match in detector.matches(in: string.string, range: NSRange(location: 0, length: string.length)) {
                if let url = match.url ?? match.phoneNumber.flatMap({ URL(string: "tel:" + $0.filter { $0.isNumber || $0 == "+" }) }),
                   string.attribute(.link, at: match.range.location, effectiveRange: nil) == nil {
                    detected.addAttribute(.link, value: url, range: match.range)
                }
            }
        }
        detected.enumerateAttributes(in: NSRange(location: 0, length: string.length)) { attrs, range, _ in
            result.append(BoxRun(attrs, range: range, base: base))
        }
        return result
    }
}

struct BoxPaper: Codable, Equatable {
    var color: String?
    var pattern: String
    var spacing: Double
    var borderStyle: String? = nil   // "无", "实线", "虚线", "圆角", "强调线"
    var borderColor: String? = nil   // hex string
    var cornerRadius: Double? = nil

    var effectiveBorderStyle: String {
        guard let borderStyle, !borderStyle.isEmpty else { return "无" }
        return borderStyle
    }

    var hasVisibleDecoration: Bool {
        !(color ?? "").isEmpty || pattern != "空白" || effectiveBorderStyle != "无"
    }

    var isRuledPattern: Bool {
        pattern == "横线" || pattern == "方格" || pattern == "点阵"
    }

    static let baseContentInsets = UIEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)

    var isDarkBackground: Bool {
        UIColor.isDarkHex(color)
    }

    var contentInsets: UIEdgeInsets {
        guard hasVisibleDecoration else { return Self.baseContentInsets }
        if effectiveBorderStyle == "强调线" {
            return UIEdgeInsets(top: 4, left: 13, bottom: 6, right: 8)
        }
        return UIEdgeInsets(top: 4, left: 9, bottom: 6, right: 8)
    }

    static var current: BoxPaper {
        let d = UserDefaults.standard
        return BoxPaper(
            color: d.string(forKey: "box.fill"),
            pattern: d.string(forKey: "box.pattern") ?? "空白",
            spacing: max(8, d.object(forKey: "box.spacing") as? Double ?? 22),
            borderStyle: d.string(forKey: "box.borderStyle"),
            borderColor: d.string(forKey: "box.borderColor")
        )
    }

    func draw(_ rect: CGRect, in context: CGContext, scale: CGFloat = 1) {
        let style = effectiveBorderStyle
        let radius = CGFloat(cornerRadius ?? (style == "圆角" ? 10 : (hasVisibleDecoration ? 4 : 0))) * scale
        let clipPath = radius > 0.5
            ? UIBezierPath(roundedRect: rect, cornerRadius: min(radius, min(rect.width, rect.height) * 0.45)).cgPath
            : CGPath(rect: rect, transform: nil)

        context.saveGState()
        context.addPath(clipPath)
        context.clip()
        if let color, !color.isEmpty {
            context.setFillColor(UIColor(hex: color).cgColor)
            context.fill(rect)
        }
        if pattern != "空白" {
            context.saveGState()
            context.translateBy(x: rect.minX, y: rect.minY)
            let step = max(1, spacing * scale)
            let topPad = contentInsets.top * scale
            let darkFill = isDarkBackground
            let patternLineColor = darkFill
                ? UIColor.white.withAlphaComponent(0.36)
                : UIColor.systemBlue.withAlphaComponent(0.24)
            let patternDotColor = darkFill
                ? UIColor.white.withAlphaComponent(0.50)
                : UIColor.systemBlue.withAlphaComponent(0.36)
            context.setStrokeColor(patternLineColor.cgColor)
            context.setLineWidth(0.55 * scale)
            if pattern == "点阵" {
                context.setFillColor(patternDotColor.cgColor)
                for y in stride(from: topPad + step, to: rect.height, by: step) {
                    for x in stride(from: step, to: rect.width, by: step) {
                        context.fillEllipse(in: CGRect(x: x - scale, y: y - scale, width: 2 * scale, height: 2 * scale))
                    }
                }
            } else {
                for y in stride(from: topPad + step, to: rect.height, by: step) {
                    context.move(to: CGPoint(x: 0, y: y))
                    context.addLine(to: CGPoint(x: rect.width, y: y))
                }
                if pattern == "方格" {
                    for x in stride(from: step, to: rect.width, by: step) {
                        context.move(to: CGPoint(x: x, y: 0))
                        context.addLine(to: CGPoint(x: x, y: rect.height))
                    }
                }
                context.strokePath()
            }
            context.restoreGState()
        }
        context.restoreGState()

        guard style != "无" else { return }
        let strokeColor = UIColor(hex: (borderColor?.isEmpty == false) ? borderColor! : "#2F7D8C")
        context.saveGState()
        defer { context.restoreGState() }
        if style == "强调线" {
            let barW = max(2.6 * scale, 1.5)
            let barRect = CGRect(x: rect.minX + 1.5 * scale, y: rect.minY + 2 * scale,
                                 width: barW, height: max(4, rect.height - 4 * scale))
            context.setFillColor(strokeColor.cgColor)
            context.addPath(UIBezierPath(roundedRect: barRect, cornerRadius: barW * 0.5).cgPath)
            context.fillPath()
        } else {
            let lw = (style == "圆角" ? 1.4 : 1.15) * scale
            let insetRect = rect.insetBy(dx: lw * 0.5, dy: lw * 0.5)
            let borderR = style == "圆角" ? max(8 * scale, radius) : radius
            let borderPath = borderR > 0.5
                ? UIBezierPath(roundedRect: insetRect, cornerRadius: min(borderR, min(insetRect.width, insetRect.height) * 0.45)).cgPath
                : CGPath(rect: insetRect, transform: nil)
            context.setStrokeColor(strokeColor.cgColor)
            context.setLineWidth(lw)
            if style == "虚线" {
                context.setLineDash(phase: 0, lengths: [5.0 * scale, 3.5 * scale])
            }
            context.addPath(borderPath)
            context.strokePath()
        }
    }
}

// MARK: - Rich Inline Text Box Editor

final class BoxEditor: UITextView {
    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        contentMode = .redraw
    }

    override var bounds: CGRect {
        didSet {
            if bounds.size != oldValue.size {
                setNeedsDisplay()
            }
        }
    }

    override func draw(_ rect: CGRect) {
        if let c = UIGraphicsGetCurrentContext() { paper.draw(bounds, in: c, scale: unitScale) }
        super.draw(rect)
    }

    var paper = BoxPaper.current {
        didSet {
            applyPaperInsets()
            applyRuledLineAlignment()
            setNeedsDisplay()
        }
    }
    var unitScale: CGFloat = 1
    private let speaker = AVSpeechSynthesizer()
    var refresh: (() -> Void)?

    func applyPaperInsets() {
        let ins = paper.contentInsets
        textContainerInset = UIEdgeInsets(
            top: ins.top * unitScale,
            left: ins.left * unitScale,
            bottom: ins.bottom * unitScale,
            right: ins.right * unitScale
        )
    }

    /// Synchronizes paragraph line height & baseline with `paper.spacing` whenever lined/grid/dotted paper is active,
    /// so every single typed line sits cleanly ON the drawn horizontal rules at any zoom level.
    func applyRuledLineAlignment() {
        let ruled = paper.isRuledPattern
        let step = CGFloat(paper.spacing) * unitScale
        func updateAttrs(_ attrs: inout [NSAttributedString.Key: Any]) {
            let f = attrs[.font] as? UIFont ?? font ?? UIFont.systemFont(ofSize: 18 * unitScale)
            let style = (attrs[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            if ruled {
                style.minimumLineHeight = step
                style.maximumLineHeight = f.lineHeight <= step * 1.12 ? step : 0
                attrs[.paragraphStyle] = style
                if f.lineHeight <= step * 1.12 {
                    attrs[.baselineOffset] = max(1.0 * unitScale, (step - f.lineHeight) * 0.18)
                } else {
                    attrs.removeValue(forKey: .baselineOffset)
                }
            } else {
                if style.minimumLineHeight > 0 || style.maximumLineHeight > 0 {
                    style.minimumLineHeight = 0
                    style.maximumLineHeight = 0
                    attrs[.paragraphStyle] = style
                }
                attrs.removeValue(forKey: .baselineOffset)
            }
        }
        var typing = typingAttributes
        updateAttrs(&typing)
        typingAttributes = typing
        if textStorage.length > 0 {
            let full = NSRange(location: 0, length: textStorage.length)
            let snapshot = NSAttributedString(attributedString: textStorage)
            textStorage.beginEditing()
            snapshot.enumerateAttributes(in: full) { attrs, range, _ in
                var next = attrs
                updateAttrs(&next)
                self.textStorage.setAttributes(next, range: range)
            }
            textStorage.endEditing()
        }
    }

    var activeAttributes: [NSAttributedString.Key: Any] {
        if selectedRange.length > 0 && selectedRange.location < textStorage.length {
            return textStorage.attributes(at: selectedRange.location, effectiveRange: nil)
        }
        return typingAttributes
    }

    var currentFont: UIFont {
        activeAttributes[.font] as? UIFont ?? typingAttributes[.font] as? UIFont ?? font ?? UIFont.systemFont(ofSize: 18 * unitScale)
    }

    var currentTextColor: UIColor {
        activeAttributes[.foregroundColor] as? UIColor ?? UIColor(hex: "#1C1C1E")
    }

    var currentHighlightHex: String? {
        (activeAttributes[.backgroundColor] as? UIColor)?.hexString
    }

    var isBold: Bool { currentFont.fontDescriptor.symbolicTraits.contains(.traitBold) }
    var isItalic: Bool { currentFont.fontDescriptor.symbolicTraits.contains(.traitItalic) }
    var isUnderlined: Bool { (activeAttributes[.underlineStyle] as? Int ?? 0) != 0 }
    var isStrikethrough: Bool { (activeAttributes[.strikethroughStyle] as? Int ?? 0) != 0 }

    var currentAlignment: NSTextAlignment {
        (activeAttributes[.paragraphStyle] as? NSParagraphStyle)?.alignment ?? .natural
    }

    var currentLineSpacing: Double {
        let m = Double((activeAttributes[.paragraphStyle] as? NSParagraphStyle)?.lineHeightMultiple ?? 1.0)
        return m > 0.5 ? m : 1.0
    }

    var currentFontDisplayName: String {
        let name = currentFont.fontName
        if name.contains("PingFang") { return "苹方" }
        if name.contains("Song") || name.contains("STSong") || name.contains("Georgia") { return name.contains("Georgia") ? "Georgia" : "宋体" }
        if name.contains("Menlo") || name.contains("Courier") { return name.contains("Menlo") ? "Menlo" : "Courier" }
        if name.contains("Helvetica") { return "Helvetica" }
        if name.contains("Avenir") { return "Avenir" }
        if name.contains("Kaiti") || name.contains("Kai") { return "楷体" }
        return "系统字体"
    }

    var currentPresetTitle: String {
        let pt = currentFont.pointSize / max(0.01, unitScale)
        if currentFont.fontName.contains("Menlo") || currentFont.fontName.contains("Courier") { return "代码" }
        if isItalic && ((activeAttributes[.paragraphStyle] as? NSParagraphStyle)?.headIndent ?? 0) > 2 { return "引用" }
        if isBold && pt >= 23 { return "标题" }
        if isBold && pt >= 19 { return "副标题" }
        if isBold && pt >= 17 { return "小节" }
        return "正文"
    }

    func apply(_ change: (inout [NSAttributedString.Key: Any]) -> Void, paragraph: Bool = false) {
        unmarkText()
        let savedSelection = selectedRange
        var range = savedSelection
        if paragraph { range = (text as NSString).paragraphRange(for: range) }
        if range.length == 0 {
            var attrs = typingAttributes
            change(&attrs)
            if textStorage.length == 0, let f = attrs[.font] as? UIFont {
                super.font = f
            }
            typingAttributes = attrs
        } else {
            let old = NSAttributedString(attributedString: textStorage)
            textStorage.beginEditing()
            old.enumerateAttributes(in: range) { attrs, r, _ in
                var next = attrs
                change(&next)
                self.textStorage.setAttributes(next, range: r)
            }
            textStorage.endEditing()
            var typing = typingAttributes
            change(&typing)
            typingAttributes = typing
            // Restore exact selection without touching `self.font` (which in UIKit overwrites the entire textStorage!).
            selectedRange = savedSelection
        }
        if paper.isRuledPattern {
            applyRuledLineAlignment()
            if savedSelection.length > 0 { selectedRange = savedSelection }
        }
        refresh?()
    }

    func fontChange(_ transform: (UIFont) -> UIFont) {
        apply { attrs in attrs[.font] = transform(attrs[.font] as? UIFont ?? UIFont.systemFont(ofSize: 18 * unitScale)) }
    }

    func setFontFace(_ face: String) {
        fontChange { font in
            let traits = font.fontDescriptor.symbolicTraits
            let base: UIFont
            if face.isEmpty || face == "系统字体" {
                base = UIFont.systemFont(ofSize: font.pointSize)
            } else {
                base = UIFont(name: face, size: font.pointSize)
                    ?? UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: face]), size: font.pointSize)
            }
            if let d = base.fontDescriptor.withSymbolicTraits(traits) {
                return UIFont(descriptor: d, size: font.pointSize)
            }
            return base
        }
    }

    func applyPreset(_ preset: BoxTextPreset) {
        apply({ attrs in
            let sz = preset.pointSize * unitScale
            let baseFont: UIFont
            if let face = preset.fontFace, let f = UIFont(name: face, size: sz) {
                baseFont = f
            } else {
                baseFont = StrokeRenderer.annotationFont(size: sz, bold: preset.isBold, italic: preset.isItalic)
            }
            attrs[.font] = baseFont
            if let hex = preset.colorHex {
                attrs[.foregroundColor] = UIColor(hex: hex)
            }
            let style = (attrs[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            style.headIndent = preset.indent * unitScale
            style.firstLineHeadIndent = style.headIndent
            attrs[.paragraphStyle] = style
        }, paragraph: true)
    }

    func toggle(_ trait: UIFontDescriptor.SymbolicTraits) {
        let enabled = !(currentFont.fontDescriptor.symbolicTraits.contains(trait))
        fontChange { font in
            var traits = font.fontDescriptor.symbolicTraits
            if enabled { traits.insert(trait) } else { traits.remove(trait) }
            guard let d = font.fontDescriptor.withSymbolicTraits(traits) else { return font }
            return UIFont(descriptor: d, size: font.pointSize)
        }
    }

    func toggleUnderline() {
        let next = isUnderlined ? 0 : NSUnderlineStyle.single.rawValue
        apply { attrs in
            if next == 0 { attrs.removeValue(forKey: .underlineStyle) }
            else { attrs[.underlineStyle] = next }
        }
    }

    func toggleStrikethrough() {
        let next = isStrikethrough ? 0 : NSUnderlineStyle.single.rawValue
        apply { attrs in
            if next == 0 { attrs.removeValue(forKey: .strikethroughStyle) }
            else { attrs[.strikethroughStyle] = next }
        }
    }

    func setTextHighlight(_ hex: String?) {
        apply { attrs in
            if let hex, !hex.isEmpty {
                attrs[.backgroundColor] = UIColor(hex: hex).withAlphaComponent(0.42)
            } else {
                attrs.removeValue(forKey: .backgroundColor)
            }
        }
    }

    func setLineHeightMultiple(_ multiple: Double) {
        apply({ attrs in
            let style = (attrs[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            style.lineHeightMultiple = CGFloat(multiple)
            attrs[.paragraphStyle] = style
        }, paragraph: true)
    }

    func toggleListPrefix(_ kind: String) {
        let ns = text as NSString
        let para = ns.paragraphRange(for: selectedRange)
        let line = ns.substring(with: para)
        let savedOffset = max(0, selectedRange.location - para.location)

        if kind == "check" {
            if line.hasPrefix("☐ ") {
                replaceParagraphPrefix(para: para, oldLen: 2, newPrefix: "☑ ", offset: savedOffset)
            } else if line.hasPrefix("☑ ") {
                replaceParagraphPrefix(para: para, oldLen: 2, newPrefix: "", offset: savedOffset)
            } else {
                let stripped = stripKnownPrefixLength(line)
                replaceParagraphPrefix(para: para, oldLen: stripped, newPrefix: "☐ ", offset: savedOffset)
            }
            return
        }
        if kind == "bullet" {
            if line.hasPrefix("• ") {
                replaceParagraphPrefix(para: para, oldLen: 2, newPrefix: "", offset: savedOffset)
            } else {
                let stripped = stripKnownPrefixLength(line)
                replaceParagraphPrefix(para: para, oldLen: stripped, newPrefix: "• ", offset: savedOffset)
            }
            return
        }
        if kind == "number" {
            if let numLen = numberedPrefixLength(line) {
                replaceParagraphPrefix(para: para, oldLen: numLen, newPrefix: "", offset: savedOffset)
            } else {
                var nextIndex = 1
                if para.location > 0 {
                    let prevPara = ns.paragraphRange(for: NSRange(location: para.location - 1, length: 0))
                    let prevLine = ns.substring(with: prevPara)
                    if let prevNum = leadingNumber(prevLine) { nextIndex = prevNum + 1 }
                }
                let stripped = stripKnownPrefixLength(line)
                replaceParagraphPrefix(para: para, oldLen: stripped, newPrefix: "\(nextIndex). ", offset: savedOffset)
            }
            return
        }
    }

    private func numberedPrefixLength(_ line: String) -> Int? {
        var idx = line.startIndex
        while idx < line.endIndex && line[idx].isNumber { idx = line.index(after: idx) }
        guard idx > line.startIndex, idx < line.endIndex, line[idx] == "." else { return nil }
        let afterDot = line.index(after: idx)
        if afterDot < line.endIndex && line[afterDot] == " " {
            return line.distance(from: line.startIndex, to: line.index(after: afterDot))
        }
        return nil
    }

    private func leadingNumber(_ line: String) -> Int? {
        guard let len = numberedPrefixLength(line), len >= 3 else { return nil }
        let numStr = String(line.prefix(len - 2))
        return Int(numStr)
    }

    private func stripKnownPrefixLength(_ line: String) -> Int {
        for p in ["• ", "☐ ", "☑ ", "❝ "] where line.hasPrefix(p) { return p.utf16.count }
        return numberedPrefixLength(line) ?? 0
    }

    private func replaceParagraphPrefix(para: NSRange, oldLen: Int, newPrefix: String, offset: Int) {
        let replaceRange = NSRange(location: para.location, length: min(oldLen, para.length))
        let attrs = typingAttributes
        textStorage.beginEditing()
        textStorage.replaceCharacters(in: replaceRange, with: NSAttributedString(string: newPrefix, attributes: attrs))
        textStorage.endEditing()
        let delta = newPrefix.utf16.count - replaceRange.length
        let newLoc = max(para.location, min(textStorage.length, para.location + offset + delta))
        selectedRange = NSRange(location: newLoc, length: 0)
        refresh?()
    }

    func applyLink(_ urlString: String, title: String? = nil) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            apply { $0.removeValue(forKey: .link) }
            return
        }
        let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: normalized) else { return }
        if selectedRange.length > 0 {
            apply { attrs in
                attrs[.link] = url
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
        } else {
            let label = (title?.isEmpty == false) ? title! : trimmed
            var attrs = typingAttributes
            attrs[.link] = url
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            let insertLoc = selectedRange.location
            textStorage.beginEditing()
            textStorage.insert(NSAttributedString(string: label, attributes: attrs), at: insertLoc)
            textStorage.endEditing()
            selectedRange = NSRange(location: insertLoc + (label as NSString).length, length: 0)
            typingAttributes.removeValue(forKey: .link)
            refresh?()
        }
    }

    func clearFormatting(defaultSize: CGFloat, defaultColor: UIColor) {
        let font = UIFont.systemFont(ofSize: defaultSize * unitScale)
        let style = NSMutableParagraphStyle()
        apply({ attrs in
            attrs = [.font: font, .foregroundColor: defaultColor, .paragraphStyle: style]
        }, paragraph: true)
    }

    func resize(to scale: CGFloat) {
        guard abs(scale - unitScale) > 0.0001, markedTextRange == nil else { return }
        let old = NSAttributedString(attributedString: textStorage)
        let attrs = BoxRun(typingAttributes, range: selectedRange, base: unitScale)
        let savedSelection = selectedRange
        textStorage.beginEditing()
        for run in BoxRun.capture(old, base: unitScale) {
            textStorage.setAttributes(run.attributes(scale), range: NSRange(location: run.start, length: run.count))
        }
        textStorage.endEditing()
        unitScale = scale
        applyPaperInsets()
        let scaledTyping = attrs.attributes(scale)
        if textStorage.length == 0, let scaledFont = scaledTyping[.font] as? UIFont {
            // Only assign `super.font` when empty; on non-empty textStorage UIKit's `font` setter wipes per-run fonts!
            super.font = scaledFont
        }
        if savedSelection.length == 0 { typingAttributes = scaledTyping }
        if paper.isRuledPattern { applyRuledLineAlignment() }
    }

    func paragraph(_ alignment: NSTextAlignment? = nil, shift: CGFloat = 0) {
        apply({ attrs in
            let style = (attrs[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            if let alignment { style.alignment = alignment }
            style.headIndent = max(0, style.headIndent + shift * unitScale)
            style.firstLineHeadIndent = style.headIndent
            attrs[.paragraphStyle] = style
        }, paragraph: true)
    }

    func speak() {
        if speaker.isSpeaking { speaker.stopSpeaking(at: .immediate); return }
        let plain = selectedRange.length > 0 ? (text as NSString).substring(with: selectedRange) : (text ?? "")
        guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let utterance = AVSpeechUtterance(string: plain)
        if let rate = UserDefaults.standard.object(forKey: "box.speechRate") as? Double {
            utterance.rate = Float(rate)
        }
        if let language = NLLanguageRecognizer.dominantLanguage(for: plain) {
            utterance.voice = AVSpeechSynthesisVoice(language: language.rawValue)
        }
        speaker.speak(utterance)
    }

    func tools() -> UIMenu {
        func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }
        func action(_ title: String, _ fn: @escaping (BoxEditor) -> Void) -> UIAction {
            UIAction(title: L(title)) { [weak self] _ in if let self { fn(self) } }
        }
        let fonts = ["系统字体", "PingFang SC", "Georgia", "Helvetica Neue", "Avenir Next", "Menlo", "Courier New"].map { face in
            action(face) { $0.setFontFace(face) }
        }
        let styles = (1...3).map { i -> UIMenu in
            let key = "box.font.\(i)"
            return UIMenu(title: String(format: L("常用样式 %d"), i), children: [
                action("应用") { editor in
                    guard let data = UserDefaults.standard.data(forKey: key), let run = try? JSONDecoder().decode(BoxRun.self, from: data) else { return }
                    editor.apply { $0 = run.attributes(editor.unitScale) }
                },
                action("保存当前样式") { editor in
                    var run = BoxRun(editor.typingAttributes, range: NSRange(location: 0, length: 0), base: editor.unitScale)
                    run.link = nil
                    UserDefaults.standard.set(try? JSONEncoder().encode(run), forKey: key)
                },
                action("删除样式") { _ in UserDefaults.standard.removeObject(forKey: key) }
            ])
        }
        return UIMenu(children: [
            UIMenu(title: L("字体"), children: fonts),
            UIMenu(title: L("常用样式"), children: styles),
            UIMenu(title: L("段落"), children: [
                action("左对齐") { $0.paragraph(.left) }, action("居中") { $0.paragraph(.center) }, action("右对齐") { $0.paragraph(.right) },
                action("增加缩进") { $0.paragraph(shift: 16) }, action("减少缩进") { $0.paragraph(shift: -16) }
            ]),
            action("朗读 / 停止") { $0.speak() }
        ])
    }
}
