import CoreGraphics
import Foundation
import ImageIO
import UIKit

/// On-device Notability-style Tile-Based Image-to-Ink Vectorizer (v6).
/// Designed for full-page A4 handwritten notes (150 / 300 / 600 DPI), dense Chinese/English text,
/// mathematical formulas with subscripts/superscripts, multi-color ink, and circuit diagrams.
///
/// Architecture:
/// 1. High-resolution source loading via `CGImageSource` (separating HD conversion asset from 1600px display thumbnail).
/// 2. Device-adaptive tiling (768–1024px tiles with 40–48px overlap) executed sequentially inside `autoreleasepool`
///    with scoped release of Sauvola integral images, Chamfer distance fields, and thinning buffers so peak RAM is O(tile²).
/// 3. Full v5 per-tile precision pipeline: Sauvola local thresholding + Chamfer distance + Zhang-Suen thinning
///    + 4px-lookback edge-visited graph + geometric straight-line fitting / chamfered corner sharpening / H-V alignment
///    + Pass B coverage-aware solid fill recovery (junction dots & filled arrowheads) + Pass C micro-protrusion recovery (`f` crossbar).
/// 4. Exact Liang-Barsky core-box ownership clipping + cross-tile seam endpoint stitching (color, width & tangent consistent)
///    so long straight lines crossing tile seams merge seamlessly with zero duplicates or edge ghosting.
/// 5. No fixed 4,500-stroke hard cap — supports 20,000–50,000+ strokes per page without silent truncation.
enum ImageToInkConverter {

    struct Options {
        /// Maximum target working dimension (longest side in pixels).
        /// Low-res images (< 2000px) are upscaled up to 2x (capped at 3200px) so tiny glyphs stay crisp;
        /// high-res 300–600 DPI A4 scans preserve native detail up to `maxWorkingDimension` (5000px).
        var maxWorkingDimension: Int = 5000
        /// Optional explicit tile size; nil chooses 768 / 896 / 1024px automatically from device physical RAM.
        var tileSize: Int? = nil
        /// Optional overlap band width between adjacent tiles; nil chooses 40 / 48px automatically.
        var tileOverlap: Int? = nil
        /// Optional stroke limit; nil disables truncation completely (recommended for full-page A4 notes).
        var maxStrokes: Int? = nil
        /// Douglas-Peucker simplification tolerance in working-bitmap pixels.
        var simplifyEpsilon: Double = 0.65

