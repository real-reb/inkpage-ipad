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
        case code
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

            case .code:
                // Geometric editorial < / > code icon
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 8.2, y: 7.4))
                p.addLine(to: CGPoint(x: 3.6, y: 12.0))
                p.addLine(to: CGPoint(x: 8.2, y: 16.6))
                p.move(to: CGPoint(x: 15.8, y: 7.4))
                p.addLine(to: CGPoint(x: 20.4, y: 12.0))
                p.addLine(to: CGPoint(x: 15.8, y: 16.6))
                p.move(to: CGPoint(x: 13.6, y: 5.8))
                p.addLine(to: CGPoint(x: 10.4, y: 18.2))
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

extension NSAttributedString.Key {
    static let inkCode = NSAttributedString.Key("com.lou.inkpage.code")
    static let inkCheckboxGlyph = NSAttributedString.Key("com.lou.inkpage.checkboxGlyph")
}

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
    var isCode: Bool? = nil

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
        let codeActive = (attrs[.inkCode] as? Bool) == true
        isCode = codeActive ? true : nil
        highlight = codeActive ? nil : (attrs[.backgroundColor] as? UIColor)?.hexString
        link = (attrs[.link] as? URL)?.absoluteString ?? (attrs[.link] as? String)
    }

    func attributes(_ base: CGFloat) -> [NSAttributedString.Key:Any] {
        let size = max(0.1, ratio * base)
        let font: UIFont
        if isCode == true {
            font = UIFont(name: face, size: size)
                ?? UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular)
        } else {
            font = UIFont(name: face, size: size) ?? StrokeRenderer.annotationFont(size: size, bold: bold, italic: italic)
        }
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
        if isCode == true {
            attrs[.inkCode] = true
        } else if let highlight {
            attrs[.backgroundColor] = UIColor(hex: highlight)
        }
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

// MARK: - Code Block & Interactive Checkbox Decoration Engine

enum BoxTextDecorationDrawer {
    struct CheckboxItem {
        let glyphRange: NSRange
        let checked: Bool
        let paragraphRange: NSRange
    }

    static func checkboxItems(in text: NSString) -> [CheckboxItem] {
        let len = text.length
        guard len > 0 else { return [] }
        var items: [CheckboxItem] = []
        var loc = 0
        while loc < len {
            let para = text.paragraphRange(for: NSRange(location: loc, length: 0))
            if para.length >= 2 {
                let prefix = text.substring(with: NSRange(location: para.location, length: 2))
                if prefix == "☐ " {
                    items.append(CheckboxItem(
                        glyphRange: NSRange(location: para.location, length: 1),
                        checked: false,
                        paragraphRange: para
                    ))
                } else if prefix == "☑ " {
                    items.append(CheckboxItem(
                        glyphRange: NSRange(location: para.location, length: 1),
                        checked: true,
                        paragraphRange: para
                    ))
                }
            }
            let nextLoc = NSMaxRange(para)
            if nextLoc <= loc { break }
            loc = nextLoc
        }
        return items
    }

