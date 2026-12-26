import PDFKit
import SwiftUI

enum NightPaper {
    static let enabledKey = "nightPaper"
    static let grayKey = "nightPaperGray"
    static let defaultGray: Double = 0.18
    static let maxGray: Double = 0.32

    static var isEnabled: Bool {
        if let stored = UserDefaults.standard.object(forKey: enabledKey) as? Bool {
            return stored
        }
        return true
    }

    static var grayLevel: Double {
        let raw = UserDefaults.standard.object(forKey: grayKey) as? Double ?? defaultGray
        return min(max(raw, 0.0), maxGray)
    }

    /// Background luminance byte (0 = pure black, ~46 = soft charcoal, ~64 = FreeNotes charcoal, ~82 = light charcoal).
    static var floorByte: Int {
        Int((grayLevel * 255.0).rounded())
    }

    /// Foreground white luminance byte: softens glare proportionally as gray floor rises.
    static var ceilByte: Int {
        255 - (floorByte / 4)
    }

    static var clearColorWhite: Double {
        Double(floorByte) / 255.0
    }

    static var backgroundUIColor: UIColor {
        UIColor(white: CGFloat(floorByte) / 255.0, alpha: 1.0)
    }

    static var backgroundColor: Color {
        Color(uiColor: backgroundUIColor)
    }

    // Unified smart inversion (HSL lightness flip mapped into [floorByte, ceilByte])
    // preserving exact hue and chroma across strokes, text, UI swatches, and PDF bitmaps.
    static func hex(_ value: String) -> String {
        guard let n = Int(value.hasPrefix("#") ? String(value.dropFirst()) : value, radix: 16),
              (0...0xffffff).contains(n) else { return value }
        let r = n >> 16, g = (n >> 8) & 255, b = n & 255
        let hi = max(r, max(g, b)), lo = min(r, min(g, b))
        let f = floorByte
        let c = ceilByte
        let shift: Int
        if f == 0 && c == 255 {
            shift = 255 - hi - lo
        } else {
            let sum = hi + lo
            let targetSum = 2 * c - (sum * (c - f)) / 255
            shift = (targetSum - sum) / 2
        }
        let nr = max(0, min(255, r + shift))
        let ng = max(0, min(255, g + shift))
        let nb = max(0, min(255, b + shift))
        return String(format: "#%02X%02X%02X", nr, ng, nb)
    }

    static func stroke(_ input: InkStroke, _ enabled: Bool) -> InkStroke {
        guard enabled else { return input }
        var result = input
        result.colorHex = hex(input.colorHex)
        if let fill = input.shapeFillColorHex {
            result.shapeFillColorHex = hex(fill)
        }
        return result
    }

    static func page(_ input: PageContent, _ enabled: Bool) -> PageContent {
        guard enabled else { return input }
        var result = input
        for i in input.pdfMarkups.indices { result.pdfMarkups[i].colorHex = hex(input.pdfMarkups[i].colorHex) }
        result.strokes = input.strokes.map { stroke($0, true) }
        for i in input.texts.indices {
            result.texts[i].colorHex = hex(input.texts[i].colorHex)
            result.texts[i].runs = input.texts[i].runs?.map { run in
                var copy = run
                copy.color = hex(run.color)
                return copy
            }
        }
        return result
    }