        var resolvedTileConfig: (size: Int, overlap: Int) {
            let gib = ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)
            let defaultSize: Int
            let defaultOverlap: Int
            if gib >= 6 {
                defaultSize = 1024; defaultOverlap = 48
            } else if gib >= 4 {
                defaultSize = 896; defaultOverlap = 48
            } else {
                defaultSize = 768; defaultOverlap = 40
            }
            let sz = max(512, min(1280, tileSize ?? defaultSize))
            let ov = max(24, min(96, tileOverlap ?? defaultOverlap))
            return (sz, ov)
        }
    }

    struct ConversionResult {
        let strokes: [InkStroke]
        let totalCandidateCount: Int
        let wasTruncated: Bool
        let wasCancelled: Bool
        let tileCount: Int
        let workingSize: CGSize

        var completenessPercent: Int {
            guard totalCandidateCount > 0 else { return 100 }
            return min(100, max(1, Int(round(Double(strokes.count) / Double(totalCandidateCount) * 100.0))))
        }

        static let empty = ConversionResult(strokes: [], totalCandidateCount: 0, wasTruncated: false, wasCancelled: false, tileCount: 0, workingSize: .zero)
        static let cancelled = ConversionResult(strokes: [], totalCandidateCount: 0, wasTruncated: false, wasCancelled: true, tileCount: 0, workingSize: .zero)
    }

    /// Convenience wrapper returning only the converted strokes.
    static func convert(_ annotation: ImageAnnotation, sourceImageURL: URL? = nil, options: Options = Options()) -> [InkStroke] {
        convertDetailed(annotation, sourceImageURL: sourceImageURL, options: options).strokes
    }

    /// Runs synchronously on the caller's background queue with cooperative cancellation and progress callbacks.
    static func convertDetailed(
        _ annotation: ImageAnnotation,
        sourceImageURL: URL? = nil,
        options: Options = Options(),
        isCancelled: () -> Bool = { false },
        onProgress: ((Double) -> Void)? = nil
    ) -> ConversionResult {
        guard !isCancelled() else { return .cancelled }
        guard annotation.width > 1, annotation.height > 1 else { return .empty }

        // 1. Load highest-resolution source image (HD sidecar file when available, fallback to embedded thumbnail).
        guard let fullCGImage = loadSourceCGImage(for: annotation, sourceImageURL: sourceImageURL) else {
            return .empty
        }
        guard !isCancelled() else { return .cancelled }

        let activeCrop = annotation.cropRect?.clamped() ?? .full
        let croppedSource: CGImage
        if !activeCrop.isFull {
            let fullBounds = CGRect(x: 0, y: 0, width: fullCGImage.width, height: fullCGImage.height)
            let pixelRect = CGRect(
                x: floor(activeCrop.x * Double(fullCGImage.width)),
                y: floor(activeCrop.y * Double(fullCGImage.height)),
                width: max(1, round(activeCrop.width * Double(fullCGImage.width))),
                height: max(1, round(activeCrop.height * Double(fullCGImage.height)))
            ).intersection(fullBounds)
            croppedSource = (!pixelRect.isEmpty ? fullCGImage.cropping(to: pixelRect) : nil) ?? fullCGImage
        } else {
            croppedSource = fullCGImage
        }

        // 2. Determine target working resolution (upscale low-res up to 2x; preserve HD 300–600 DPI up to 5000px).
        let srcW = Double(max(32, croppedSource.width))
        let srcH = Double(max(32, croppedSource.height))
        let aspect = max(0.05, min(20.0, annotation.width / max(annotation.height, 0.001)))
        let srcMax = max(srcW, srcH)
        let targetMax: Double
        if srcMax < 2000.0 {
            targetMax = min(Double(max(128, min(3200, options.maxWorkingDimension))), srcMax * 2.0)
        } else {
            targetMax = min(Double(max(128, options.maxWorkingDimension)), srcMax)
        }
        let workW: Int
        let workH: Int
        if aspect >= 1.0 {
            workW = max(32, Int(round(targetMax)))
            workH = max(32, Int(round(targetMax / aspect)))
        } else {
            workH = max(32, Int(round(targetMax)))
            workW = max(32, Int(round(targetMax * aspect)))
        }

        // 3. Detect global dark-background polarity once on a tiny 96x96 thumbnail for cross-tile consistency.
        let isDarkBackground = detectDarkBackground(croppedSource)
        guard !isCancelled() else { return .cancelled }

        // 4. Plan adaptive tile grid (768–1024px tiles with 40–48px overlap).
        let (tileSize, overlap) = options.resolvedTileConfig
        let step = max(64, tileSize - overlap)

        var xStarts = [Int]()
        if workW <= tileSize {
            xStarts = [0]
        } else {
            var x = 0
            while x < workW {
                xStarts.append(x)
                if x + tileSize >= workW { break }
                x += step
            }
        }
        var yStarts = [Int]()
        if workH <= tileSize {
            yStarts = [0]
        } else {
            var y = 0
            while y < workH {
                yStarts.append(y)
                if y + tileSize >= workH { break }
                y += step
            }
        }

        var seamXs = [Double]()
        if xStarts.count > 1 {
            for i in 1..<xStarts.count {
                seamXs.append(Double(xStarts[i]) + Double(overlap) * 0.5)
            }
        }
        var seamYs = [Double]()
        if yStarts.count > 1 {
            for j in 1..<yStarts.count {
                seamYs.append(Double(yStarts[j]) + Double(overlap) * 0.5)
            }
        }

        let totalTiles = xStarts.count * yStarts.count
        var mergedPieces = [GlobalStrokePiece]()
        mergedPieces.reserveCapacity(totalTiles * 512)

        // 5. Execute tiles sequentially inside autoreleasepool so per-tile buffers free immediately.
        var completedTiles = 0
        for (tyIdx, ty) in yStarts.enumerated() {
            let th = min(tileSize, workH - ty)
            let coreY0: Double = tyIdx == 0 ? 0.0 : (Double(ty) + Double(overlap) * 0.5)
            let coreY1: Double = tyIdx == yStarts.count - 1 ? Double(workH) : (Double(yStarts[tyIdx + 1]) + Double(overlap) * 0.5)

            for (txIdx, tx) in xStarts.enumerated() {
                if isCancelled() { return .cancelled }
                let tw = min(tileSize, workW - tx)
                let coreX0: Double = txIdx == 0 ? 0.0 : (Double(tx) + Double(overlap) * 0.5)
                let coreX1: Double = txIdx == xStarts.count - 1 ? Double(workW) : (Double(xStarts[txIdx + 1]) + Double(overlap) * 0.5)

                let tilePieces: [GlobalStrokePiece]? = autoreleasepool {
                    processTile(
                        sourceImage: croppedSource,
                        annotation: annotation,
                        activeCrop: activeCrop,
                        workW: workW,
                        workH: workH,
                        tileX: tx,
                        tileY: ty,
                        tileW: tw,
                        tileH: th,
                        coreRect: CGRect(x: coreX0, y: coreY0, width: max(1, coreX1 - coreX0), height: max(1, coreY1 - coreY0)),
                        isDarkBackground: isDarkBackground,
                        simplifyEpsilon: options.simplifyEpsilon,
                        isCancelled: isCancelled
                    )
                }
                guard let pieces = tilePieces else { return .cancelled }
                mergedPieces.append(contentsOf: pieces)

                completedTiles += 1
                onProgress?(Double(completedTiles) / Double(max(1, totalTiles)) * 0.92)
            }
        }

        guard !isCancelled() else { return .cancelled }
        guard !mergedPieces.isEmpty else {
            onProgress?(1.0)
            return .empty
        }

        // 6. Cross-tile seam stitching & overlap deduplication.
        if totalTiles > 1 {
            mergedPieces = stitchAcrossSeams(mergedPieces, seamXs: seamXs, seamYs: seamYs)
        }
        guard !isCancelled() else { return .cancelled }

        // 6b. Perceptual palette clustering & width quantization so JPEG noise never creates
        // hundreds of 1-LSB-apart colors that defeat CoreGraphics & Metal stroke batching.
        clusterAndOrderInkPieces(&mergedPieces, avgWorldScale: (annotation.width / Double(workW) + annotation.height / Double(workH)) * 0.5)
        guard !isCancelled() else { return .cancelled }

        // 7. Convert merged global working-pixel strokes to exact world-space InkStrokes.
        let worldScaleX = annotation.width / Double(workW)
        let worldScaleY = annotation.height / Double(workH)
        let avgWorldScale = (worldScaleX + worldScaleY) * 0.5
        let angle = annotation.rotation ?? 0
        let cosA = cos(angle)
        let sinA = sin(angle)

        let totalCandidates = mergedPieces.count
        var wasTruncated = false
        if let maxCap = options.maxStrokes, totalCandidates > maxCap {
            wasTruncated = true
            mergedPieces.sort { $0.score > $1.score }
            mergedPieces = Array(mergedPieces.prefix(maxCap))
        }

        var strokes = [InkStroke]()
        strokes.reserveCapacity(mergedPieces.count)

        for piece in mergedPieces {
            guard piece.points.count >= 2 else { continue }
            let rawWidth = BrushMath.clamp(piece.widthPx * avgWorldScale, 0.45, 24.0)
            let worldWidth = max(0.45, min(24.0, (rawWidth * 4.0).rounded() / 4.0))
            var inkPoints = [InkPoint]()
            inkPoints.reserveCapacity(piece.points.count)
            for (i, pt) in piece.points.enumerated() {
                let lx = Double(pt.x) * worldScaleX
                let ly = Double(pt.y) * worldScaleY
                let wx = annotation.x + lx * cosA - ly * sinA
                let wy = annotation.y + lx * sinA + ly * cosA
                inkPoints.append(InkPoint(
                    x: wx,
                    y: wy,
                    pressure: 0.5,
                    altitude: .pi / 2,
                    azimuth: 0,
                    time: Double(i) * 0.004
                ))
            }
            // inkVersion: 12 uses StrokeRenderer's batched uniform-ballpoint fast path (no per-stroke ribbon cache thrashing).
            strokes.append(InkStroke(
                tool: .ballpoint,
                colorHex: piece.colorHex,
                baseWidth: worldWidth,
                pressureSensitivity: 0.0,
                nibAngleDegrees: nil,
                followsPencil: false,
                tipSharpness: 0.2,
                velocityThinning: false,
                points: inkPoints,
                layerID: annotation.layerID,
                tiltShading: false,
                minWidthFactor: 1.0,
                lineStyle: .uniform,
                inkVersion: 12
            ))
        }

        onProgress?(1.0)
        return ConversionResult(
            strokes: strokes,
            totalCandidateCount: totalCandidates,
            wasTruncated: wasTruncated,
            wasCancelled: false,
            tileCount: totalTiles,
            workingSize: CGSize(width: workW, height: workH)
        )
    }

    // MARK: - Internal Models

    private struct RGBSample {
        let r: Int
        let g: Int
        let b: Int
        var hex: String { String(format: "#%02X%02X%02X", r, g, b) }
        var luma: Double { 0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b) }
        var isNeutral: Bool {
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            return maxC == 0 || Double(maxC - minC) / Double(maxC) < 0.22
        }
    }

    private static func clusterAndOrderInkPieces(_ pieces: inout [GlobalStrokePiece], avgWorldScale: Double) {
        guard !pieces.isEmpty else { return }

        struct Cluster {
            var sumR: Double
            var sumG: Double
            var sumB: Double
            var weight: Double
            var anchor: RGBSample
            var snapped: RGBSample
        }

        // Seed clusters with highest-score (longest/thickest) strokes first so dominant ink colors win.
        let rankedIndices = pieces.indices.sorted { pieces[$0].score > pieces[$1].score }
        var clusters = [Cluster]()
        clusters.reserveCapacity(24)
        var assignedCluster = [Int](repeating: 0, count: pieces.count)

        let maxDistSq = 22.0 * 22.0
        for idx in rankedIndices {
            let rgb = pieces[idx].rgb
            let w = max(1.0, pieces[idx].score)
            let neutral = rgb.isNeutral
            var bestC = -1
            var bestD2 = maxDistSq
            for cIdx in clusters.indices {
                let c = clusters[cIdx].anchor
                if c.isNeutral != neutral && clusters.count < 32 { continue }
                let dr = Double(rgb.r - c.r)
                let dg = Double(rgb.g - c.g)
                let db = Double(rgb.b - c.b)
                let d2 = dr * dr + dg * dg + db * db
                if d2 <= bestD2 {
                    bestD2 = d2
                    bestC = cIdx
                }
            }
            if bestC >= 0 {
                clusters[bestC].sumR += Double(rgb.r) * w
                clusters[bestC].sumG += Double(rgb.g) * w
                clusters[bestC].sumB += Double(rgb.b) * w
                clusters[bestC].weight += w
                assignedCluster[idx] = bestC
            } else if clusters.count < 48 {
                let cIdx = clusters.count
                clusters.append(Cluster(
                    sumR: Double(rgb.r) * w,
                    sumG: Double(rgb.g) * w,
                    sumB: Double(rgb.b) * w,
                    weight: w,
                    anchor: rgb,
                    snapped: rgb
                ))
                assignedCluster[idx] = cIdx
            } else {
                // Fallback: snap to closest existing cluster if >48 distinct palettes appear.
                var nearest = 0
                var minD2 = Double.greatestFiniteMagnitude
                for cIdx in clusters.indices {
                    let c = clusters[cIdx].anchor
                    let dr = Double(rgb.r - c.r), dg = Double(rgb.g - c.g), db = Double(rgb.b - c.b)
                    let d2 = dr * dr + dg * dg + db * db
                    if d2 < minD2 { minD2 = d2; nearest = cIdx }
                }
                assignedCluster[idx] = nearest
            }
        }

        for cIdx in clusters.indices {
            let w = max(1.0, clusters[cIdx].weight)
            let r = max(0, min(255, Int((clusters[cIdx].sumR / w).rounded())))
            let g = max(0, min(255, Int((clusters[cIdx].sumG / w).rounded())))
            let b = max(0, min(255, Int((clusters[cIdx].sumB / w).rounded())))
            clusters[cIdx].snapped = RGBSample(r: r, g: g, b: b)
        }

        for idx in pieces.indices {
            pieces[idx].rgb = clusters[assignedCluster[idx]].snapped
        }

        // Order strokes cleanly by (descending luma -> colorHex -> quantized world width)
        // so dark text renders on top of lighter colors and CoreGraphics/Metal batch strokes contiguously.
        let scale = max(0.01, avgWorldScale)
        pieces.sort { a, b in
            if a.rgb.r != b.rgb.r || a.rgb.g != b.rgb.g || a.rgb.b != b.rgb.b {
                let la = a.rgb.luma, lb = b.rgb.luma
                if abs(la - lb) > 0.5 { return la > lb }
                return a.colorHex < b.colorHex
            }
            let wa = (BrushMath.clamp(a.widthPx * scale, 0.45, 24.0) * 4.0).rounded()
            let wb = (BrushMath.clamp(b.widthPx * scale, 0.45, 24.0) * 4.0).rounded()
            return wa < wb
        }
    }

    private struct GlobalStrokePiece {
        var points: [CGPoint]
        var widthPx: Double
        var rgb: RGBSample
        var score: Double
        var isDot: Bool
        var colorHex: String { rgb.hex }
    }

    // MARK: - Source Image Loading & Global Polarity

    private static func loadSourceCGImage(for annotation: ImageAnnotation, sourceImageURL: URL?) -> CGImage? {
        if let url = sourceImageURL, FileManager.default.fileExists(atPath: url.path) {
            let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            if let imgSrc = CGImageSourceCreateWithURL(url as CFURL, sourceOpts as CFDictionary) {
                let createOpts: [CFString: Any] = [
                    kCGImageSourceShouldCacheImmediately: false,
                    kCGImageSourceShouldCache: false
                ]
                if let cg = CGImageSourceCreateImageAtIndex(imgSrc, 0, createOpts as CFDictionary) {
                    return cg
                }
            }
            if let ui = UIImage(contentsOfFile: url.path)?.cgImage {
                return ui
            }
        }
        return StrokeRenderer.uiImage(for: annotation)?.cgImage
    }

    private static func detectDarkBackground(_ image: CGImage) -> Bool {
        let side = 96
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok: Bool = rgba.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(data: base, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: colorSpace, bitmapInfo: bitmapInfo) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard ok else { return false }
        var sum = 0.0
        var cnt = 0
        for i in 0..<(side * side) {
            let off = i * 4
            let a = rgba[off + 3]
            if a < 40 { continue }
            let sc = a == 255 ? 1.0 : (255.0 / Double(a))
            let l = 0.299 * min(255.0, Double(rgba[off]) * sc)
                  + 0.587 * min(255.0, Double(rgba[off + 1]) * sc)
                  + 0.114 * min(255.0, Double(rgba[off + 2]) * sc)
            sum += l
            cnt += 1
        }
        guard cnt > 16 else { return false }
        return (sum / Double(cnt)) < 115.0
    }

    // MARK: - Single Tile Vectorizer (Full v5 Pipeline + Core-Box Clipping)

    private static func processTile(
        sourceImage: CGImage,
        annotation: ImageAnnotation,
        activeCrop: NormalizedCropRect,
        workW: Int,
        workH: Int,
        tileX: Int,
        tileY: Int,
        tileW: Int,
        tileH: Int,
        coreRect: CGRect,
        isDarkBackground: Bool,
        simplifyEpsilon: Double,
        isCancelled: () -> Bool
    ) -> [GlobalStrokePiece]? {
        guard !isCancelled() else { return nil }
        let bw = tileW
        let bh = tileH
        let pixelCount = bw * bh
        var rgba = [UInt8](repeating: 0, count: pixelCount * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let rendered: Bool = rgba.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(data: base, width: bw, height: bh, bitsPerComponent: 8,
                                      bytesPerRow: bw * 4, space: colorSpace, bitmapInfo: bitmapInfo) else {
                return false
            }
            ctx.clear(CGRect(x: 0, y: 0, width: bw, height: bh))
            // Map global working coordinates (0..workW, 0..workH) top-left into this tile's (tileX..tileX+bw, tileY..tileY+bh).
            ctx.translateBy(x: 0, y: CGFloat(bh))
            ctx.scaleBy(x: 1, y: -1)
            ctx.translateBy(x: -CGFloat(tileX), y: -CGFloat(tileY))

            let fullW = CGFloat(workW)
            let fullH = CGFloat(workH)
            ctx.translateBy(x: fullW * 0.5, y: fullH * 0.5)
            ctx.scaleBy(x: annotation.mirroredX == true ? -1 : 1,
                        y: annotation.mirroredY == true ? 1 : -1)

            if let mask = annotation.cropMaskPoints, mask.count >= 3 {
                let cw = max(activeCrop.width, 0.0001)
                let ch = max(activeCrop.height, 0.0001)
                let localPts: [CGPoint] = mask.map { pt in
                    let u = (pt.x - activeCrop.x) / cw
                    let v = (pt.y - activeCrop.y) / ch
                    return CGPoint(x: (u - 0.5) * fullW, y: (0.5 - v) * fullH)
                }
                let maskPath = StrokeRenderer.smoothClosedCropPath(localPts)
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                ctx.addPath(maskPath)
                ctx.clip()
            }

            ctx.interpolationQuality = .high
            ctx.draw(sourceImage, in: CGRect(x: -fullW * 0.5, y: -fullH * 0.5, width: fullW, height: fullH))
            return true
        }
        guard rendered else { return [] }
        guard !isCancelled() else { return nil }

        // Scoped Sauvola adaptive thresholding so integral buffers free immediately after binarization.
        let binarizeResult: (fg: [UInt8], fgCount: Int)? = {
            var lum = [Float](repeating: 255, count: pixelCount)
            var valid = [UInt8](repeating: 0, count: pixelCount)
            var validCount = 0

            for idx in 0..<pixelCount {
                let off = idx * 4
                let a = rgba[off + 3]
                if a < 40 { continue }
                valid[idx] = 1
                let scale: Float = a == 255 ? 1.0 : (255.0 / Float(a))
                let r = min(255.0, Float(rgba[off]) * scale)
                let g = min(255.0, Float(rgba[off + 1]) * scale)
                let b = min(255.0, Float(rgba[off + 2]) * scale)
                let l = 0.299 * r + 0.587 * g + 0.114 * b
                lum[idx] = isDarkBackground ? (255.0 - l) : l
                validCount += 1
            }
            guard validCount > 64 else { return nil }

            let strideI = bw + 1
            var integral = [Double](repeating: 0, count: (bh + 1) * strideI)
            var integralSq = [Double](repeating: 0, count: (bh + 1) * strideI)
            var validIntegral = [Int32](repeating: 0, count: (bh + 1) * strideI)

            for y in 0..<bh {
                var rowSum = 0.0
                var rowSq = 0.0
                var rowValid: Int32 = 0
                let rowBase = y * bw
                let curRow = (y + 1) * strideI
                let prevRow = y * strideI
                for x in 0..<bw {
                    let idx = rowBase + x
                    if valid[idx] == 1 {
                        let v = Double(lum[idx])
                        rowSum += v
                        rowSq += v * v
                        rowValid += 1
                    }
                    integral[curRow + x + 1] = integral[prevRow + x + 1] + rowSum
                    integralSq[curRow + x + 1] = integralSq[prevRow + x + 1] + rowSq
                    validIntegral[curRow + x + 1] = validIntegral[prevRow + x + 1] + rowValid
                }
            }

            let radius = max(14, min(36, min(bw, bh) / 22))
            var fgLocal = [UInt8](repeating: 0, count: pixelCount)
            var countLocal = 0

            for y in 0..<bh {
                let y0 = max(0, y - radius)
                let y1 = min(bh - 1, y + radius)
                let r0 = y0 * strideI
                let r1 = (y1 + 1) * strideI
                let rowBase = y * bw
                for x in 0..<bw {
                    let idx = rowBase + x
                    if valid[idx] == 0 { continue }
                    let x0 = max(0, x - radius)
                    let x1 = min(bw - 1, x + radius)
                    let cnt = validIntegral[r1 + x1 + 1] - validIntegral[r0 + x1 + 1]
                            - validIntegral[r1 + x0] + validIntegral[r0 + x0]
                    guard cnt > 0 else { continue }
                    let sum = integral[r1 + x1 + 1] - integral[r0 + x1 + 1]
                            - integral[r1 + x0] + integral[r0 + x0]
                    let sumSq = integralSq[r1 + x1 + 1] - integralSq[r0 + x1 + 1]
                              - integralSq[r1 + x0] + integralSq[r0 + x0]
                    let localMean = sum / Double(cnt)
                    let localVar = max(0.0, sumSq / Double(cnt) - localMean * localMean)
                    let localStd = sqrt(localVar)
                    let sauvolaT = localMean * (1.0 + 0.22 * (localStd / 128.0 - 1.0))
                    let pixelL = Double(lum[idx])
                    if pixelL < sauvolaT && (localMean - pixelL) >= 15.0 {
                        fgLocal[idx] = 1
                        countLocal += 1
                    }
                }
            }
            return (fgLocal, countLocal)
        }()
        guard let bin = binarizeResult, bin.fgCount >= 4 else { return [] }
        guard !isCancelled() else { return nil }
        var fg = bin.fg
        removeTinyComponents(&fg, bw: bw, bh: bh, minPixels: 4)

        // Two-pass Chamfer distance transform.
        let infDist: Float = 1e6
        var dist = [Float](repeating: 0, count: pixelCount)
        for i in 0..<pixelCount where fg[i] == 1 { dist[i] = infDist }
        for y in 0..<bh {
            let row = y * bw
            for x in 0..<bw {
                let idx = row + x
                if fg[idx] == 0 { continue }
                var d = dist[idx]
                if x == 0 || y == 0 || x == bw - 1 || y == bh - 1 {
                    d = 1.0
                } else {
                    d = min(d, dist[idx - 1] + 1.0)
                    d = min(d, dist[idx - bw] + 1.0)
                    d = min(d, dist[idx - bw - 1] + 1.414)
                    d = min(d, dist[idx - bw + 1] + 1.414)
                }
                dist[idx] = d
            }
        }
        for y in stride(from: bh - 2, through: 1, by: -1) {
            let row = y * bw
            for x in stride(from: bw - 2, through: 1, by: -1) {
                let idx = row + x
                if fg[idx] == 0 { continue }
                var d = dist[idx]
                d = min(d, dist[idx + 1] + 1.0)
                d = min(d, dist[idx + bw] + 1.0)
                d = min(d, dist[idx + bw + 1] + 1.414)
                d = min(d, dist[idx + bw - 1] + 1.414)
                dist[idx] = d
            }
        }

        // Zhang-Suen morphological thinning.
        var skel = fg
        var toRemove = [Int]()
        toRemove.reserveCapacity(4096)
        for _ in 0..<40 {
            if isCancelled() { return nil }
            var changed = false
            for step in 0..<2 {
                toRemove.removeAll(keepingCapacity: true)
                for y in 1..<(bh - 1) {
                    let row = y * bw
                    for x in 1..<(bw - 1) {
                        let idx = row + x
                        if skel[idx] == 0 { continue }
                        let p2 = skel[idx - bw]
                        let p3 = skel[idx - bw + 1]
                        let p4 = skel[idx + 1]
                        let p5 = skel[idx + bw + 1]
                        let p6 = skel[idx + bw]
                        let p7 = skel[idx + bw - 1]
                        let p8 = skel[idx - 1]
                        let p9 = skel[idx - bw - 1]

                        let b = Int(p2) + Int(p3) + Int(p4) + Int(p5) + Int(p6) + Int(p7) + Int(p8) + Int(p9)
                        if b < 2 || b > 6 { continue }

                        var a = 0
                        if p2 == 0 && p3 == 1 { a += 1 }
                        if p3 == 0 && p4 == 1 { a += 1 }
                        if p4 == 0 && p5 == 1 { a += 1 }
                        if p5 == 0 && p6 == 1 { a += 1 }
                        if p6 == 0 && p7 == 1 { a += 1 }
                        if p7 == 0 && p8 == 1 { a += 1 }
                        if p8 == 0 && p9 == 1 { a += 1 }
                        if p9 == 0 && p2 == 1 { a += 1 }
                        if a != 1 { continue }

                        if step == 0 {
                            if (p2 & p4 & p6) == 0 && (p4 & p6 & p8) == 0 { toRemove.append(idx) }
                        } else {
                            if (p2 & p4 & p8) == 0 && (p2 & p6 & p8) == 0 { toRemove.append(idx) }
                        }
                    }
                }
                if !toRemove.isEmpty {
                    changed = true
                    for idx in toRemove { skel[idx] = 0 }
                }
            }
            if !changed { break }
        }
        guard !isCancelled() else { return nil }

        // Edge-visited skeleton graph construction & 4px-lookback collinear tracing.
        let diagSpecs: [(Int, Int, Int, Int)] = [(1, 1, 0, 1), (-1, 1, 2, 1), (-1, -1, 2, 3), (1, -1, 0, 3)]
        var adj = [Int: [Int]]()
        var orderedNodes = [Int]()
        orderedNodes.reserveCapacity(8192)

        for y in 0..<bh {
            let row = y * bw
            for x in 0..<bw {
                let u = row + x
                if skel[u] == 0 { continue }
                var nbs = [Int]()
                nbs.reserveCapacity(4)
                var has4 = (false, false, false, false)
                if x + 1 < bw && skel[u + 1] == 1 { has4.0 = true; nbs.append(u + 1) }
                if y + 1 < bh && skel[u + bw] == 1 { has4.1 = true; nbs.append(u + bw) }
                if x > 0 && skel[u - 1] == 1 { has4.2 = true; nbs.append(u - 1) }
                if y > 0 && skel[u - bw] == 1 { has4.3 = true; nbs.append(u - bw) }

                let hArr = [has4.0, has4.1, has4.2, has4.3]
                for (ddx, ddy, f1, f2) in diagSpecs {
                    if hArr[f1] || hArr[f2] { continue }
                    let nx = x + ddx
                    let ny = y + ddy
                    if nx >= 0 && nx < bw && ny >= 0 && ny < bh {
                        let v = ny * bw + nx
                        if skel[v] == 1 { nbs.append(v) }
                    }
                }
                if !nbs.isEmpty {
                    adj[u] = nbs
                    orderedNodes.append(u)
                }
            }
        }
        guard !orderedNodes.isEmpty else { return [] }

        @inline(__always)
        func edgeKey(_ u: Int, _ v: Int) -> UInt64 {
            let a = UInt64(min(u, v))
            let b = UInt64(max(u, v))
            return (a << 32) | b
        }

        var visitedEdges = Set<UInt64>()
        visitedEdges.reserveCapacity(orderedNodes.count * 2)

        func traceFromEdge(_ u: Int, _ v: Int) -> [Int] {
            var path = [u, v]
            visitedEdges.insert(edgeKey(u, v))
            var curr = v
            while true {
                let cx = curr % bw
                let cy = curr / bw
                let lbIdx = max(0, path.count - 5)
                let px = path[lbIdx] % bw
                let py = path[lbIdx] / bw
                let inDX = Double(cx - px)
                let inDY = Double(cy - py)
                let inLen = hypot(inDX, inDY)

                let nbs = adj[curr] ?? []
                var bestNext = -1
                var bestCos = -2.0
                for nb in nbs {
                    if visitedEdges.contains(edgeKey(curr, nb)) { continue }
                    let odx = Double((nb % bw) - cx)
                    let ody = Double((nb / bw) - cy)
                    let olen = hypot(odx, ody)
                    let cosA = (inLen > 0 && olen > 0) ? (inDX * odx + inDY * ody) / (inLen * olen) : 0.0
                    if cosA > bestCos {
                        bestCos = cosA
                        bestNext = nb
                    }
                }
                guard bestNext >= 0 else { break }
                if nbs.count >= 3 && bestCos < 0.35 { break }
                visitedEdges.insert(edgeKey(curr, bestNext))
                path.append(bestNext)
                curr = bestNext
                if path.count > 6000 { break }
            }
            return path
        }

        var rawPaths = [[Int]]()
        for u in orderedNodes {
            guard let nbs = adj[u], nbs.count == 1 else { continue }
            let v = nbs[0]
            if !visitedEdges.contains(edgeKey(u, v)) { rawPaths.append(traceFromEdge(u, v)) }
        }
        for u in orderedNodes {
            guard let nbs = adj[u], nbs.count >= 3 else { continue }
            for v in nbs where !visitedEdges.contains(edgeKey(u, v)) { rawPaths.append(traceFromEdge(u, v)) }
        }
        for u in orderedNodes {
            guard let nbs = adj[u] else { continue }
            for v in nbs where !visitedEdges.contains(edgeKey(u, v)) { rawPaths.append(traceFromEdge(u, v)) }
        }

        var outPieces = [GlobalStrokePiece]()
        outPieces.reserveCapacity(rawPaths.count + 64)
        var covered = [UInt8](repeating: 0, count: pixelCount)
        let ox = Double(tileX)
        let oy = Double(tileY)

        func emitLocalPolyline(_ localPts: [CGPoint], widthPx: Double, rgb: RGBSample, score: Double, isDot: Bool = false) {
            guard localPts.count >= 2 else { return }
            stampPolylineCoverage(localPts, radiusPx: max(0.8, widthPx * 0.5), covered: &covered, bw: bw, bh: bh)
            let globalPts = localPts.map { CGPoint(x: Double($0.x) + ox, y: Double($0.y) + oy) }
            if isDot {
                // Own dots strictly by center inside coreRect so they are never duplicated across overlap bands.
                if coreRect.contains(globalPts[0]) {
                    outPieces.append(GlobalStrokePiece(points: globalPts, widthPx: widthPx, rgb: rgb, score: score, isDot: true))
                }
                return
            }
            let clippedRuns = clipPolylineToRect(globalPts, rect: coreRect)
            for run in clippedRuns where run.count >= 2 {
                outPieces.append(GlobalStrokePiece(points: run, widthPx: widthPx, rgb: rgb, score: score, isDot: false))
            }
        }

        // Pass A: Skeleton strokes with geometric straightening & corner sharpening.
        for raw in rawPaths {
            guard raw.count >= 2 else { continue }
            var pixPts = raw.map { CGPoint(x: Double($0 % bw) + 0.5, y: Double($0 / bw) + 0.5) }
            var pixLen = 0.0
            for i in 1..<pixPts.count {
                pixLen += hypot(Double(pixPts[i].x - pixPts[i - 1].x), Double(pixPts[i].y - pixPts[i - 1].y))
            }
            var radii = [Float]()
            radii.reserveCapacity(raw.count)
            for idx in raw {
                let d = dist[idx]
                if d > 0 && d < infDist { radii.append(d) }
            }
            radii.sort()
            let medianRadius: Double = radii.isEmpty ? 1.0 : Double(radii[radii.count / 2])
            let widthPx = BrushMath.clamp(medianRadius * 1.48, 1.1, 28.0)
            let rgb = sampleStrokeRGB(indices: raw, rgba: rgba, isDarkBackground: isDarkBackground)

            pixPts = douglasPeucker(pixPts, epsilon: simplifyEpsilon)
            pixPts = straightenAndSharpen(pixPts, fg: fg, bw: bw, bh: bh)
            emitLocalPolyline(pixPts, widthPx: widthPx, rgb: rgb, score: pixLen * max(1.0, medianRadius))
        }
        guard !isCancelled() else { return nil }

        // Pass B: Coverage-aware solid fill recovery (circular junction dots & filled arrowheads/shapes).
        var uncovDeep = [UInt8](repeating: 0, count: pixelCount)
        var uncovDeepCount = 0
        for i in 0..<pixelCount {
            if fg[i] == 1 && covered[i] == 0 && dist[i] >= 2.0 {
                uncovDeep[i] = 1
                uncovDeepCount += 1
            }
        }
        if uncovDeepCount >= 32 {
            let seedDilated = dilateMasked(uncovDeep, mask: fg, bw: bw, bh: bh, iterations: 4)
            let bulgeComps = connectedComponents(seedDilated, bw: bw, bh: bh)
            for comp in bulgeComps {
                var uncovCnt = 0
                var maxD: Float = 0
                var peakIdx = comp[0]
                var minX = bw, maxX = 0, minY = bh, maxY = 0
                for idx in comp {
                    if uncovDeep[idx] == 1 { uncovCnt += 1 }
                    let d = dist[idx]
                    if d > maxD { maxD = d; peakIdx = idx }
                    let x = idx % bw, y = idx / bw
                    if x < minX { minX = x }; if x > maxX { maxX = x }
                    if y < minY { minY = y }; if y > maxY { maxY = y }
                }
                guard uncovCnt >= 32 && maxD >= 5.0 else { continue }

                let px = peakIdx % bw
                let py = peakIdx / bw
                let peakGlobal = CGPoint(x: Double(px) + 0.5 + ox, y: Double(py) + 0.5 + oy)
                // Only emit solid shape from the tile whose exclusive coreRect owns its peak center!
                guard coreRect.contains(peakGlobal) else { continue }

                let maxDD = Double(maxD)
                let rgb = sampleStrokeRGB(indices: comp, rgba: rgba, isDarkBackground: isDarkBackground)

                var inCircleCnt = 0
                let circLimit = maxDD * 1.22
                for idx in comp where uncovDeep[idx] == 1 {
                    if hypot(Double((idx % bw) - px), Double((idx / bw) - py)) <= circLimit { inCircleCnt += 1 }
                }
                let inCircleRatio = Double(inCircleCnt) / Double(max(1, uncovCnt))

                let diskR = maxDD * 0.85
                let rr = Int(ceil(diskR))
                var diskTotal = 0, diskFg = 0
                for dy in -rr...rr {
                    let ny = py + dy
                    if ny < 0 || ny >= bh { continue }
                    let row = ny * bw
                    for dx in -rr...rr {
                        let nx = px + dx
                        if nx < 0 || nx >= bw { continue }
                        if Double(dx * dx + dy * dy) <= diskR * diskR {
                            diskTotal += 1
                            if fg[row + nx] == 1 { diskFg += 1 }
                        }
                    }
                }
                let diskFgRatio = Double(diskFg) / Double(max(1, diskTotal))
                let wBox = maxX - minX + 1
                let hBox = maxY - minY + 1
                let boxAspect = Double(max(wBox, hBox)) / Double(max(1, min(wBox, hBox)))

                if inCircleRatio >= 0.90 && diskFgRatio >= 0.85 && boxAspect <= 1.28 {
                    let dotPts = [
                        CGPoint(x: Double(px) + 0.5, y: Double(py) + 0.5),
                        CGPoint(x: Double(px) + 0.6, y: Double(py) + 0.5)
                    ]
                    emitLocalPolyline(dotPts, widthPx: maxDD * 2.0, rgb: rgb, score: Double(comp.count) * 4.0, isDot: true)
                } else {
                    let x0b = max(0, minX - 4), y0b = max(0, minY - 4)
                    let x1b = min(bw - 1, maxX + 4), y1b = min(bh - 1, maxY + 4)
                    let lw = x1b - x0b + 1, lh = y1b - y0b + 1
                    var localReg = [UInt8](repeating: 0, count: lw * lh)
                    var localFg = [UInt8](repeating: 0, count: lw * lh)
                    for idx in comp { localReg[((idx / bw) - y0b) * lw + ((idx % bw) - x0b)] = 1 }
                    for ly in 0..<lh {
                        let gRow = (y0b + ly) * bw
                        let lRow = ly * lw
                        for lx in 0..<lw { localFg[lRow + lx] = fg[gRow + x0b + lx] }
                    }
                    let grown = dilateMasked(localReg, mask: localFg, bw: lw, bh: lh, iterations: 2)
                    let outerContour = traceOuterContour(grown, bw: lw, bh: lh, offsetX: x0b, offsetY: y0b)
                    if outerContour.count >= 4 {
                        let simp = douglasPeucker(outerContour, epsilon: 0.85)
                        stampPolylineCoverage(simp, radiusPx: 1.1, covered: &covered, bw: bw, bh: bh)
                        let globalPts = simp.map { CGPoint(x: Double($0.x) + ox, y: Double($0.y) + oy) }
                        outPieces.append(GlobalStrokePiece(points: globalPts, widthPx: 2.2, rgb: rgb, score: Double(comp.count) * 4.0, isDot: false))
                    }
                    var inner = grown
                    for _ in 0..<4 {
                        inner = erodeBinary(inner, bw: lw, bh: lh, iterations: 2)
                        var sumX = 0.0, sumY = 0.0, innerCnt = 0
                        for i in 0..<inner.count where inner[i] == 1 {
                            sumX += Double(i % lw); sumY += Double(i / lw); innerCnt += 1
                        }
                        if innerCnt == 0 { break }
                        let ic = traceOuterContour(inner, bw: lw, bh: lh, offsetX: x0b, offsetY: y0b)
                        if ic.count >= 3 {
                            let simpI = douglasPeucker(ic, epsilon: 0.85)
                            stampPolylineCoverage(simpI, radiusPx: 1.8, covered: &covered, bw: bw, bh: bh)
                            let globalPts = simpI.map { CGPoint(x: Double($0.x) + ox, y: Double($0.y) + oy) }
                            outPieces.append(GlobalStrokePiece(points: globalPts, widthPx: 3.6, rgb: rgb, score: Double(comp.count) * 3.0, isDot: false))
                        } else {
                            let cx = sumX / Double(innerCnt) + Double(x0b) + 0.5
                            let cy = sumY / Double(innerCnt) + Double(y0b) + 0.5
                            let dpts = [CGPoint(x: cx, y: cy), CGPoint(x: cx + 0.1, y: cy)]
                            stampPolylineCoverage(dpts, radiusPx: 2.0, covered: &covered, bw: bw, bh: bh)
                            outPieces.append(GlobalStrokePiece(
                                points: dpts.map { CGPoint(x: Double($0.x) + ox, y: Double($0.y) + oy) },
                                widthPx: 4.0, rgb: rgb, score: Double(comp.count) * 2.5, isDot: true
                            ))
                        }
                    }
                }
            }
        }
        guard !isCancelled() else { return nil }

        // Pass C: Guarded uncovered micro-protrusion recovery (short glyph crossbars like `f`).
        let covDil1 = dilateUnmasked(covered, bw: bw, bh: bh)
        var remFar = [UInt8](repeating: 0, count: pixelCount)
        var remFarCount = 0
        for i in 0..<pixelCount {
            if fg[i] == 1 && covDil1[i] == 0 { remFar[i] = 1; remFarCount += 1 }
        }
        if remFarCount >= 6 {
            let remComps = connectedComponents(remFar, bw: bw, bh: bh)
            for comp in remComps where comp.count >= 6 {
                var sumX = 0.0, sumY = 0.0
                var minX = bw, maxX = 0, minY = bh, maxY = 0
                var radii = [Float]()
                radii.reserveCapacity(comp.count)
                for idx in comp {
                    let x = idx % bw, y = idx / bw
                    sumX += Double(x); sumY += Double(y)
                    if x < minX { minX = x }; if x > maxX { maxX = x }
                    if y < minY { minY = y }; if y > maxY { maxY = y }
                    let d = dist[idx]
                    if d > 0 && d < infDist { radii.append(d) }
                }
                let cx = sumX / Double(comp.count)
                let cy = sumY / Double(comp.count)

                let sy0 = max(0, minY - 6), sy1 = min(bh - 1, maxY + 6)
                let sx0 = max(0, minX - 6), sx1 = min(bw - 1, maxX + 6)
                var bestD2 = Double.greatestFiniteMagnitude
                var anchorX = -1.0, anchorY = -1.0
                for sy in sy0...sy1 {
                    let row = sy * bw
                    for sx in sx0...sx1 where skel[row + sx] == 1 {
                        let d2 = (Double(sx) - cx) * (Double(sx) - cx) + (Double(sy) - cy) * (Double(sy) - cy)
                        if d2 < bestD2 { bestD2 = d2; anchorX = Double(sx) + 0.5; anchorY = Double(sy) + 0.5 }
                    }
                }
                guard anchorX >= 0 else { continue }

                var farD2 = -1.0, farX = anchorX, farY = anchorY
                for idx in comp {
                    let fx = Double(idx % bw) + 0.5, fy = Double(idx / bw) + 0.5
                    let d2 = (fx - anchorX) * (fx - anchorX) + (fy - anchorY) * (fy - anchorY)
                    if d2 > farD2 { farD2 = d2; farX = fx; farY = fy }
                }
                let length = sqrt(farD2)
                guard length >= 2.2 && length <= 14.0 else { continue }

                let anchorPt = CGPoint(x: anchorX, y: anchorY)
                let tipPt = CGPoint(
                    x: farX - ((farX - anchorX) / length) * 0.5,
                    y: farY - ((farY - anchorY) / length) * 0.5
                )
                guard segmentSupportedByFg(anchorPt, tipPt, fg: fg, bw: bw, bh: bh, maxGapRatio: 0.15) else { continue }

                radii.sort()
                let medR = radii.isEmpty ? 1.0 : Double(radii[radii.count / 2])
                let widthPx = BrushMath.clamp(medR * 1.45, 1.3, 3.2)
                let rgb = sampleStrokeRGB(indices: comp, rgba: rgba, isDarkBackground: isDarkBackground)
                emitLocalPolyline([anchorPt, tipPt], widthPx: widthPx, rgb: rgb, score: length * 2.0)
            }
        }
        return outPieces
    }

    // MARK: - Core-Box Clipping & Cross-Tile Seam Stitching

    private static func clipPolylineToRect(_ pts: [CGPoint], rect: CGRect) -> [[CGPoint]] {
        let x0 = Double(rect.minX), y0 = Double(rect.minY)
        let x1 = Double(rect.maxX), y1 = Double(rect.maxY)

        func clipSegment(_ p0: CGPoint, _ p1: CGPoint) -> (CGPoint, CGPoint)? {
            let dx = Double(p1.x - p0.x)
            let dy = Double(p1.y - p0.y)
            var t0 = 0.0
            var t1 = 1.0
            let checks: [(Double, Double)] = [
                (-dx, Double(p0.x) - x0),
                ( dx, x1 - Double(p0.x)),
                (-dy, Double(p0.y) - y0),
                ( dy, y1 - Double(p0.y))
            ]
            for (p, q) in checks {
                if abs(p) < 1e-12 {
                    if q < 0 { return nil }
                } else {
                    let r = q / p
                    if p < 0 {
                        if r > t1 { return nil }
                        if r > t0 { t0 = r }
                    } else {
                        if r < t0 { return nil }
                        if r < t1 { t1 = r }
                    }
                }
            }
            return (
                CGPoint(x: Double(p0.x) + t0 * dx, y: Double(p0.y) + t0 * dy),
                CGPoint(x: Double(p0.x) + t1 * dx, y: Double(p0.y) + t1 * dy)
            )
        }

        var result = [[CGPoint]]()
        var current = [CGPoint]()
        for i in 0..<(pts.count - 1) {
            guard let (a, b) = clipSegment(pts[i], pts[i + 1]) else {
                if current.count >= 2 { result.append(current) }
                current.removeAll(keepingCapacity: true)
                continue
            }
            if current.isEmpty {
                current = [a, b]
            } else {
                let last = current[current.count - 1]
                if hypot(Double(last.x - a.x), Double(last.y - a.y)) <= 0.5 {
                    current.append(b)
                } else {
                    if current.count >= 2 { result.append(current) }
                    current = [a, b]
                }
            }
        }
        if current.count >= 2 { result.append(current) }
        return result
    }

    private static func stitchAcrossSeams(_ pieces: [GlobalStrokePiece], seamXs: [Double], seamYs: [Double]) -> [GlobalStrokePiece] {
        guard !seamXs.isEmpty || !seamYs.isEmpty else { return pieces }
        var pool: [GlobalStrokePiece?] = pieces.map { Optional($0) }

        func isNearSeam(_ pt: CGPoint) -> Bool {
            let px = Double(pt.x), py = Double(pt.y)
            for sx in seamXs where abs(px - sx) <= 2.5 { return true }
            for sy in seamYs where abs(py - sy) <= 2.5 { return true }
            return false
        }

        @inline(__always)
        func bucketKey(_ bx: Int, _ by: Int) -> Int64 {
            (Int64(bx) << 32) | Int64(UInt32(bitPattern: Int32(by)))
        }

        // Spatial hash of endpoints sitting near internal tile seams.
        var buckets = [Int64: [(idx: Int, end: Int)]]()
        for (idx, piece) in pieces.enumerated() where !piece.isDot && piece.points.count >= 2 {
            let p0 = piece.points[0]
            let p1 = piece.points[piece.points.count - 1]
            if isNearSeam(p0) {
                buckets[bucketKey(Int(floor(Double(p0.x) / 8.0)), Int(floor(Double(p0.y) / 8.0))), default: []].append((idx, 0))
            }
            if isNearSeam(p1) {
                buckets[bucketKey(Int(floor(Double(p1.x) / 8.0)), Int(floor(Double(p1.y) / 8.0))), default: []].append((idx, 1))
            }
        }

        func outgoingTangent(_ pts: [CGPoint], atEnd end: Int) -> CGPoint {
            let pEnd = end == 0 ? pts[0] : pts[pts.count - 1]
            let pPrev = end == 0 ? pts[min(2, pts.count - 1)] : pts[max(0, pts.count - 3)]
            let dx = Double(pEnd.x - pPrev.x)
            let dy = Double(pEnd.y - pPrev.y)
            let len = hypot(dx, dy)
            guard len > 1e-6 else { return .zero }
            return CGPoint(x: dx / len, y: dy / len)
        }

        // Iteratively stitch matching seam endpoints so a long line crossing 3+ tiles merges into 1 continuous stroke.
        for i in 0..<pool.count {
            while var a = pool[i], !a.isDot, a.points.count >= 2 {
                var didMerge = false
                for endA in 0...1 {
                    let ptA = endA == 0 ? a.points[0] : a.points[a.points.count - 1]
                    guard isNearSeam(ptA) else { continue }
                    let tanA = outgoingTangent(a.points, atEnd: endA)
                    let bx = Int(floor(Double(ptA.x) / 8.0))
                    let by = Int(floor(Double(ptA.y) / 8.0))
                    let maxDist = max(3.5, min(7.0, a.widthPx * 1.4))

                    var bestJ = -1
                    var bestEndB = 0
                    var bestScore = Double.greatestFiniteMagnitude

                    for ox in -1...1 {
                        for oy in -1...1 {
                            guard let entries = buckets[bucketKey(bx + ox, by + oy)] else { continue }
                            for (j, endB) in entries {
                                if j == i { continue }
                                guard let b = pool[j], !b.isDot, b.points.count >= 2 else { continue }
                                // Color consistency check
                                let colorDiff = max(abs(a.rgb.r - b.rgb.r), max(abs(a.rgb.g - b.rgb.g), abs(a.rgb.b - b.rgb.b)))
                                if colorDiff > 48 { continue }
                                // Width consistency check
                                let wRatio = a.widthPx / max(0.1, b.widthPx)
                                if wRatio < 0.55 || wRatio > 1.80 { continue }

                                let ptB = endB == 0 ? b.points[0] : b.points[b.points.count - 1]
                                let d = hypot(Double(ptA.x - ptB.x), Double(ptA.y - ptB.y))
                                if d > maxDist { continue }

                                // Tangents pointing toward each other should have dot <= -0.60 (i.e. aligned <= ~53 deg)
                                let tanB = outgoingTangent(b.points, atEnd: endB)
                                let dot = Double(tanA.x * tanB.x + tanA.y * tanB.y)
                                if (tanA != .zero && tanB != .zero) && dot > -0.55 { continue }

                                let score = d + (1.0 + dot) * 2.5
                                if score < bestScore {
                                    bestScore = score
                                    bestJ = j
                                    bestEndB = endB
                                }
                            }
                        }
                    }

                    if bestJ >= 0, let b = pool[bestJ] {
                        let seqA = endA == 0 ? Array(a.points.reversed()) : a.points
                        let seqB = bestEndB == 0 ? b.points : Array(b.points.reversed())
                        var joined = seqA
                        if seqB.count >= 2 {
                            // Drop redundant seam vertex if collinear so long straight lines stay 2-point laser-straight.
                            let prevA = joined[joined.count - 2]
                            let seamPt = joined[joined.count - 1]
                            let nextB = seqB[1]
                            if BrushMath.distance(from: seamPt, toSegment: prevA, nextB) <= 1.2 {
                                joined.removeLast()
                            }
                            joined.append(contentsOf: seqB.dropFirst())
                        }
                        let totalScore = a.score + b.score
                        let wMerged = (a.widthPx * a.score + b.widthPx * b.score) / max(1e-6, totalScore)
                        let rgbMerged = a.score >= b.score ? a.rgb : b.rgb
                        a = GlobalStrokePiece(points: joined, widthPx: wMerged, rgb: rgbMerged, score: totalScore, isDot: false)
                        pool[i] = a
                        pool[bestJ] = nil
                        didMerge = true
                        break
                    }
                }
                if !didMerge { break }
            }
        }

        return pool.compactMap { $0 }
    }

    // MARK: - Geometric Straightening & Corner Sharpening

    private static func lineIntersection(_ a1: CGPoint, _ a2: CGPoint, _ b1: CGPoint, _ b2: CGPoint) -> CGPoint? {
        let x1 = Double(a1.x), y1 = Double(a1.y)
        let x2 = Double(a2.x), y2 = Double(a2.y)
        let x3 = Double(b1.x), y3 = Double(b1.y)
        let x4 = Double(b2.x), y4 = Double(b2.y)
        let denom = (x1 - x2) * (y3 - y4) - (y1 - y2) * (x3 - x4)
        guard abs(denom) > 1e-6 else { return nil }
        let px = ((x1 * y2 - y1 * x2) * (x3 - x4) - (x1 - x2) * (x3 * y4 - y3 * x4)) / denom
        let py = ((x1 * y2 - y1 * x2) * (y3 - y4) - (y1 - y2) * (x3 * y4 - y3 * x4)) / denom
        return CGPoint(x: px, y: py)
    }

    private static func segmentSupportedByFg(_ a: CGPoint, _ b: CGPoint, fg: [UInt8], bw: Int, bh: Int, maxGapRatio: Double = 0.18) -> Bool {
        let dx = Double(b.x - a.x)
        let dy = Double(b.y - a.y)
        let len = hypot(dx, dy)
        let steps = max(4, Int(ceil(len / 1.5)))
        var misses = 0
        for s in 0...steps {
            let t = Double(s) / Double(steps)
            let x = Int(round(Double(a.x) + dx * t - 0.5))
            let y = Int(round(Double(a.y) + dy * t - 0.5))
            var hit = false
            outer: for oy in -1...1 {
                let ny = y + oy
                if ny < 0 || ny >= bh { continue }
                let row = ny * bw
                for ox in -1...1 {
                    let nx = x + ox
                    if nx >= 0 && nx < bw && fg[row + nx] == 1 {
                        hit = true
                        break outer
                    }
                }
            }
            if !hit { misses += 1 }
        }
        return Double(misses) / Double(steps + 1) <= maxGapRatio
    }

    private static func straightenAndSharpen(_ pts: [CGPoint], fg: [UInt8], bw: Int, bh: Int) -> [CGPoint] {
        guard pts.count > 2 else { return pts }
        let isClosed = pts.count >= 4 && hypot(Double(pts[0].x - pts[pts.count - 1].x), Double(pts[0].y - pts[pts.count - 1].y)) < 2.5

        var out = [pts[0]]
        var i = 0
        let n = pts.count
        while i < n - 1 {
            var bestJ = i + 1
            if i + 2 < n {
                for j in (i + 2)..<n {
                    let chordLen = hypot(Double(pts[j].x - pts[i].x), Double(pts[j].y - pts[i].y))
                    let tol = chordLen < 14.0 ? 0.75 : min(2.4, 0.9 + chordLen * 0.015)
                    var maxDev = 0.0
                    for k in (i + 1)..<j {
                        let d = BrushMath.distance(from: pts[k], toSegment: pts[i], pts[j])
                        if d > maxDev {
                            maxDev = d
                            if maxDev > tol { break }
                        }
                    }
                    if maxDev <= tol {
                        if maxDev <= 1.1 || segmentSupportedByFg(pts[i], pts[j], fg: fg, bw: bw, bh: bh) {
                            bestJ = j
                        }
                    }
                }
            }
            out.append(pts[bestJ])
            i = bestJ
        }

        if out.count >= 4 {
            var sharpened = [out[0]]
            var k = 1
            while k < out.count - 2 {
                let a = sharpened[sharpened.count - 1]
                let b = out[k], c = out[k + 1], d = out[k + 2]
                let lenAB = hypot(Double(b.x - a.x), Double(b.y - a.y))
                let lenBC = hypot(Double(c.x - b.x), Double(c.y - b.y))
                let lenCD = hypot(Double(d.x - c.x), Double(d.y - c.y))
                if lenAB >= 10.0 && lenCD >= 10.0 && lenBC <= 9.0 {
                    let cosAD = (Double(b.x - a.x) * Double(d.x - c.x) + Double(b.y - a.y) * Double(d.y - c.y)) / (lenAB * lenCD)
                    if abs(cosAD) < 0.65, let inter = lineIntersection(a, b, c, d) {
                        let db = hypot(Double(inter.x - b.x), Double(inter.y - b.y))
                        let dc = hypot(Double(inter.x - c.x), Double(inter.y - c.y))
                        if db <= 7.0 && dc <= 7.0 && inter.x >= 0 && Double(inter.x) < Double(bw) && inter.y >= 0 && Double(inter.y) < Double(bh) {
                            sharpened.append(inter)
                            k += 2
                            continue
                        }
                    }
                }
                sharpened.append(b)
                k += 1
            }
            while k < out.count { sharpened.append(out[k]); k += 1 }
            out = sharpened
        }

        if isClosed && out.count >= 5 {
            let a = out[out.count - 2], b = out[out.count - 1], c = out[1], d = out[2]
            let lenAB = hypot(Double(b.x - a.x), Double(b.y - a.y))
            let lenBC = hypot(Double(c.x - b.x), Double(c.y - b.y))
            let lenCD = hypot(Double(d.x - c.x), Double(d.y - c.y))
            if lenAB >= 10.0 && lenCD >= 10.0 && lenBC <= 9.0 {
                let cosAD = (Double(b.x - a.x) * Double(d.x - c.x) + Double(b.y - a.y) * Double(d.y - c.y)) / (lenAB * lenCD)
                if abs(cosAD) < 0.65, let inter = lineIntersection(a, b, c, d) {
                    if hypot(Double(inter.x - b.x), Double(inter.y - b.y)) <= 7.0
                        && hypot(Double(inter.x - c.x), Double(inter.y - c.y)) <= 7.0 {
                        out[0] = inter
                        out[out.count - 1] = inter
                        out.remove(at: 1)
                    }
                }
            }
        }

        if out.count == 2 {
            let p0 = out[0], p1 = out[1]
            let dx = Double(p1.x - p0.x), dy = Double(p1.y - p0.y)
            let len = hypot(dx, dy)
            if len >= 16.0 {
                if abs(dy) / len < 0.032 && abs(dy) <= 3.0 {
                    let my = (p0.y + p1.y) * 0.5
                    out = [CGPoint(x: p0.x, y: my), CGPoint(x: p1.x, y: my)]
                } else if abs(dx) / len < 0.032 && abs(dx) <= 3.0 {
                    let mx = (p0.x + p1.x) * 0.5
                    out = [CGPoint(x: mx, y: p0.y), CGPoint(x: mx, y: p1.y)]
                }
            }
        } else if out.count >= 3 {
            for idx in 0..<(out.count - 1) {
                let p0 = out[idx], p1 = out[idx + 1]
                let dx = Double(p1.x - p0.x), dy = Double(p1.y - p0.y)
                let len = hypot(dx, dy)
                if len >= 18.0 {
                    if abs(dy) / len < 0.032 && abs(dy) <= 3.0 {
                        let my = (p0.y + p1.y) * 0.5
                        out[idx].y = my; out[idx + 1].y = my
                    } else if abs(dx) / len < 0.032 && abs(dx) <= 3.0 {
                        let mx = (p0.x + p1.x) * 0.5
                        out[idx].x = mx; out[idx + 1].x = mx
                    }
                }
            }
            if isClosed { out[out.count - 1] = out[0] }
        }

        if out.count >= 4 {
            var sm = out
            for idx in 1..<(out.count - 1) {
                let p0 = out[idx - 1], p1 = out[idx], p2 = out[idx + 1]
                let v1x = Double(p1.x - p0.x), v1y = Double(p1.y - p0.y)
                let v2x = Double(p2.x - p1.x), v2y = Double(p2.y - p1.y)
                let m1 = hypot(v1x, v1y), m2 = hypot(v2x, v2y)
                if m1 >= 10.0 || m2 >= 10.0 { continue }
                if m1 > 0.5 && m2 > 0.5 && (v1x * v2x + v1y * v2y) / (m1 * m2) < 0.72 { continue }
                sm[idx] = CGPoint(
                    x: 0.18 * p0.x + 0.64 * p1.x + 0.18 * p2.x,
                    y: 0.18 * p0.y + 0.64 * p1.y + 0.18 * p2.y
                )
            }
            out = sm
        }
        return out
    }

    // MARK: - Morphological & Color Helpers

    private static func removeTinyComponents(_ mask: inout [UInt8], bw: Int, bh: Int, minPixels: Int) {
        let n = bw * bh
        var visited = [UInt8](repeating: 0, count: n)
        var queue = [Int]()
        queue.reserveCapacity(256)
        let dirs = [-bw - 1, -bw, -bw + 1, -1, 1, bw - 1, bw, bw + 1]

        for start in 0..<n {
            if mask[start] == 0 || visited[start] == 1 { continue }
            queue.removeAll(keepingCapacity: true)
            queue.append(start)
            visited[start] = 1
            var head = 0
            while head < queue.count {
                let u = queue[head]; head += 1
                let ux = u % bw, uy = u / bw
                for d in dirs {
                    let v = u + d
                    if v < 0 || v >= n || mask[v] == 0 || visited[v] == 1 { continue }
                    if abs((v % bw) - ux) > 1 || abs((v / bw) - uy) > 1 { continue }
                    visited[v] = 1
                    queue.append(v)
                }
            }
            if queue.count < minPixels {
                for idx in queue { mask[idx] = 0 }
            }
        }
    }

    private static func connectedComponents(_ mask: [UInt8], bw: Int, bh: Int) -> [[Int]] {
        let n = bw * bh
        var visited = [UInt8](repeating: 0, count: n)
        var result = [[Int]]()
        var queue = [Int]()
        queue.reserveCapacity(256)
        let dirs = [-bw - 1, -bw, -bw + 1, -1, 1, bw - 1, bw, bw + 1]

        for start in 0..<n {
            if mask[start] == 0 || visited[start] == 1 { continue }
            queue.removeAll(keepingCapacity: true)
            queue.append(start)
            visited[start] = 1
            var head = 0
            while head < queue.count {
                let u = queue[head]; head += 1
                let ux = u % bw, uy = u / bw
                for d in dirs {
                    let v = u + d
                    if v < 0 || v >= n || mask[v] == 0 || visited[v] == 1 { continue }
                    if abs((v % bw) - ux) > 1 || abs((v / bw) - uy) > 1 { continue }
                    visited[v] = 1
                    queue.append(v)
                }
            }
            result.append(queue)
        }
        return result
    }

    private static func dilateMasked(_ seed: [UInt8], mask: [UInt8], bw: Int, bh: Int, iterations: Int) -> [UInt8] {
        var cur = seed
        var next = seed
        for _ in 0..<iterations {
            for y in 0..<bh {
                let row = y * bw
                for x in 0..<bw {
                    let idx = row + x
                    if cur[idx] == 1 || mask[idx] == 0 { continue }
                    if (x > 0 && cur[idx - 1] == 1)
                        || (x + 1 < bw && cur[idx + 1] == 1)
                        || (y > 0 && cur[idx - bw] == 1)
                        || (y + 1 < bh && cur[idx + bw] == 1) {
                        next[idx] = 1
                    }
                }
            }
            cur = next
        }
        return cur
    }

    private static func dilateUnmasked(_ src: [UInt8], bw: Int, bh: Int) -> [UInt8] {
        var out = src
        for y in 0..<bh {
            let row = y * bw
            for x in 0..<bw {
                let idx = row + x
                if src[idx] == 1 { continue }
                var hit = false
                let y0 = max(0, y - 1), y1 = min(bh - 1, y + 1)
                let x0 = max(0, x - 1), x1 = min(bw - 1, x + 1)
                outer: for ny in y0...y1 {
                    let nrow = ny * bw
                    for nx in x0...x1 where src[nrow + nx] == 1 {
                        hit = true; break outer
                    }
                }
                if hit { out[idx] = 1 }
            }
        }
        return out
    }

    private static func erodeBinary(_ src: [UInt8], bw: Int, bh: Int, iterations: Int) -> [UInt8] {
        var cur = src
        var next = [UInt8](repeating: 0, count: bw * bh)
        for _ in 0..<iterations {
            for i in 0..<next.count { next[i] = 0 }
            for y in 1..<(bh - 1) {
                let row = y * bw
                for x in 1..<(bw - 1) {
                    let idx = row + x
                    if cur[idx] == 1 && cur[idx - 1] == 1 && cur[idx + 1] == 1
                        && cur[idx - bw] == 1 && cur[idx + bw] == 1 {
                        next[idx] = 1
                    }
                }
            }
            cur = next
        }
        return cur
    }

    private static func traceOuterContour(_ mask: [UInt8], bw: Int, bh: Int, offsetX: Int, offsetY: Int) -> [CGPoint] {
        var sx = -1, sy = -1
        findStart: for y in 0..<bh {
            let row = y * bw
            for x in 0..<bw where mask[row + x] == 1 {
                sx = x; sy = y; break findStart
            }
        }
        guard sx >= 0 else { return [] }
        let dirs: [(Int, Int)] = [(-1, 0), (-1, -1), (0, -1), (1, -1), (1, 0), (1, 1), (0, 1), (-1, 1)]
        var contour = [CGPoint(x: Double(sx + offsetX) + 0.5, y: Double(sy + offsetY) + 0.5)]
        var cx = sx, cy = sy, backDir = 0
        for _ in 0..<(bw * bh * 4) {
            var found = false
            for k in 0..<8 {
                let d = (backDir + 1 + k) & 7
                let nx = cx + dirs[d].0, ny = cy + dirs[d].1
                if nx >= 0 && nx < bw && ny >= 0 && ny < bh && mask[ny * bw + nx] == 1 {
                    cx = nx; cy = ny; backDir = (d + 4) & 7; found = true; break
                }
            }
            if !found { break }
            if cx == sx && cy == sy && contour.count > 2 {
                contour.append(CGPoint(x: Double(sx + offsetX) + 0.5, y: Double(sy + offsetY) + 0.5))
                break
            }
            contour.append(CGPoint(x: Double(cx + offsetX) + 0.5, y: Double(cy + offsetY) + 0.5))
        }
        return contour
    }

    private static func stampPolylineCoverage(_ pts: [CGPoint], radiusPx: Double, covered: inout [UInt8], bw: Int, bh: Int) {
        let r = max(0.8, radiusPx)
        let ri = Int(ceil(r))
        let r2 = r * r

        @inline(__always)
        func stampDisk(_ cx: Double, _ cy: Double) {
            let icx = Int(floor(cx)), icy = Int(floor(cy))
            let y0 = max(0, icy - ri), y1 = min(bh - 1, icy + ri)
            let x0 = max(0, icx - ri), x1 = min(bw - 1, icx + ri)
            for y in y0...y1 {
                let dy = (Double(y) + 0.5) - cy
                let dy2 = dy * dy
                let row = y * bw
                for x in x0...x1 {
                    let dx = (Double(x) + 0.5) - cx
                    if dx * dx + dy2 <= r2 { covered[row + x] = 1 }
                }
            }
        }

        guard let first = pts.first else { return }
        stampDisk(Double(first.x), Double(first.y))
        for i in 1..<pts.count {
            let p0 = pts[i - 1], p1 = pts[i]
            let dx = Double(p1.x - p0.x), dy = Double(p1.y - p0.y)
            let len = hypot(dx, dy)
            let steps = max(1, Int(ceil(len / max(0.75, r * 0.65))))
            for s in 1...steps {
                let t = Double(s) / Double(steps)
                stampDisk(Double(p0.x) + dx * t, Double(p0.y) + dy * t)
            }
        }
    }

    private static func sampleStrokeRGB(indices: [Int], rgba: [UInt8], isDarkBackground: Bool) -> RGBSample {
        let step = max(1, indices.count / 24)
        var rs = [Int](), gs = [Int](), bs = [Int]()
        var i = 0
        while i < indices.count {
            let off = indices[i] * 4
            let a = Int(rgba[off + 3])
            if a >= 40 {
                rs.append(min(255, Int(rgba[off]) * 255 / max(1, a)))
                gs.append(min(255, Int(rgba[off + 1]) * 255 / max(1, a)))
                bs.append(min(255, Int(rgba[off + 2]) * 255 / max(1, a)))
            }
            i += step
        }
        guard !rs.isEmpty else { return RGBSample(r: 28, g: 28, b: 30) }
        rs.sort(); gs.sort(); bs.sort()
        let mid = rs.count / 2
        var r = rs[mid], g = gs[mid], b = bs[mid]
        let maxC = max(r, max(g, b)), minC = min(r, min(g, b))
        let sat = maxC > 0 ? Double(maxC - minC) / Double(maxC) : 0.0
        let lum = 0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)

        if isDarkBackground && sat < 0.18 && lum > 190 { return RGBSample(r: 28, g: 28, b: 30) }
        if !isDarkBackground && sat < 0.22 && lum < 75 { return RGBSample(r: 28, g: 28, b: 30) }
        if !isDarkBackground && lum > 175 && sat < 0.20 {
            r = Int(Double(r) * 0.55); g = Int(Double(g) * 0.55); b = Int(Double(b) * 0.55)
        }
        return RGBSample(r: r, g: g, b: b)
    }

    private static func douglasPeucker(_ points: [CGPoint], epsilon: Double) -> [CGPoint] {
        guard points.count > 2 else { return points }
        func simplify(_ slice: ArraySlice<CGPoint>, depth: Int) -> [CGPoint] {
            guard let first = slice.first, let last = slice.last else { return [] }
            if slice.count <= 2 || depth >= 14 { return [first, last] }
            var maxDist = epsilon
            var splitIndex: Int?
            for idx in slice.indices.dropFirst().dropLast() {
                let d = BrushMath.distance(from: slice[idx], toSegment: first, last)
                if d > maxDist { maxDist = d; splitIndex = idx }
            }
            guard let split = splitIndex else { return [first, last] }
            let left = simplify(slice[...split], depth: depth + 1)
            let right = simplify(slice[split...], depth: depth + 1)
            return Array(left.dropLast()) + right
        }
        return simplify(points[...], depth: 0)
    }
}