    /// Makes raw Unicode "☐" / "☑" glyphs transparent while keeping their exact layout width so
    /// crisp vector interactive checkboxes render in their place without double-glyph overlap,
    /// and ensures checked ("☑ ") items consistently render with subtle muted completion styling.
    static func maskingCheckboxGlyphs(in attributed: NSAttributedString) -> NSAttributedString {
        let items = checkboxItems(in: attributed.string as NSString)
        guard !items.isEmpty else { return attributed }
        let mutable = NSMutableAttributedString(attributedString: attributed)
        let ns = mutable.string as NSString
        for item in items {
            mutable.addAttribute(.foregroundColor, value: UIColor.clear, range: item.glyphRange)
            mutable.addAttribute(.inkCheckboxGlyph, value: true, range: item.glyphRange)
            if item.checked {
                let bodyStart = item.paragraphRange.location + 2
                let rawPara = ns.substring(with: item.paragraphRange)
                let bodyEnd = NSMaxRange(item.paragraphRange) - (rawPara.hasSuffix("\n") ? 1 : 0)
                if bodyEnd > bodyStart {
                    let bodyRange = NSRange(location: bodyStart, length: bodyEnd - bodyStart)
                    mutable.enumerateAttributes(in: bodyRange) { attrs, sub, _ in
                        let col = (attrs[.foregroundColor] as? UIColor) ?? UIColor(hex: "#1C1C1E")
                        if col.cgColor.alpha > 0.55 {
                            mutable.addAttribute(.foregroundColor, value: col.withAlphaComponent(0.48), range: sub)
                        }
                        if (attrs[.strikethroughStyle] as? Int ?? 0) == 0 {
                            mutable.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: sub)
                        }
                    }
                }
            }
        }
        return mutable
    }

    static func drawCodeBackgrounds(
        layoutManager: NSLayoutManager,
        textContainer: NSTextContainer,
        textOrigin: CGPoint,
        attributed: NSAttributedString,
        scale: CGFloat,
        isDarkPaper: Bool,
        in context: CGContext
    ) {
        let fullLen = attributed.length
        guard fullLen > 0 else { return }
        let ns = attributed.string as NSString
        let fillColor = isDarkPaper
            ? UIColor.white.withAlphaComponent(0.11)
            : UIColor(hex: "#EEF2F7")
        let borderColor = isDarkPaper
            ? UIColor.white.withAlphaComponent(0.18)
            : UIColor(hex: "#D5DDE8")

        // Group contiguous full-paragraph code runs into unified Notability-style code cards,
        // and draw inline code spans as crisp rounded pills.
        var codeRuns: [NSRange] = []
        attributed.enumerateAttribute(.inkCode, in: NSRange(location: 0, length: fullLen)) { val, range, _ in
            guard (val as? Bool) == true, range.length > 0 else { return }
            codeRuns.append(range)
        }
        guard !codeRuns.isEmpty else { return }

        context.saveGState()
        defer { context.restoreGState() }

        for runRange in codeRuns {
            let paraRange = ns.paragraphRange(for: runRange)
            let isBlock = (runRange.location <= paraRange.location && NSMaxRange(runRange) >= max(paraRange.location, NSMaxRange(paraRange) - 1))
                && (ns.substring(with: runRange).contains("\n") || NSMaxRange(runRange) >= NSMaxRange(paraRange) - 1)
            let glyphRange = layoutManager.glyphRange(forCharacterRange: runRange, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { continue }

            if isBlock {
                var unionRect = CGRect.null
                layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, _, _ in
                    unionRect = unionRect.isNull ? lineRect : unionRect.union(lineRect)
                }
                guard !unionRect.isNull else { continue }
                let blockRect = CGRect(
                    x: textOrigin.x - 3 * scale,
                    y: textOrigin.y + unionRect.minY - 2 * scale,
                    width: max(unionRect.width + 6 * scale, textContainer.size.width + 6 * scale),
                    height: unionRect.height + 4 * scale
                )
                let path = UIBezierPath(roundedRect: blockRect, cornerRadius: 6 * scale).cgPath
                context.setFillColor(fillColor.cgColor)
                context.addPath(path)
                context.fillPath()
                context.setStrokeColor(borderColor.cgColor)
                context.setLineWidth(0.8 * scale)
                context.addPath(path)
                context.strokePath()
            } else {
                var rects: [CGRect] = []
                layoutManager.enumerateEnclosingRects(forGlyphRange: glyphRange, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: textContainer) { rect, _ in
                    guard !rect.isEmpty else { return }
                    rects.append(rect.offsetBy(dx: textOrigin.x, dy: textOrigin.y))
                }
                for raw in rects {
                    let pill = raw.insetBy(dx: -2.2 * scale, dy: -0.8 * scale)
                    let path = UIBezierPath(roundedRect: pill, cornerRadius: 4 * scale).cgPath
                    context.setFillColor(fillColor.cgColor)
                    context.addPath(path)
                    context.fillPath()
                    context.setStrokeColor(borderColor.cgColor)
                    context.setLineWidth(0.65 * scale)
                    context.addPath(path)
                    context.strokePath()
                }
            }
        }
    }

    static func checkboxRect(
        for item: CheckboxItem,
        layoutManager: NSLayoutManager,
        textContainer: NSTextContainer,
        textOrigin: CGPoint,
        attributed: NSAttributedString,
        scale: CGFloat
    ) -> CGRect? {
        guard NSMaxRange(item.glyphRange) <= attributed.length else { return nil }
        let gRange = layoutManager.glyphRange(forCharacterRange: item.glyphRange, actualCharacterRange: nil)
        guard gRange.length > 0 else { return nil }
        let raw = layoutManager.boundingRect(forGlyphRange: gRange, in: textContainer)
        guard !raw.isEmpty else { return nil }
        let font = attributed.attribute(.font, at: item.glyphRange.location, effectiveRange: nil) as? UIFont
        let capH = font?.capHeight ?? (raw.height * 0.68)
        let boxSize = max(9.5 * scale, min(raw.height * 0.78, capH * 1.18))
        let cx = textOrigin.x + raw.midX
        let cy = textOrigin.y + raw.midY
        return CGRect(x: cx - boxSize * 0.5, y: cy - boxSize * 0.5, width: boxSize, height: boxSize)
    }

    static func drawCheckboxes(
        layoutManager: NSLayoutManager,
        textContainer: NSTextContainer,
        textOrigin: CGPoint,
        attributed: NSAttributedString,
        scale: CGFloat,
        isDarkPaper: Bool,
        accentColor: UIColor,
        in context: CGContext
    ) {
        let items = checkboxItems(in: attributed.string as NSString)
        guard !items.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }

        for item in items {
            guard let boxRect = checkboxRect(
                for: item,
                layoutManager: layoutManager,
                textContainer: textContainer,
                textOrigin: textOrigin,
                attributed: attributed,
                scale: scale
            ) else { continue }
            let cornerR = boxRect.width * 0.27
            let boxPath = UIBezierPath(roundedRect: boxRect, cornerRadius: cornerR).cgPath
            if item.checked {
                context.setFillColor(accentColor.cgColor)
                context.addPath(boxPath)
                context.fillPath()

                // Crisp white checkmark inside filled rounded checkbox
                let check = UIBezierPath()
                check.move(to: CGPoint(x: boxRect.minX + boxRect.width * 0.25, y: boxRect.minY + boxRect.height * 0.53))
                check.addLine(to: CGPoint(x: boxRect.minX + boxRect.width * 0.44, y: boxRect.minY + boxRect.height * 0.72))
                check.addLine(to: CGPoint(x: boxRect.minX + boxRect.width * 0.77, y: boxRect.minY + boxRect.height * 0.30))
                context.setStrokeColor(UIColor.white.cgColor)
                context.setLineWidth(max(1.25 * scale, boxRect.width * 0.135))
                context.setLineCap(.round)
                context.setLineJoin(.round)
                context.addPath(check.cgPath)
                context.strokePath()
            } else {
                let strokeCol = isDarkPaper
                    ? UIColor.white.withAlphaComponent(0.68)
                    : accentColor.withAlphaComponent(0.72)
                context.setFillColor(accentColor.withAlphaComponent(isDarkPaper ? 0.10 : 0.05).cgColor)
                context.addPath(boxPath)
                context.fillPath()
                context.setStrokeColor(strokeCol.cgColor)
                context.setLineWidth(max(1.1 * scale, boxRect.width * 0.105))
                context.addPath(boxPath)
                context.strokePath()
            }
        }
    }

    /// Unified TextKit 1 renderer for static canvas & PDF export: draws rounded code backgrounds,
    /// text glyphs, and crisp vector interactive checkboxes with pixel parity to `BoxEditor`.
    static func drawStyledText(
        _ attributed: NSAttributedString,
        in textRect: CGRect,
        context: CGContext,
        scale: CGFloat = 1,
        isDarkPaper: Bool = false,
        accentColor: UIColor = AppTheme.buttonUIColor
    ) {
        guard attributed.length > 0, textRect.width > 1, textRect.height > 1 else { return }
        let prepared = maskingCheckboxGlyphs(in: attributed)
        let storage = NSTextStorage(attributedString: prepared)
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: CGSize(width: textRect.width, height: max(textRect.height, 4096)))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        lm.ensureLayout(for: tc)

        drawCodeBackgrounds(
            layoutManager: lm,
            textContainer: tc,
            textOrigin: textRect.origin,
            attributed: prepared,
            scale: scale,
            isDarkPaper: isDarkPaper,
            in: context
        )

        let glyphRange = lm.glyphRange(for: tc)
        if glyphRange.length > 0 {
            lm.drawBackground(forGlyphRange: glyphRange, at: textRect.origin)
            lm.drawGlyphs(forGlyphRange: glyphRange, at: textRect.origin)
        }

        drawCheckboxes(
            layoutManager: lm,
            textContainer: tc,
            textOrigin: textRect.origin,
            attributed: prepared,
            scale: scale,
            isDarkPaper: isDarkPaper,
            accentColor: accentColor,
            in: context
        )
    }

    /// Hit-tests a page-space point against all checkboxes in a rendered `TextAnnotation`.
    /// Returns the UTF-16 character location of the tapped checkbox ("☐"/"☑"), or nil.
    static func hitTestCheckbox(at pagePoint: CGPoint, in annotation: TextAnnotation, hitSlop: CGFloat = 8) -> Int? {
        let items = checkboxItems(in: annotation.text as NSString)
        guard !items.isEmpty else { return nil }
        let local = CGPoint(x: pagePoint.x - annotation.x, y: pagePoint.y - annotation.y)
            .applying(CGAffineTransform(rotationAngle: -(annotation.rotation ?? 0)))
        let insets = annotation.paper?.contentInsets ?? BoxPaper.baseContentInsets
        let innerW = max(12, annotation.width - insets.left - insets.right)
        let textOrigin = CGPoint(x: insets.left, y: insets.top)

        let styled = StrokeRenderer.styledText(annotation)
        let storage = NSTextStorage(attributedString: styled)
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: CGSize(width: innerW, height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        lm.ensureLayout(for: tc)

        for item in items {
            if let rect = checkboxRect(
                for: item,
                layoutManager: lm,
                textContainer: tc,
                textOrigin: textOrigin,
                attributed: styled,
                scale: 1
            ), rect.insetBy(dx: -hitSlop, dy: -hitSlop).contains(local) {
                return item.glyphRange.location
            }
        }
        return nil
    }
}