    static func bitmap(_ w: Int, _ h: Int, draw: (CGContext) -> Void) -> CGImage? {
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
            let raw = ctx.data else { return nil }
        draw(ctx)
        // Fast 32-bit word scan: pure white & pure black (90%+ of PDF area) flip in 1 instruction (~10x faster!).
        let count = w * h
        let words = raw.assumingMemoryBound(to: UInt32.self)
        let fByte = floorByte
        let cByte = ceilByte
        let fU32 = UInt32(fByte)
        let cU32 = UInt32(cByte)
        // byteOrder32Big | premultipliedLast in little-endian memory: 0xAABBGGRR
        let whiteWord: UInt32 = 0xFFFFFFFF
        let blackWord: UInt32 = 0xFF000000
        let mappedWhite: UInt32 = 0xFF000000 | (fU32 << 16) | (fU32 << 8) | fU32
        let mappedBlack: UInt32 = 0xFF000000 | (cU32 << 16) | (cU32 << 8) | cU32
        let pureInvert = (fByte == 0 && cByte == 255)
        for idx in 0..<count {
            let word = words[idx]
            if word == whiteWord {
                words[idx] = mappedWhite
                continue
            }
            if word == blackWord {
                words[idx] = mappedBlack
                continue
            }
            let a = word >> 24
            if a == 0 { continue }
            let r = word & 0xFF
            let g = (word >> 8) & 0xFF
            let b = (word >> 16) & 0xFF
            // Smart inversion in premultiplied sRGB: smooth HSL lightness inversion
            // mapped into [floorByte, ceilByte], preserving exact hue and chroma.
            let ia = Int(a)
            let ir = min(ia, Int(r))
            let ig = min(ia, Int(g))
            let ib = min(ia, Int(b))
            let hi = max(ir, max(ig, ib))
            let lo = min(ir, min(ig, ib))
            let shift: Int
            if pureInvert {
                shift = ia - hi - lo
            } else if ia == 255 {
                let sum = hi + lo
                let targetSum = 2 * cByte - (sum * (cByte - fByte)) / 255
                shift = (targetSum - sum) / 2
            } else {
                let f = (fByte * ia + 127) / 255
                let c = (cByte * ia + 127) / 255
                let sum = hi + lo
                let targetSum = 2 * c - (sum * (c - f)) / ia
                shift = (targetSum - sum) / 2
            }
            let nr = UInt32(max(0, min(ia, ir + shift)))
            let ng = UInt32(max(0, min(ia, ig + shift)))
            let nb = UInt32(max(0, min(ia, ib + shift)))
            words[idx] = (a << 24) | (nb << 16) | (ng << 8) | nr
        }
        return ctx.makeImage()
    }

    private static let cache: NSCache<UIImage, UIImage> = {
        let cache = NSCache<UIImage, UIImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()
    private static var cachedFloor: Int = -1

    static func image(_ source: UIImage) -> UIImage {
        let floor = floorByte
        if cachedFloor != floor {
            cache.removeAllObjects()
            cachedFloor = floor
        }
        if let hit = cache.object(forKey: source) { return hit }
        guard let cg = source.cgImage, let out = bitmap(cg.width, cg.height, draw: {
            $0.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        }) else { return source }
        let result = UIImage(cgImage: out, scale: source.scale, orientation: source.imageOrientation)
        cache.setObject(result, forKey: source, cost: out.bytesPerRow * out.height)
        return result
    }
}

struct PaperPreview: View {
    @Environment(\.colorScheme) var scheme
    @AppStorage(NightPaper.enabledKey) var enabled = true
    @AppStorage(NightPaper.grayKey) var gray = NightPaper.defaultGray
    let source: UIImage
    var body: some View {
        let _ = gray
        Image(uiImage: enabled && scheme == .dark ? NightPaper.image(source) : source).resizable()
    }
}

private final class PaperTiles: CATiledLayer {
    override class func fadeDuration() -> CFTimeInterval { 0 }
}

final class NightPDF: UIView {
    override class var layerClass: AnyClass { PaperTiles.self }
    let source: CGPDFPage
    private let documentRef: CGPDFDocument?
    init(_ page: CGPDFPage, frame: CGRect) {
        source = page
        documentRef = page.document
        super.init(frame: frame)
        isUserInteractionEnabled = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backgroundColor = NightPaper.backgroundUIColor
        if let tiles = layer as? CATiledLayer {
            tiles.levelsOfDetail = 4
            tiles.levelsOfDetailBias = 5
            tiles.tileSize = CGSize(width: 512, height: 512)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func refreshGray() {
        backgroundColor = NightPaper.backgroundUIColor
        layer.contents = nil
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let target = UIGraphicsGetCurrentContext(), !rect.isEmpty else { return }
        let size = target.boundingBoxOfClipPath.intersection(rect)
        guard !size.isEmpty else { return }
        let factor = hypot(target.ctm.a, target.ctm.b)
        let w = Int(ceil(size.width * factor)), h = Int(ceil(size.height * factor))
        let pageRect = bounds
        guard let tile = NightPaper.bitmap(w, h, draw: { c in
            c.setFillColor(gray: 1, alpha: 1)
            c.fill(CGRect(x: 0, y: 0, width: w, height: h))
            c.scaleBy(x: CGFloat(w) / size.width, y: CGFloat(h) / size.height)
            c.translateBy(x: -size.minX, y: size.maxY - pageRect.height)
            c.concatenate(source.getDrawingTransform(.cropBox, rect: pageRect, rotate: 0, preserveAspectRatio: true))
            c.drawPDFPage(source)
        }) else { return }
        UIImage(cgImage: tile).draw(in: size)
    }
}