// MARK: - Rich Inline Text Box Editor

private final class CheckboxTapDelegate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

final class BoxEditor: UITextView {
    var isEditingLocked = false
    private let checkboxHaptic = UIImpactFeedbackGenerator(style: .light)
    private let checkboxTapDelegate = CheckboxTapDelegate()
    private var checkboxTapRecognizer: UITapGestureRecognizer?

    convenience init() {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: .zero)
        tc.widthTracksTextView = true
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        self.init(frame: .zero, textContainer: tc)
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        contentMode = .redraw
        installCheckboxTapGesture()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        contentMode = .redraw
        installCheckboxTapGesture()
    }

    private func installCheckboxTapGesture() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleCheckboxTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = checkboxTapDelegate
        addGestureRecognizer(tap)
        checkboxTapRecognizer = tap
    }

    override var bounds: CGRect {
        didSet {
            if bounds.size != oldValue.size {
                setNeedsDisplay()
            }
        }
    }

    override func draw(_ rect: CGRect) {
        if let c = UIGraphicsGetCurrentContext() {
            paper.draw(bounds, in: c, scale: unitScale)
            let origin = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
            BoxTextDecorationDrawer.drawCodeBackgrounds(
                layoutManager: layoutManager,
                textContainer: textContainer,
                textOrigin: origin,
                attributed: textStorage,
                scale: unitScale,
                isDarkPaper: paper.isDarkBackground,
                in: c
            )
        }
        super.draw(rect)
        if let c = UIGraphicsGetCurrentContext() {
            let origin = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
            BoxTextDecorationDrawer.drawCheckboxes(
                layoutManager: layoutManager,
                textContainer: textContainer,
                textOrigin: origin,
                attributed: textStorage,
                scale: unitScale,
                isDarkPaper: paper.isDarkBackground,
                accentColor: AppTheme.buttonUIColor,
                in: c
            )
        }
    }

    /// Ensures every "☐ "/"☑ " prefix glyph in `textStorage` stays transparent so vector checkboxes draw cleanly,
    /// and restores subtle completion styling on checked ("☑ ") rows when reopening an existing note.
    func normalizeCheckboxGlyphAttributes() {
        let ns = textStorage.string as NSString
        let items = BoxTextDecorationDrawer.checkboxItems(in: ns)
        guard !items.isEmpty else { return }
        textStorage.beginEditing()
        for item in items {
            textStorage.addAttribute(.foregroundColor, value: UIColor.clear, range: item.glyphRange)
            textStorage.addAttribute(.inkCheckboxGlyph, value: true, range: item.glyphRange)
            if item.checked {
                let bodyStart = item.paragraphRange.location + 2
                let rawPara = ns.substring(with: item.paragraphRange)
                let bodyEnd = NSMaxRange(item.paragraphRange) - (rawPara.hasSuffix("\n") ? 1 : 0)
                if bodyEnd > bodyStart {
                    let bodyRange = NSRange(location: bodyStart, length: bodyEnd - bodyStart)
                    let snap = NSAttributedString(attributedString: textStorage.attributedSubstring(from: bodyRange))
                    snap.enumerateAttributes(in: NSRange(location: 0, length: snap.length)) { attrs, sub, _ in
                        var next = attrs
                        let absRange = NSRange(location: bodyStart + sub.location, length: sub.length)
                        let col = (attrs[.foregroundColor] as? UIColor) ?? (paper.isDarkBackground ? .white : UIColor(hex: "#1C1C1E"))
                        if col.cgColor.alpha > 0.55 {
                            next[.foregroundColor] = col.withAlphaComponent(0.48)
                        }
                        if (attrs[.strikethroughStyle] as? Int ?? 0) == 0 {
                            next[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                        }
                        self.textStorage.setAttributes(next, range: absRange)
                    }
                }
            }
        }
        textStorage.endEditing()
        setNeedsDisplay()
    }

    /// Keeps zero-length caret cleanly to the right of any checklist prefix ("☐ "/"☑ ")
    /// and guarantees `typingAttributes` never inherits the hidden checkbox glyph's clear color.
    func sanitizeSelectionAndTypingAttributes() {
        let ns = textStorage.string as NSString
        guard ns.length > 0 else { return }
        if selectedRange.length == 0 && selectedRange.location <= ns.length {
            let loc = min(selectedRange.location, max(0, ns.length - 1))
            let para = ns.paragraphRange(for: NSRange(location: loc, length: 0))
            if para.length >= 2 {
                let prefix = ns.substring(with: NSRange(location: para.location, length: 2))
                if (prefix == "☐ " || prefix == "☑ ")
                    && selectedRange.location >= para.location
                    && selectedRange.location < para.location + 2 {
                    selectedRange = NSRange(location: min(ns.length, para.location + 2), length: 0)
                }
            }
        }
        if (typingAttributes[.inkCheckboxGlyph] as? Bool) == true
            || ((typingAttributes[.foregroundColor] as? UIColor)?.cgColor.alpha ?? 1) < 0.05 {
            typingAttributes = cleanUncheckedTypingAttributes(from: typingAttributes)
        }
    }

    @objc private func handleCheckboxTap(_ gesture: UITapGestureRecognizer) {
        guard !isEditingLocked else { return }
        let pt = gesture.location(in: self)
        let origin = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
        let hitSlop = max(8 * unitScale, 8)
        let items = BoxTextDecorationDrawer.checkboxItems(in: textStorage.string as NSString)
        for item in items {
            if let rect = BoxTextDecorationDrawer.checkboxRect(
                for: item,
                layoutManager: layoutManager,
                textContainer: textContainer,
                textOrigin: origin,
                attributed: textStorage,
                scale: unitScale
            ), rect.insetBy(dx: -hitSlop, dy: -hitSlop).contains(pt) {
                toggleCheckbox(atParagraphLocation: item.paragraphRange.location)
                return
            }
        }
    }

    func toggleCheckbox(atParagraphLocation paraLoc: Int) {
        let ns = textStorage.string as NSString
        guard paraLoc >= 0, paraLoc + 2 <= ns.length else { return }
        let prefix = ns.substring(with: NSRange(location: paraLoc, length: 2))
        guard prefix == "☐ " || prefix == "☑ " else { return }
        let willCheck = (prefix == "☐ ")
        let para = ns.paragraphRange(for: NSRange(location: paraLoc, length: 0))
        let savedSelection = selectedRange

        unmarkText()
        textStorage.beginEditing()
        var glyphAttrs = textStorage.attributes(at: paraLoc, effectiveRange: nil)
        glyphAttrs[.foregroundColor] = UIColor.clear
        glyphAttrs[.inkCheckboxGlyph] = true
        glyphAttrs.removeValue(forKey: .strikethroughStyle)
        textStorage.replaceCharacters(
            in: NSRange(location: paraLoc, length: 1),
            with: NSAttributedString(string: willCheck ? "☑" : "☐", attributes: glyphAttrs)
        )
        // Update completion styling (strikethrough + subtle muted opacity) on the task item's body text.
        let bodyStart = paraLoc + 2
        let bodyEnd = NSMaxRange(para) - (ns.substring(with: para).hasSuffix("\n") ? 1 : 0)
        if bodyEnd > bodyStart {
            let bodyRange = NSRange(location: bodyStart, length: bodyEnd - bodyStart)
            let snapshot = NSAttributedString(attributedString: textStorage.attributedSubstring(from: bodyRange))
            snapshot.enumerateAttributes(in: NSRange(location: 0, length: snapshot.length)) { attrs, sub, _ in
                var next = attrs
                let absRange = NSRange(location: bodyStart + sub.location, length: sub.length)
                let curColor = (attrs[.foregroundColor] as? UIColor) ?? (paper.isDarkBackground ? .white : UIColor(hex: "#1C1C1E"))
                if willCheck {
                    next[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                    next[.foregroundColor] = curColor.withAlphaComponent(0.48)
                } else {
                    next.removeValue(forKey: .strikethroughStyle)
                    next[.foregroundColor] = curColor.withAlphaComponent(1.0)
                }
                self.textStorage.setAttributes(next, range: absRange)
            }
        }
        textStorage.endEditing()

        // Keep caret out of the checkbox prefix glyph
        if savedSelection.location < paraLoc + 2 && savedSelection.location >= paraLoc {
            selectedRange = NSRange(location: min(textStorage.length, paraLoc + 2), length: 0)
        } else {
            selectedRange = savedSelection
        }
        checkboxHaptic.impactOccurred()
        setNeedsDisplay()
        refresh?()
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
    var isCode: Bool {
        if (activeAttributes[.inkCode] as? Bool) == true { return true }
        let name = currentFont.fontName
        return name.contains("Menlo") || name.contains("Courier") || name.contains("Mono")
    }
    var isChecklistLine: Bool {
        let ns = (text ?? "") as NSString
        guard selectedRange.location <= ns.length else { return false }
        let para = ns.paragraphRange(for: NSRange(location: selectedRange.location, length: 0))
        let line = ns.substring(with: para)
        return line.hasPrefix("☐ ") || line.hasPrefix("☑ ")
    }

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
        if isCode { return "代码" }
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
            if preset == .code {
                baseFont = UIFont(name: "Menlo-Regular", size: sz)
                    ?? UIFont.monospacedSystemFont(ofSize: sz, weight: .regular)
                attrs[.inkCode] = true
                attrs.removeValue(forKey: .backgroundColor)
            } else {
                attrs.removeValue(forKey: .inkCode)
                if let face = preset.fontFace, let f = UIFont(name: face, size: sz) {
                    baseFont = f
                } else {
                    baseFont = StrokeRenderer.annotationFont(size: sz, bold: preset.isBold, italic: preset.isItalic)
                }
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
        setNeedsDisplay()
    }

    /// Notability-style inline / block code toggle (Menlo / SF Mono + subtle rounded code container).
    func toggleCode() {
        let enable = !isCode
        apply { attrs in
            let oldFont = attrs[.font] as? UIFont ?? UIFont.systemFont(ofSize: 16 * unitScale)
            let isBoldTrait = oldFont.fontDescriptor.symbolicTraits.contains(.traitBold)
            if enable {
                let codeSize = max(11 * unitScale, oldFont.pointSize * 0.92)
                attrs[.font] = UIFont(name: isBoldTrait ? "Menlo-Bold" : "Menlo-Regular", size: codeSize)
                    ?? UIFont.monospacedSystemFont(ofSize: codeSize, weight: isBoldTrait ? .semibold : .regular)
                attrs[.inkCode] = true
                attrs.removeValue(forKey: .backgroundColor)
            } else {
                let restoredSize = min(72 * unitScale, oldFont.pointSize / 0.92)
                let isItalicTrait = oldFont.fontDescriptor.symbolicTraits.contains(.traitItalic)
                attrs[.font] = StrokeRenderer.annotationFont(size: restoredSize, bold: isBoldTrait, italic: isItalicTrait)
                attrs.removeValue(forKey: .inkCode)
            }
        }
        setNeedsDisplay()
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

    private func cleanUncheckedTypingAttributes(from base: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var next = base
        next.removeValue(forKey: .strikethroughStyle)
        next.removeValue(forKey: .inkCheckboxGlyph)
        if let col = next[.foregroundColor] as? UIColor {
            let alpha = col.cgColor.alpha
            if alpha < 0.05 {
                next[.foregroundColor] = paper.isDarkBackground ? UIColor.white : UIColor(hex: "#1C1C1E")
            } else if alpha < 0.95 {
                next[.foregroundColor] = col.withAlphaComponent(1.0)
            }
        } else {
            next[.foregroundColor] = paper.isDarkBackground ? UIColor.white : UIColor(hex: "#1C1C1E")
        }
        return next
    }

    private func makeCheckboxPrefixAttributedString(checked: Bool, baseAttrs: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let normal = cleanUncheckedTypingAttributes(from: baseAttrs)
        var glyphAttrs = normal
        glyphAttrs[.foregroundColor] = UIColor.clear
        glyphAttrs[.inkCheckboxGlyph] = true
        let result = NSMutableAttributedString(string: checked ? "☑" : "☐", attributes: glyphAttrs)
        result.append(NSAttributedString(string: " ", attributes: normal))
        return result
    }

    func toggleListPrefix(_ kind: String) {
        unmarkText()
        let ns = text as NSString
        let para = ns.paragraphRange(for: selectedRange)
        let line = ns.substring(with: para)
        let savedOffset = max(0, selectedRange.location - para.location)

        if kind == "check" {
            if line.hasPrefix("☐ ") || line.hasPrefix("☑ ") {
                replaceParagraphPrefix(para: para, oldLen: 2, newPrefix: "", offset: savedOffset, restoreUncheckedBody: true)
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

    /// Handles pressing Return inside a checklist, bullet, or numbered list:
    /// - Empty list item -> removes prefix cleanly to exit the list.
    /// - Non-empty list item -> inserts newline + next list prefix (unchecked "☐ " for checklists!).
    /// Returns `false` if handled (so UIKit skips default newline insertion), `true` otherwise.
    func handleReturnKey(in range: NSRange) -> Bool {
        let ns = textStorage.string as NSString
        guard range.location <= ns.length else { return true }
        let para = ns.paragraphRange(for: NSRange(location: range.location, length: 0))
        let rawLine = ns.substring(with: para)
        let lineNoNewline = rawLine.hasSuffix("\n") ? String(rawLine.dropLast()) : rawLine

        let listKind: (prefixLen: Int, nextPrefix: String, isChecklist: Bool)? = {
            if lineNoNewline.hasPrefix("☐ ") || lineNoNewline.hasPrefix("☑ ") {
                return (2, "☐ ", true)
            }
            if lineNoNewline.hasPrefix("• ") {
                return (2, "• ", false)
            }
            if let numLen = numberedPrefixLength(lineNoNewline), let curNum = leadingNumber(lineNoNewline) {
                return (numLen, "\(curNum + 1). ", false)
            }
            return nil
        }()
        guard let list = listKind else { return true }

        // Caret before prefix -> allow normal newline
        if range.location < para.location + list.prefixLen {
            return true
        }

        let remainder = String(lineNoNewline.dropFirst(list.prefixLen)).trimmingCharacters(in: .whitespacesAndNewlines)
        let baseAttrs = cleanUncheckedTypingAttributes(
            from: range.location > para.location && range.location - 1 < textStorage.length
                ? textStorage.attributes(at: range.location - 1, effectiveRange: nil)
                : typingAttributes
        )

        if remainder.isEmpty && range.length == 0 {
            // Pressing Return on an empty list item exits the list cleanly.
            let delRange = NSRange(location: para.location, length: min(list.prefixLen, textStorage.length - para.location))
            textStorage.beginEditing()
            textStorage.deleteCharacters(in: delRange)
            textStorage.endEditing()
            typingAttributes = baseAttrs
            selectedRange = NSRange(location: para.location, length: 0)
            setNeedsDisplay()
            refresh?()
            return false
        }

        // Insert newline + next list item prefix
        let insertion = NSMutableAttributedString(string: "\n", attributes: baseAttrs)
        if list.isChecklist {
            insertion.append(makeCheckboxPrefixAttributedString(checked: false, baseAttrs: baseAttrs))
        } else {
            insertion.append(NSAttributedString(string: list.nextPrefix, attributes: baseAttrs))
        }
        textStorage.beginEditing()
        textStorage.replaceCharacters(in: range, with: insertion)
        textStorage.endEditing()
        let nextCaret = min(textStorage.length, range.location + insertion.length)
        typingAttributes = baseAttrs
        selectedRange = NSRange(location: nextCaret, length: 0)
        setNeedsDisplay()
        refresh?()
        return false
    }

    /// Cleanly removes an entire 2-char checklist prefix ("☐ " / "☑ ") on single Backspace instead of leaving an orphan glyph.
    func handleBackspaceKey(in range: NSRange) -> Bool {
        guard range.length == 1 else { return true }
        let ns = textStorage.string as NSString
        guard range.location < ns.length else { return true }
        let para = ns.paragraphRange(for: NSRange(location: range.location, length: 0))
        guard para.length >= 2 else { return true }
        let prefix = ns.substring(with: NSRange(location: para.location, length: 2))
        guard prefix == "☐ " || prefix == "☑ " else { return true }
        guard range.location == para.location || range.location == para.location + 1 else { return true }

        replaceParagraphPrefix(para: para, oldLen: 2, newPrefix: "", offset: 0, restoreUncheckedBody: true)
        return false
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

    private func replaceParagraphPrefix(para: NSRange, oldLen: Int, newPrefix: String, offset: Int, restoreUncheckedBody: Bool = false) {
        let replaceRange = NSRange(location: para.location, length: min(oldLen, para.length))
        let baseAttrs = cleanUncheckedTypingAttributes(
            from: para.location < textStorage.length
                ? textStorage.attributes(at: min(para.location + oldLen, max(para.location, textStorage.length - 1)), effectiveRange: nil)
                : typingAttributes
        )
        let replacement: NSAttributedString = (newPrefix == "☐ " || newPrefix == "☑ ")
            ? makeCheckboxPrefixAttributedString(checked: newPrefix == "☑ ", baseAttrs: baseAttrs)
            : NSAttributedString(string: newPrefix, attributes: baseAttrs)
        textStorage.beginEditing()
        textStorage.replaceCharacters(in: replaceRange, with: replacement)
        if restoreUncheckedBody {
            let nsAfter = textStorage.string as NSString
            if para.location < nsAfter.length {
                let updatedPara = nsAfter.paragraphRange(for: NSRange(location: para.location, length: 0))
                let snap = NSAttributedString(attributedString: textStorage.attributedSubstring(from: updatedPara))
                snap.enumerateAttributes(in: NSRange(location: 0, length: snap.length)) { attrs, sub, _ in
                    let absRange = NSRange(location: updatedPara.location + sub.location, length: sub.length)
                    self.textStorage.setAttributes(self.cleanUncheckedTypingAttributes(from: attrs), range: absRange)
                }
            }
        }
        textStorage.endEditing()
        let delta = replacement.length - replaceRange.length
        let minLoc = para.location + ((newPrefix == "☐ " || newPrefix == "☑ ") ? 2 : 0)
        let newLoc = max(minLoc, min(textStorage.length, para.location + offset + delta))
        typingAttributes = baseAttrs
        selectedRange = NSRange(location: newLoc, length: 0)
        setNeedsDisplay()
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
        normalizeCheckboxGlyphAttributes()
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
        func action(_ title: String, _ fn: @escaping (BoxEditor) -> Void) -> UIAction {
            UIAction(title: L10n(title)) { [weak self] _ in if let self { fn(self) } }
        }
        let fonts = ["系统字体", "PingFang SC", "Georgia", "Helvetica Neue", "Avenir Next", "Menlo", "Courier New"].map { face in
            action(face) { $0.setFontFace(face) }
        }
        let styles = (1...3).map { i -> UIMenu in
            let key = "box.font.\(i)"
            return UIMenu(title: L10nFormat("常用样式 %d", i), children: [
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
            UIMenu(title: L10n("字体"), children: fonts),
            UIMenu(title: L10n("常用样式"), children: styles),
            UIMenu(title: L10n("段落"), children: [
                action("左对齐") { $0.paragraph(.left) }, action("居中") { $0.paragraph(.center) }, action("右对齐") { $0.paragraph(.right) },
                action("增加缩进") { $0.paragraph(shift: 16) }, action("减少缩进") { $0.paragraph(shift: -16) }
            ]),
            action("朗读 / 停止") { $0.speak() }
        ])
    }
}
