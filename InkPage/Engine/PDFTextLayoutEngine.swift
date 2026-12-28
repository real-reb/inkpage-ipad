import CoreGraphics
import CoreImage
import Foundation
import PDFKit
import UIKit
import Vision

/// Unified multi-tier PDF text layout & smart-highlight engine.
///
/// Combines:
/// 1. **Tier 1 (`CGPDFScanner`)**: Direct CoreGraphics operator-stream extraction (`CTM`, `BT/ET`,
///    `Tm/Td/TD/T*`, `Tf`, `Tj/TJ/'/"`, `Do` Form/Image XObjects, `/ToUnicode` CMaps, CID `/W` widths,
///    and font `/Ascent`/`/Descent`) in sub-point page coordinates — immune to PDFKit's `PDFPage.string`
///    vs `characterBounds(at:)` index drift and subsetted-CJK `.zero` glyph boxes.
/// 2. **Tier 2 (`Vision` `VNRecognizeTextRequest`)**: On-device Neural Engine deep-learning OCR
///    (`zh-Hans` + `en-US`, `.accurate`) invoked automatically when a page is scanned/outlined,
///    has broken font CMaps, or contains embedded images/formulas missed by vector text streams.
/// 3. **Tier 3 (Visual Line Geometry)**: Dot-leader-immune line height normalization, inline stacked
///    fraction/subscript folding, column-gutter awareness, and anchor-preserving range expansion.
final class PDFTextLayoutEngine {
    static let shared = PDFTextLayoutEngine()

    struct WordHit {
        let text: String
        let rects: [CGRect]
        let startPt: CGPoint
        let endPt: CGPoint
        let tokenRange: ClosedRange<Int>
    }

    struct SearchMatch {
        let snippet: String
        let rects: [CGRect]
        let usedVisionOCR: Bool
    }

    struct GlyphToken {
        enum Source {
            case cgpdf
            case visionOCR
            case pdfKit
        }

        let rect: CGRect       // Normalized typographic vertical box + glyph X span (page coords, top-left origin)
        let tightRect: CGRect  // Tight visual glyph box (for precise hit-testing)
        var text: String       // Exact normalized Unicode text (e.g., "+", "（", "2", "年")
        let fontSize: CGFloat
        let baselineY: CGFloat
        let isDotLeader: Bool
        let source: Source
        var confidence: Float = 1.0
        var ocrLineID: Int = -1
        var isVerticalText: Bool = false
    }

    struct VisualLine {
        var tokens: [GlyphToken]
        var bounds: CGRect
        var coreTop: CGFloat
        var coreBottom: CGFloat
        var baselineY: CGFloat
        var fontSize: CGFloat
        var tokenRange: Range<Int>
        var isVertical: Bool = false

        var height: CGFloat { max(2.0, coreBottom - coreTop) }
        var midY: CGFloat { (coreTop + coreBottom) * 0.5 }
    }

    final class PageLayout {
        let pageSize: CGSize
        let tokens: [GlyphToken]
        let lines: [VisualLine]
        let tokenLineIndex: [Int]
        let tokenLocalIndex: [Int]
        let imageRegions: [CGRect]
        let garbledRatio: Double
        let isScannedPage: Bool
        let hasVisionSupplement: Bool

        init(
            pageSize: CGSize,
            tokens: [GlyphToken],
            lines: [VisualLine],
            tokenLineIndex: [Int],
            tokenLocalIndex: [Int],
            imageRegions: [CGRect],
            garbledRatio: Double,
            isScannedPage: Bool,
            hasVisionSupplement: Bool
        ) {
            self.pageSize = pageSize
            self.tokens = tokens
            self.lines = lines
            self.tokenLineIndex = tokenLineIndex
            self.tokenLocalIndex = tokenLocalIndex
            self.imageRegions = imageRegions
            self.garbledRatio = garbledRatio
            self.isScannedPage = isScannedPage
            self.hasVisionSupplement = hasVisionSupplement
        }
    }

    private final class CachedEntry {
        var layout: PageLayout
        var baseVectorTokens: [GlyphToken]
        var baseGarbledRatio: Double
        var visionObservations: [VNRecognizedTextObservation]?
        var didRunVision = false
        var visionGroup: DispatchGroup?
        var refinedROIRects: [CGRect] = []
        var nextOCRLineID: Int = 10_000
        init(layout: PageLayout, baseVectorTokens: [GlyphToken], baseGarbledRatio: Double) {
            self.layout = layout
            self.baseVectorTokens = baseVectorTokens
            self.baseGarbledRatio = baseGarbledRatio
        }
    }

    private let lock = NSLock()
    private let cache = NSMapTable<PDFPage, CachedEntry>.weakToStrongObjects()
    private let pageKeyCache: NSCache<NSString, CachedEntry> = {
        let c = NSCache<NSString, CachedEntry>()
        c.countLimit = 180
        return c
    }()
    private let visionQueue = DispatchQueue(label: "com.lou.inkpage.pdf-text-vision", qos: .userInitiated)
    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    private init() {}

    // MARK: - Public API

    /// Prewarms vector layout immediately and schedules on-device Vision OCR in background if
    /// the page is scanned/sparse, has broken CMaps, or contains embedded raster images near `point`.
    func prewarm(pdfPage: PDFPage, near point: CGPoint? = nil) {
        let entry = ensureVectorEntry(for: pdfPage)
        let shouldRunVision = needsVisionSupplement(entry: entry, near: point)
        guard shouldRunVision else { return }
        scheduleVisionAsync(for: pdfPage, entry: entry)
    }

    /// Fast non-blocking check for `touchesBegan`: returns `true` if `pagePt` hits extracted
    /// vector/cached-OCR text, OR kicks off background Vision OCR (during the 0.34s hold) when
    /// touching a scanned page, broken-CMap page, or embedded image region.
    func shouldArmSmartHighlight(at pagePt: CGPoint, on pdfPage: PDFPage) -> Bool {
        let entry = ensureVectorEntry(for: pdfPage)
        lock.lock()
        let layout = entry.layout
        let didRunVision = entry.didRunVision
        let isScanned = layout.isScannedPage
        lock.unlock()
        if nearestTokenIndex(in: layout, near: pagePt, maxVerticalDist: nil) != nil {
            return true
        }
        if isScanned || (!didRunVision && needsVisionSupplement(entry: entry, near: pagePt)) {
            scheduleVisionAsync(for: pdfPage, entry: entry)
            return true
        }
        return false
    }

    /// Returns the clean word, number, or symbol at `pagePt` (always matching visual line height).
    func wordOrToken(at pagePt: CGPoint, on pdfPage: PDFPage) -> WordHit? {
        let layout = resolvedLayout(for: pdfPage, targetPoint: pagePt, allowSyncVisionIfNeeded: true)
        guard let hitIdx = nearestTokenIndex(in: layout, near: pagePt, maxVerticalDist: nil) else {
            return nil
        }
        let lineIdx = layout.tokenLineIndex[hitIdx]
        let localIdx = layout.tokenLocalIndex[hitIdx]
        let line = layout.lines[lineIdx]
        let token = line.tokens[localIdx]

        // Expand contiguous ASCII alphanumeric tokens (e.g., "2026", "09", "1.1", "Keil5", "STC-ISP")
        var loLocal = localIdx
        var hiLocal = localIdx
        if Self.isASCIIWordChar(token.text) {
            while loLocal > 0 && Self.shouldJoinWordToken(left: line.tokens[loLocal - 1], right: line.tokens[loLocal], lineHeight: line.height) {
                loLocal -= 1
            }
            while hiLocal + 1 < line.tokens.count && Self.shouldJoinWordToken(left: line.tokens[hiLocal], right: line.tokens[hiLocal + 1], lineHeight: line.height) {
                hiLocal += 1
            }
        }

        let startGlobal = line.tokenRange.lowerBound + loLocal
        let endGlobal = line.tokenRange.lowerBound + hiLocal
        let firstTok = line.tokens[loLocal]
        let lastTok = line.tokens[hiLocal]
        let padX: CGFloat = 0.6
        let band: CGRect
        if line.isVertical {
            let minY = max(0, firstTok.tightRect.minY - padX)
            let maxY = min(layout.pageSize.height, lastTok.tightRect.maxY + padX)
            band = CGRect(x: line.bounds.minX, y: minY, width: max(2.0, line.bounds.width), height: max(2.0, maxY - minY))
        } else {
            let minX = max(0, firstTok.tightRect.minX - padX)
            let maxX = min(layout.pageSize.width, lastTok.tightRect.maxX + padX)
            band = CGRect(x: minX, y: line.coreTop, width: max(2.0, maxX - minX), height: line.height)
        }
        let text = Self.buildLineText(tokens: line.tokens[loLocal...hiLocal], lineHeight: line.height)
        guard !text.isEmpty else { return nil }
        return WordHit(
            text: text,
            rects: [band],
            startPt: CGPoint(x: firstTok.tightRect.minX + min(2, firstTok.tightRect.width * 0.25), y: band.midY),
            endPt: CGPoint(x: lastTok.tightRect.maxX - min(2, lastTok.tightRect.width * 0.25), y: band.midY),
            tokenRange: startGlobal...endGlobal
        )
    }

    /// Selects a single-page range from `aPt` to `bPt`, optionally preserving `anchorRange`
    /// so initial multi-character words like "2026" or "1.1" are never clipped in half when dragging.
    func rangeSelection(
        from aPt: CGPoint,
        to bPt: CGPoint,
        anchorRange: ClosedRange<Int>? = nil,
        on pdfPage: PDFPage
    ) -> WordHit? {
        let layout = resolvedLayout(for: pdfPage, targetPoint: aPt, secondaryPoint: bPt, allowSyncVisionIfNeeded: true)
        guard !layout.tokens.isEmpty else { return nil }

        let anchorLo: Int
        let anchorHi: Int
        if let anchorRange,
           anchorRange.lowerBound >= 0,
           anchorRange.upperBound < layout.tokens.count {
            anchorLo = anchorRange.lowerBound
            anchorHi = anchorRange.upperBound
        } else if let hitA = nearestTokenIndex(in: layout, near: aPt, maxVerticalDist: nil) {
            anchorLo = hitA
            anchorHi = hitA
        } else {
            return nil
        }

        let startLineIdx = layout.tokenLineIndex[anchorLo]
        let startLine = layout.lines[startLineIdx]

        let targetIdx: Int
        let sameLineTol = max(3.5, startLine.height * 0.34)
        if !startLine.isVertical && bPt.y >= startLine.coreTop - sameLineTol && bPt.y <= startLine.coreBottom + sameLineTol {
            // Same visual line: snap vertically to `startLine` so Pencil micro-jitter never jumps lines!
            targetIdx = nearestTokenIndexOnLine(startLineIdx, near: bPt, in: layout)
        } else if startLine.isVertical && bPt.x >= startLine.bounds.minX - 10 && bPt.x <= startLine.bounds.maxX + 10 && bPt.y >= startLine.bounds.minY - 10 && bPt.y <= startLine.bounds.maxY + 10 {
            targetIdx = nearestTokenIndexOnLine(startLineIdx, near: bPt, in: layout)
        } else if let hitB = nearestTokenIndex(in: layout, near: bPt, maxVerticalDist: nil) {
            targetIdx = hitB
        } else {
            return nil
        }

        let lo = min(anchorLo, targetIdx)
        let hi = max(anchorHi, targetIdx)
        let (bands, text) = buildBandsAndText(from: lo, to: hi, in: layout)
        guard let first = bands.first, let last = bands.last else { return nil }
        return WordHit(
            text: text,
            rects: bands,
            startPt: CGPoint(x: first.minX, y: first.midY),
            endPt: CGPoint(x: last.maxX, y: last.midY),
            tokenRange: lo...hi
        )
    }

    /// Generalized N-page character/token range extractor (used for multi-page cross-page highlights).
    /// Pass `startPt = nil` to begin at token `0` of this page; pass `endPt = nil` to extend to the last token.
    func characterRange(
        from startPt: CGPoint?,
        to endPt: CGPoint?,
        anchorRange: ClosedRange<Int>? = nil,
        on pdfPage: PDFPage
    ) -> (text: String, rects: [CGRect])? {
        let layout = resolvedLayout(for: pdfPage, targetPoint: startPt, secondaryPoint: endPt, allowSyncVisionIfNeeded: true)
        guard !layout.tokens.isEmpty else { return nil }
        let lastIdx = layout.tokens.count - 1

        var loIdx: Int
        var hiIdx: Int
        if let startPt {
            if let anchorRange,
               anchorRange.lowerBound >= 0,
               anchorRange.upperBound <= lastIdx {
                loIdx = anchorRange.lowerBound
                hiIdx = anchorRange.upperBound
            } else if let hit = nearestTokenIndex(in: layout, near: startPt, maxVerticalDist: nil) {
                loIdx = hit
                hiIdx = hit
            } else {
                return nil
            }
        } else {
            loIdx = 0
            hiIdx = 0
        }

        let validAnchorHi: Int? = (anchorRange.flatMap { $0.upperBound <= lastIdx ? $0.upperBound : nil })
        let j: Int
        let hi: Int
        if let endPt {
            let startLineIdx = layout.tokenLineIndex[loIdx]
            let startLine = layout.lines[startLineIdx]
            let sameLineTol = max(3.5, startLine.height * 0.34)
            if startPt != nil && !startLine.isVertical && endPt.y >= startLine.coreTop - sameLineTol && endPt.y <= startLine.coreBottom + sameLineTol {
                j = nearestTokenIndexOnLine(startLineIdx, near: endPt, in: layout)
            } else if let hitEnd = nearestTokenIndex(in: layout, near: endPt, maxVerticalDist: nil) {
                j = hitEnd
            } else {
                return nil
            }
            hi = min(lastIdx, max(validAnchorHi ?? hiIdx, j))
        } else {
            j = lastIdx
            hi = lastIdx
        }

        let lo = startPt == nil ? 0 : min(loIdx, j)
        let (bands, text) = buildBandsAndText(from: lo, to: hi, in: layout)
        guard !bands.isEmpty else { return nil }
        return (text, bands)
    }

    // MARK: - Full-Text & Scanned-PDF Search API

    /// Returns `true` when searching this page benefits from Vision OCR (scanned page, sparse/broken vector text, or large embedded raster diagram/table).
    func needsSearchVisionOCR(for pdfPage: PDFPage) -> Bool {
        let entry = ensureVectorEntry(for: pdfPage)
        return needsSearchVisionSupplement(entry: entry)
    }

    /// Fast Tier-1 (vector stream) page text without triggering synchronous Vision OCR.
    func extractVectorSearchText(for pdfPage: PDFPage) -> String {
        let entry = ensureVectorEntry(for: pdfPage)
        lock.lock()
        let layout = entry.layout
        lock.unlock()
        let text = Self.linearizeLayoutText(layout)
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return pdfPage.string ?? ""
    }

    /// Full multi-tier searchable page text (automatically runs Tier-2 Vision OCR for scanned/garbled/image-rich PDF pages).
    func extractSearchableText(for pdfPage: PDFPage, runVisionIfNeeded: Bool = true) -> String {
        let layout = resolvedSearchLayout(for: pdfPage, allowVisionIfNeeded: runVisionIfNeeded)
        let text = Self.linearizeLayoutText(layout)
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return pdfPage.string ?? ""
    }

    /// Searches normalized vector + Vision OCR tokens on `pdfPage`, returning accurate top-left page-space highlight rects.
    func searchMatches(
        query rawQuery: String,
        on pdfPage: PDFPage,
        allowVisionIfNeeded: Bool = true
    ) -> [SearchMatch] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let layout = resolvedSearchLayout(for: pdfPage, allowVisionIfNeeded: allowVisionIfNeeded)
        guard !layout.lines.isEmpty else { return [] }

        let usedOCR = layout.hasVisionSupplement && (layout.isScannedPage || layout.garbledRatio > 0.12 || Self.hasLargeEmbeddedImage(layout))

        struct TokenSpan {
            let range: NSRange
            let lineIdx: Int
            let localIdx: Int
        }

        func buildSearchBuffer(compactWhitespace: Bool) -> (text: String, spans: [TokenSpan]) {
            var out = ""
            out.reserveCapacity(layout.tokens.count * 2)
            var spans: [TokenSpan] = []
            spans.reserveCapacity(layout.tokens.count)
            var utf16Cursor = 0

            for (li, line) in layout.lines.enumerated() {
                guard !line.tokens.isEmpty else { continue }
                if li > 0 && !compactWhitespace {
                    out.append("\n")
                    utf16Cursor += 1
                }
                var prev: GlyphToken?
                for (ti, tok) in line.tokens.enumerated() {
                    if !compactWhitespace, let p = prev {
                        let gap = line.isVertical ? (tok.tightRect.minY - p.tightRect.maxY) : (tok.tightRect.minX - p.tightRect.maxX)
                        let bothCJK = Self.isCJKOrFullWidthPunct(p.text) || Self.isCJKOrFullWidthPunct(tok.text)
                        let threshold = bothCJK ? max(6.0, line.height * 0.78) : max(1.5, line.height * 0.22)
                        if gap > threshold {
                            out.append(" ")
                            utf16Cursor += 1
                        }
                    }
                    let piece = compactWhitespace
                        ? String(tok.text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
                        : tok.text
                    let len = (piece as NSString).length
                    if len > 0 {
                        out.append(piece)
                        spans.append(TokenSpan(range: NSRange(location: utf16Cursor, length: len), lineIdx: li, localIdx: ti))
                        utf16Cursor += len
                    }
                    prev = tok
                }
            }
            return (out, spans)
        }

        func collectMatches(in text: String, spans: [TokenSpan], queryStr: String) -> [SearchMatch] {
            guard !text.isEmpty, !spans.isEmpty else { return [] }
            let nsText = text as NSString
            let totalLen = nsText.length
            let qLen = (queryStr as NSString).length
            guard qLen > 0, totalLen >= qLen else { return [] }

            let opts: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
            var searchLoc = 0
            var results: [SearchMatch] = []

            func firstSpanIndex(intersecting targetLoc: Int) -> Int {
                var lo = 0
                var hi = spans.count - 1
                var ans = spans.count
                while lo <= hi {
                    let mid = (lo + hi) >> 1
                    let r = spans[mid].range
                    if NSMaxRange(r) > targetLoc {
                        ans = mid
                        hi = mid - 1
                    } else {
                        lo = mid + 1
                    }
                }
                return ans
            }

            while searchLoc < totalLen && results.count < 160 {
                let match = nsText.range(of: queryStr, options: opts, range: NSRange(location: searchLoc, length: totalLen - searchLoc))
                guard match.location != NSNotFound, match.length > 0 else { break }
                searchLoc = NSMaxRange(match)

                var idx = firstSpanIndex(intersecting: match.location)
                var byLine: [Int: [(localIdx: Int, rect: CGRect)]] = [:]
                while idx < spans.count {
                    let sp = spans[idx]
                    if sp.range.location >= NSMaxRange(match) { break }
                    let inter = NSIntersectionRange(sp.range, match)
                    if inter.length > 0 {
                        let line = layout.lines[sp.lineIdx]
                        let tok = line.tokens[sp.localIdx]
                        var r = tok.tightRect
                        if !line.isVertical && sp.range.length > 1 && inter.length < sp.range.length {
                            let f0 = CGFloat(inter.location - sp.range.location) / CGFloat(sp.range.length)
                            let f1 = CGFloat(NSMaxRange(inter) - sp.range.location) / CGFloat(sp.range.length)
                            r = CGRect(
                                x: tok.tightRect.minX + tok.tightRect.width * f0,
                                y: tok.tightRect.minY,
                                width: max(1.5, tok.tightRect.width * (f1 - f0)),
                                height: tok.tightRect.height
                            )
                        }
                        byLine[sp.lineIdx, default: []].append((sp.localIdx, r))
                    }
                    idx += 1
                }

                var hitRects: [CGRect] = []
                for lineIdx in byLine.keys.sorted() {
                    guard let items = byLine[lineIdx], !items.isEmpty else { continue }
                    let line = layout.lines[lineIdx]
                    let sortedItems = items.sorted { $0.localIdx < $1.localIdx }
                    let splitGap = max(48.0, line.height * 4.2)
                    let padX: CGFloat = 0.8
                    var seg = sortedItems[0].rect
                    for item in sortedItems.dropFirst() {
                        let gap = line.isVertical ? (item.rect.minY - seg.maxY) : (item.rect.minX - seg.maxX)
                        if gap > splitGap {
                            hitRects.append(Self.bandRect(for: seg, on: line, pageSize: layout.pageSize, pad: padX))
                            seg = item.rect
                        } else {
                            seg = seg.union(item.rect)
                        }
                    }
                    hitRects.append(Self.bandRect(for: seg, on: line, pageSize: layout.pageSize, pad: padX))
                }

                guard !hitRects.isEmpty else { continue }
                let snipStart = max(0, match.location - 18)
                let snipEnd = min(totalLen, NSMaxRange(match) + 22)
                var snippet = nsText.substring(with: NSRange(location: snipStart, length: snipEnd - snipStart))
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if snipStart > 0 { snippet = "…" + snippet }
                if snipEnd < totalLen { snippet += "…" }
                results.append(SearchMatch(snippet: snippet, rects: hitRects, usedVisionOCR: usedOCR))
            }
            return results
        }

        let direct = buildSearchBuffer(compactWhitespace: false)
        let directHits = collectMatches(in: direct.text, spans: direct.spans, queryStr: query)
        if !directHits.isEmpty {
            return directHits
        }
        // Fallback when OCR/layout inserted a space or soft wrap inside an unbroken query
        let compactQuery = String(query.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        if compactQuery.count >= 2 {
            let compact = buildSearchBuffer(compactWhitespace: true)
            return collectMatches(in: compact.text, spans: compact.spans, queryStr: compactQuery)
        }
        return []
    }

    private static func bandRect(for tokenUnion: CGRect, on line: VisualLine, pageSize: CGSize, pad: CGFloat) -> CGRect {
        if line.isVertical {
            let y0 = max(0, tokenUnion.minY - pad)
            let y1 = min(pageSize.height, tokenUnion.maxY + pad)
            return CGRect(x: line.bounds.minX, y: y0, width: max(2.0, line.bounds.width), height: max(2.0, y1 - y0))
        } else {
            let x0 = max(0, tokenUnion.minX - pad)
            let x1 = min(pageSize.width, tokenUnion.maxX + pad)
            return CGRect(x: x0, y: line.coreTop, width: max(2.0, x1 - x0), height: line.height)
        }
    }

    private static func linearizeLayoutText(_ layout: PageLayout) -> String {
        guard !layout.lines.isEmpty else { return "" }
        return layout.lines
            .map { buildLineText(tokens: ArraySlice($0.tokens), lineHeight: $0.height) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func hasLargeEmbeddedImage(_ layout: PageLayout) -> Bool {
        let pageArea = max(1.0, layout.pageSize.width * layout.pageSize.height)
        return layout.imageRegions.contains { ($0.width * $0.height) >= pageArea * 0.16 }
    }

    // MARK: - Layout Caching & Vision Fusion

    private static func pageCacheKey(for pdfPage: PDFPage) -> NSString? {
        guard let doc = pdfPage.document, let url = doc.documentURL else { return nil }
        let idx = doc.index(for: pdfPage)
        guard idx != NSNotFound else { return nil }
        let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let size = vals?.fileSize ?? 0
        return "\(url.path)#\(Int64(mtime.rounded()))#\(size)#\(idx)" as NSString
    }

    private func ensureVectorEntry(for pdfPage: PDFPage) -> CachedEntry {
        let persistentKey = Self.pageCacheKey(for: pdfPage)
        lock.lock()
        if let existing = cache.object(forKey: pdfPage) {
            lock.unlock()
            return existing
        }
        if let persistentKey, let crossInstance = pageKeyCache.object(forKey: persistentKey) {
            cache.setObject(crossInstance, forKey: pdfPage)
            lock.unlock()
            return crossInstance
        }
        lock.unlock()

        let crop = pdfPage.bounds(for: .cropBox)
        let pageSize = crop.size
        var cgTokens: [GlyphToken] = []
        var imageRegions: [CGRect] = []

        if let cgPage = pdfPage.pageRef, pageSize.width > 1, pageSize.height > 1 {
            let extracted = CGPDFTextExtractor.extract(from: cgPage, pageSize: pageSize)
            cgTokens = extracted.tokens
            imageRegions = extracted.imageRegions
        }

        let pageArea = max(1, pageSize.width * pageSize.height)
        let imgArea = imageRegions.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
        let isScannedPage = cgTokens.isEmpty || (cgTokens.count < 16 && imgArea >= pageArea * 0.45)

        let garbled = Self.computeGarbledRatio(cgTokens)
        let layout = Self.assembleLayout(
            pageSize: pageSize,
            tokens: cgTokens,
            imageRegions: imageRegions,
            garbledRatio: garbled,
            isScannedPage: isScannedPage,
            hasVisionSupplement: false
        )
        let entry = CachedEntry(layout: layout, baseVectorTokens: cgTokens, baseGarbledRatio: garbled)
        lock.lock()
        if let raced = cache.object(forKey: pdfPage) {
            lock.unlock()
            return raced
        }
        cache.setObject(entry, forKey: pdfPage)
        if let persistentKey {
            pageKeyCache.setObject(entry, forKey: persistentKey)
        }
        lock.unlock()
        return entry
    }

    private func needsSearchVisionSupplement(entry: CachedEntry) -> Bool {
        if needsVisionSupplement(entry: entry, near: nil) { return true }
        lock.lock()
        let didRun = entry.didRunVision
        let layout = entry.layout
        lock.unlock()
        if didRun { return false }
        return Self.hasLargeEmbeddedImage(layout)
    }

    private func resolvedSearchLayout(for pdfPage: PDFPage, allowVisionIfNeeded: Bool) -> PageLayout {
        let entry = ensureVectorEntry(for: pdfPage)
        if allowVisionIfNeeded && needsSearchVisionSupplement(entry: entry) {
            runVisionSynchronously(for: pdfPage, entry: entry)
        }
        lock.lock()
        let current = entry.layout
        lock.unlock()
        return current
    }

    private func needsVisionSupplement(entry: CachedEntry, near pt: CGPoint?) -> Bool {
        lock.lock()
        let didRun = entry.didRunVision
        let layout = entry.layout
        lock.unlock()
        if didRun { return false }
        if layout.isScannedPage || layout.tokens.isEmpty || layout.garbledRatio > 0.12 {
            return true
        }
        if let pt {
            let hitByVector = nearestTokenIndex(in: layout, near: pt, maxVerticalDist: 10) != nil
            if !hitByVector && layout.imageRegions.contains(where: { $0.insetBy(dx: -10, dy: -10).contains(pt) }) {
                return true
            }
        }
        return false
    }

    private func resolvedLayout(
        for pdfPage: PDFPage,
        targetPoint: CGPoint?,
        secondaryPoint: CGPoint? = nil,
        allowSyncVisionIfNeeded: Bool
    ) -> PageLayout {
        let entry = ensureVectorEntry(for: pdfPage)
        let pt = targetPoint ?? secondaryPoint
        if allowSyncVisionIfNeeded {
            if needsVisionSupplement(entry: entry, near: pt) {
                runVisionSynchronously(for: pdfPage, entry: entry)
            }
            if let pt {
                refineROIWithVisionIfNeeded(near: pt, pdfPage: pdfPage, entry: entry)
            }
        }
        lock.lock()
        let current = entry.layout
        lock.unlock()
        return current
    }

    private func scheduleVisionAsync(for pdfPage: PDFPage, entry: CachedEntry) {
        lock.lock()
        if entry.didRunVision || entry.visionGroup != nil {
            lock.unlock()
            return
        }
        let group = DispatchGroup()
        group.enter()
        entry.visionGroup = group
        let pageSize = entry.layout.pageSize
        let baseTokens = entry.baseVectorTokens
        let imageRegions = entry.layout.imageRegions
        let garbledRatio = entry.baseGarbledRatio
        let isScanned = entry.layout.isScannedPage
        lock.unlock()

        visionQueue.async { [weak self, weak pdfPage] in
            defer {
                self?.lock.lock()
                entry.didRunVision = true
                entry.visionGroup = nil
                self?.lock.unlock()
                group.leave()
            }
            guard let self, let pdfPage else { return }
            self.performFullVisionPass(
                pdfPage: pdfPage,
                entry: entry,
                pageSize: pageSize,
                baseTokens: baseTokens,
                imageRegions: imageRegions,
                garbledRatio: garbledRatio,
                isScanned: isScanned
            )
        }
    }

    private func runVisionSynchronously(for pdfPage: PDFPage, entry: CachedEntry) {
        lock.lock()
        if entry.didRunVision {
            lock.unlock()
            return
        }
        if let inFlight = entry.visionGroup {
            lock.unlock()
            _ = inFlight.wait(timeout: .now() + 2.5)
            return
        }
        let group = DispatchGroup()
        group.enter()
        entry.visionGroup = group
        let pageSize = entry.layout.pageSize
        let baseTokens = entry.baseVectorTokens
        let imageRegions = entry.layout.imageRegions
        let garbledRatio = entry.baseGarbledRatio
        let isScanned = entry.layout.isScannedPage
        lock.unlock()

        defer {
            lock.lock()
            entry.didRunVision = true
            entry.visionGroup = nil
            lock.unlock()
            group.leave()
        }

        performFullVisionPass(
            pdfPage: pdfPage,
            entry: entry,
            pageSize: pageSize,
            baseTokens: baseTokens,
            imageRegions: imageRegions,
            garbledRatio: garbledRatio,
            isScanned: isScanned
        )
    }

    private func performFullVisionPass(
        pdfPage: PDFPage,
        entry: CachedEntry,
        pageSize: CGSize,
        baseTokens: [GlyphToken],
        imageRegions: [CGRect],
        garbledRatio: Double,
        isScanned: Bool
    ) {
        let observations = Self.recognizeTextWithVision(
            pdfPage: pdfPage,
            pageSize: pageSize,
            regionRect: CGRect(origin: .zero, size: pageSize),
            enhanceContrast: isScanned,
            targetLongEdge: isScanned ? 2800.0 : 2100.0
        )

        var fused: [GlyphToken]
        if let observations, !observations.isEmpty {
            fused = Self.fuseVectorAndVision(
                vectorTokens: baseTokens,
                garbledRatio: garbledRatio,
                observations: observations,
                regionRect: CGRect(origin: .zero, size: pageSize),
                pageSize: pageSize,
                imageRegions: imageRegions,
                isScanned: isScanned,
                baseObsID: 0
            )
        } else {
            fused = baseTokens
        }

        // Only if BOTH CGPDF AND high-res Vision yielded nothing do we fall back to PDFKit selection.
        if fused.isEmpty {
            fused = extractPDFKitFallbackTokens(for: pdfPage, pageSize: pageSize)
        }

        let newLayout = Self.assembleLayout(
            pageSize: pageSize,
            tokens: fused,
            imageRegions: imageRegions,
            garbledRatio: Self.computeGarbledRatio(fused),
            isScannedPage: isScanned,
            hasVisionSupplement: true
        )

        lock.lock()
        entry.visionObservations = observations
        entry.layout = newLayout
        lock.unlock()
    }

    /// Second-pass 5.5x super-resolution ROI OCR for scanned pages / embedded diagrams whenever
    /// full-page Pass 1 missed a tiny subscript/table digit or returned low-confidence text near `pt`.
    private func refineROIWithVisionIfNeeded(near pt: CGPoint, pdfPage: PDFPage, entry: CachedEntry) {
        lock.lock()
        let layout = entry.layout
        guard layout.isScannedPage || layout.imageRegions.contains(where: { $0.insetBy(dx: -8, dy: -8).contains(pt) }) else {
            lock.unlock()
            return
        }
        if entry.refinedROIRects.contains(where: { $0.contains(pt) }) {
            lock.unlock()
            return
        }
        let hitIdx = nearestTokenIndex(in: layout, near: pt, maxVerticalDist: nil)
        let needsROI: Bool
        if let hitIdx {
            let line = layout.lines[layout.tokenLineIndex[hitIdx]]
            let tok = line.tokens[layout.tokenLocalIndex[hitIdx]]
            needsROI = tok.source == .visionOCR && (tok.confidence < 0.65 || tok.tightRect.height < 8.5)
        } else {
            needsROI = true
        }
        guard needsROI else {
            lock.unlock()
            return
        }
        let pageSize = layout.pageSize
        let roiW: CGFloat = min(pageSize.width, 220)
        let roiH: CGFloat = min(pageSize.height, 96)
        let roiX = max(0, min(pageSize.width - roiW, pt.x - roiW * 0.5))
        let roiY = max(0, min(pageSize.height - roiH, pt.y - roiH * 0.5))
        let roiRect = CGRect(x: roiX, y: roiY, width: roiW, height: roiH)
        entry.refinedROIRects.append(roiRect.insetBy(dx: -8, dy: -8))
        let obsBaseID = entry.nextOCRLineID
        entry.nextOCRLineID += 1000
        lock.unlock()

        guard let observations = Self.recognizeTextWithVision(
            pdfPage: pdfPage,
            pageSize: pageSize,
            regionRect: roiRect,
            enhanceContrast: true,
            targetLongEdge: 1200.0
        ), !observations.isEmpty else { return }

        let roiTokens = Self.fuseVectorAndVision(
            vectorTokens: [],
            garbledRatio: 0,
            observations: observations,
            regionRect: roiRect,
            pageSize: pageSize,
            imageRegions: [roiRect],
            isScanned: true,
            baseObsID: obsBaseID
        )
        guard !roiTokens.isEmpty else { return }

        lock.lock()
        var merged = entry.layout.tokens
        // Remove lower-confidence Vision tokens that fall cleanly inside higher-confidence ROI replacements
        merged.removeAll { old in
            guard old.source == .visionOCR, roiRect.contains(CGPoint(x: old.tightRect.midX, y: old.tightRect.midY)) else { return false }
            return roiTokens.contains { neu in
                let inter = old.tightRect.intersection(neu.tightRect)
                guard !inter.isNull else { return false }
                let minArea = max(1, min(old.tightRect.width * old.tightRect.height, neu.tightRect.width * neu.tightRect.height))
                return (inter.width * inter.height) > minArea * 0.25 && neu.confidence >= old.confidence - 0.05
            }
        }
        // Keep existing tokens outside ROI / not superseded, plus any non-overlapping ROI discoveries
        for neu in roiTokens {
            let duplicated = merged.contains { old in
                let inter = old.tightRect.intersection(neu.tightRect)
                guard !inter.isNull else { return false }
                let minArea = max(1, min(old.tightRect.width * old.tightRect.height, neu.tightRect.width * neu.tightRect.height))
                return (inter.width * inter.height) > minArea * 0.35
            }
            if !duplicated {
                merged.append(neu)
            }
        }
        entry.layout = Self.assembleLayout(
            pageSize: pageSize,
            tokens: merged,
            imageRegions: entry.layout.imageRegions,
            garbledRatio: Self.computeGarbledRatio(merged),
            isScannedPage: entry.layout.isScannedPage,
            hasVisionSupplement: true
        )
        lock.unlock()
    }

    // MARK: - Tier 2: On-Device Vision ML Recognizer & Spatial Fusion

    private static let visionCustomWords: [String] = [
        "PNP", "NPN", "IGBT", "MOSFET", "SPWM", "PWM", "RCD", "Buck", "Boost",
        "Vcc", "Uin", "Uo", "Uce", "Ud", "Id", "IG", "Ic", "RLd", "DFW", "kHz", "MHz",
        "（Ⅰ）", "（Ⅱ）", "（Ⅲ）", "（Ⅳ）"
    ]

    private static func recognizeTextWithVision(
        pdfPage: PDFPage,
        pageSize: CGSize,
        regionRect: CGRect,
        enhanceContrast: Bool,
        targetLongEdge: CGFloat
    ) -> [VNRecognizedTextObservation]? {
        guard let cgPage = pdfPage.pageRef,
              pageSize.width > 4, pageSize.height > 4,
              regionRect.width > 4, regionRect.height > 4 else { return nil }

        return autoreleasepool { () -> [VNRecognizedTextObservation]? in
            let maxRegionDim = max(regionRect.width, regionRect.height)
            let scale = min(5.5, max(1.8, targetLongEdge / maxRegionDim))
            let pxW = max(64, Int((regionRect.width * scale).rounded()))
            let pxH = max(64, Int((regionRect.height * scale).rounded()))

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: pxW,
                height: pxH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return nil }

            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
            ctx.scaleBy(x: CGFloat(pxW) / regionRect.width, y: CGFloat(pxH) / regionRect.height)
            // Map top-left page `regionRect` into CGContext Y-up coordinates
            ctx.translateBy(x: -regionRect.minX, y: regionRect.maxY - pageSize.height)
            ctx.concatenate(cgPage.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: pageSize), rotate: 0, preserveAspectRatio: true))
            ctx.drawPDFPage(cgPage)

            guard var cgImage = ctx.makeImage() else { return nil }
            if enhanceContrast, let enhanced = enhanceScannedImageForOCR(cgImage) {
                cgImage = enhanced
            }

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = true
            request.minimumTextHeight = 0.0055
            request.customWords = visionCustomWords
            if #available(iOS 16.0, *) {
                request.revision = VNRecognizeTextRequestRevision3
            }
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try? handler.perform([request])
            return request.results
        }
    }

    private static func enhanceScannedImageForOCR(_ image: CGImage) -> CGImage? {
        var ci = CIImage(cgImage: image)
        if let controls = CIFilter(name: "CIColorControls") {
            controls.setValue(ci, forKey: kCIInputImageKey)
            controls.setValue(0.0, forKey: kCIInputSaturationKey)
            controls.setValue(1.22, forKey: kCIInputContrastKey)
            controls.setValue(0.04, forKey: kCIInputBrightnessKey)
            if let out = controls.outputImage { ci = out }
        }
        if let unsharp = CIFilter(name: "CIUnsharpMask") {
            unsharp.setValue(ci, forKey: kCIInputImageKey)
            unsharp.setValue(1.1, forKey: kCIInputRadiusKey)
            unsharp.setValue(0.42, forKey: kCIInputIntensityKey)
            if let out = unsharp.outputImage { ci = out }
        }
        return sharedCIContext.createCGImage(ci, from: ci.extent)
    }

    private static func fuseVectorAndVision(
        vectorTokens: [GlyphToken],
        garbledRatio: Double,
        observations: [VNRecognizedTextObservation],
        regionRect: CGRect,
        pageSize: CGSize,
        imageRegions: [CGRect],
        isScanned: Bool,
        baseObsID: Int
    ) -> [GlyphToken] {
        var result = vectorTokens

        // 1. Repair garbled vector tokens (broken /ToUnicode CMap) using spatially aligned Vision text.
        if garbledRatio > 0.05 && !vectorTokens.isEmpty {
            for idx in result.indices where Self.isGarbledText(result[idx].text) {
                let tokRect = result[idx].tightRect
                var bestObs: VNRecognizedTextObservation?
                var bestOverlap: CGFloat = 0
                for obs in observations {
                    let obsRect = pageRect(fromVision: obs.boundingBox, regionRect: regionRect)
                    let inter = obsRect.intersection(tokRect)
                    if !inter.isNull && (inter.width * inter.height) > bestOverlap {
                        bestOverlap = inter.width * inter.height
                        bestObs = obs
                    }
                }
                if let obs = bestObs, let cand = obs.topCandidates(1).first {
                    let str = cand.string
                    var bestChar: String?
                    var bestDist = CGFloat.greatestFiniteMagnitude
                    var cursor = str.startIndex
                    while cursor < str.endIndex {
                        let next = str.index(after: cursor)
                        let sub = String(str[cursor..<next])
                        if !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           let box = try? cand.boundingBox(for: cursor..<next)?.boundingBox {
                            let cRect = pageRect(fromVision: box, regionRect: regionRect)
                            let d = hypot(cRect.midX - tokRect.midX, cRect.midY - tokRect.midY)
                            if d < bestDist && d < max(14, tokRect.height * 1.4) {
                                bestDist = d
                                bestChar = sub
                            }
                        }
                        cursor = next
                    }
                    if let bestChar {
                        result[idx].text = bestChar
                    }
                }
            }
        }

        // 2. Append Vision OCR tokens for scanned pages, embedded raster diagrams, or missing vector glyphs.
        for (obsIdx, obs) in observations.enumerated() {
            guard let cand = obs.topCandidates(1).first, !cand.string.isEmpty else { continue }
            let obsRect = pageRect(fromVision: obs.boundingBox, regionRect: regionRect)
            guard obsRect.width > 1, obsRect.height > 1 else { continue }

            let insideImage = isScanned || imageRegions.contains { $0.intersects(obsRect) }
            if !vectorTokens.isEmpty && !insideImage && garbledRatio <= 0.12 {
                let vectorCover = result.filter { tok in
                    !Self.isGarbledText(tok.text) && tok.tightRect.intersects(obsRect.insetBy(dx: -2, dy: -2))
                }
                let coveredW = vectorCover.reduce(CGFloat(0)) { $0 + $1.tightRect.intersection(obsRect).width }
                if coveredW >= obsRect.width * 0.25 {
                    continue
                }
            }

            let isVertical = obsRect.height > obsRect.width * 2.0 && cand.string.count >= 3
            let obsLineID = baseObsID + obsIdx
            let str = cand.string
            var charBoxes: [(String, CGRect)] = []
            var cursor = str.startIndex
            while cursor < str.endIndex {
                let next = str.index(after: cursor)
                let sub = String(str[cursor..<next])
                if !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let cRect: CGRect
                    if let quad = try? cand.boundingBox(for: cursor..<next) {
                        // Use true quadrilateral Y bounds at the character's X position so 1°-4° tilted scans
                        // never bloat character heights to the full slanted line observation height!
                        cRect = quadLocalRect(from: quad, regionRect: regionRect)
                    } else {
                        let frac0 = CGFloat(str.distance(from: str.startIndex, to: cursor)) / CGFloat(max(1, str.count))
                        let frac1 = CGFloat(str.distance(from: str.startIndex, to: next)) / CGFloat(max(1, str.count))
                        cRect = CGRect(
                            x: obsRect.minX + frac0 * obsRect.width,
                            y: obsRect.minY,
                            width: max(1.5, (frac1 - frac0) * obsRect.width),
                            height: obsRect.height
                        )
                    }
                    let overlapsValidVector = result.contains { tok in
                        guard tok.source == .cgpdf, !Self.isGarbledText(tok.text) else { return false }
                        let inter = tok.tightRect.intersection(cRect)
                        guard !inter.isNull else { return false }
                        let area = cRect.width * cRect.height
                        return area > 0 && (inter.width * inter.height) > area * 0.35
                    }
                    if !overlapsValidVector {
                        charBoxes.append((sub, cRect))
                    }
                }
                cursor = next
            }

            guard !charBoxes.isEmpty else { continue }
            // Estimate clean per-character line height from non-dot character boxes inside this observation
            let coreHeights = charBoxes
                .filter { !Self.isLeaderOrDot($0.0) }
                .map { isVertical ? $0.1.width : $0.1.height }
                .sorted()
            let robustCharH: CGFloat
            if !coreHeights.isEmpty {
                robustCharH = max(5.0, coreHeights[min(coreHeights.count - 1, Int(CGFloat(coreHeights.count - 1) * 0.80))])
            } else {
                robustCharH = max(5.0, min(obsRect.height, 14.0))
            }

            for (ch, cRect) in charBoxes {
                let normRect: CGRect
                let baseY: CGFloat
                let estFont: CGFloat
                if isVertical {
                    normRect = CGRect(x: obsRect.minX, y: cRect.minY, width: obsRect.width, height: max(2.0, cRect.height))
                    estFont = max(4.0, obsRect.width / 1.16)
                    baseY = cRect.midY
                } else {
                    let effH = max(robustCharH, cRect.height)
                    let midY = cRect.midY
                    normRect = CGRect(x: cRect.minX, y: midY - effH * 0.5, width: max(1.0, cRect.width), height: effH)
                    estFont = max(4.0, effH / 1.16)
                    baseY = normRect.maxY - effH * 0.22
                }
                result.append(GlyphToken(
                    rect: normRect,
                    tightRect: cRect,
                    text: ch,
                    fontSize: estFont,
                    baselineY: baseY,
                    isDotLeader: Self.isLeaderOrDot(ch),
                    source: .visionOCR,
                    confidence: cand.confidence,
                    ocrLineID: obsLineID,
                    isVerticalText: isVertical
                ))
            }
        }
        return result
    }

    private static func quadLocalRect(from quad: VNRectangleObservation, regionRect: CGRect) -> CGRect {
        let pts = [quad.topLeft, quad.topRight, quad.bottomLeft, quad.bottomRight]
        let minX = (pts.map(\.x).min() ?? quad.boundingBox.minX) * regionRect.width + regionRect.minX
        let maxX = (pts.map(\.x).max() ?? quad.boundingBox.maxX) * regionRect.width + regionRect.minX
        let topNorm = max(quad.topLeft.y, quad.topRight.y)
        let botNorm = min(quad.bottomLeft.y, quad.bottomRight.y)
        let minY = (1.0 - topNorm) * regionRect.height + regionRect.minY
        let maxY = (1.0 - botNorm) * regionRect.height + regionRect.minY
        return CGRect(
            x: minX,
            y: minY,
            width: max(0.8, maxX - minX),
            height: max(1.0, maxY - minY)
        )
    }

    private static func pageRect(fromVision vr: CGRect, regionRect: CGRect) -> CGRect {
        let minX = vr.minX * regionRect.width + regionRect.minX
        let minY = (1.0 - vr.maxY) * regionRect.height + regionRect.minY
        return CGRect(
            x: minX,
            y: minY,
            width: max(0.5, vr.width * regionRect.width),
            height: max(0.5, vr.height * regionRect.height)
        )
    }

    // MARK: - Tier 3 Fallback (Safe PDFKit 1-Char Selection)

    private func extractPDFKitFallbackTokens(for pdfPage: PDFPage, pageSize: CGSize) -> [GlyphToken] {
        let count = pdfPage.numberOfCharacters
        guard count > 0, count <= 12_000 else { return [] }
        let crop = pdfPage.bounds(for: .cropBox)
        var tokens: [GlyphToken] = []
        tokens.reserveCapacity(count)
        for idx in 0..<count {
            guard let sel = pdfPage.selection(for: NSRange(location: idx, length: 1)),
                  let raw = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            let b = sel.bounds(for: pdfPage)
            guard !b.isNull, !b.isEmpty, b.width > 0.15, b.height > 0.15 else { continue }
            let r = CGRect(
                x: b.minX - crop.minX,
                y: crop.height - (b.maxY - crop.minY),
                width: b.width,
                height: b.height
            )
            let estFont = r.height / 1.16
            tokens.append(GlyphToken(
                rect: r,
                tightRect: r,
                text: Self.normalizeUnicode(raw),
                fontSize: estFont,
                baselineY: r.maxY - r.height * 0.22,
                isDotLeader: Self.isLeaderOrDot(raw),
                source: .pdfKit
            ))
        }
        return tokens
    }

    // MARK: - Visual Line Clustering & Column Ordering

    private static func assembleLayout(
        pageSize: CGSize,
        tokens: [GlyphToken],
        imageRegions: [CGRect],
        garbledRatio: Double,
        isScannedPage: Bool,
        hasVisionSupplement: Bool
    ) -> PageLayout {
        guard !tokens.isEmpty else {
            return PageLayout(
                pageSize: pageSize,
                tokens: [],
                lines: [],
                tokenLineIndex: [],
                tokenLocalIndex: [],
                imageRegions: imageRegions,
                garbledRatio: garbledRatio,
                isScannedPage: isScannedPage,
                hasVisionSupplement: hasVisionSupplement
            )
        }

        // Preserve vertical sidebar labels (e.g. rotated margin text on exam scans) in separate vertical lines
        let verticalGroups = Dictionary(grouping: tokens.filter { $0.isVerticalText && $0.ocrLineID >= 0 }, by: \.ocrLineID)
        let horizontalTokens = tokens.filter { !($0.isVerticalText && $0.ocrLineID >= 0) }

        // 1. Cluster horizontal tokens into baseline rows (preserving OCR line IDs & tracking gentle scan skew)
        struct LineAccum {
            var tokens: [GlyphToken]
            var baseY: CGFloat
            var rightBaseY: CGFloat
            var rightMaxX: CGFloat
            var top: CGFloat
            var bot: CGFloat
            var coreFontSize: CGFloat
            var coreWeight: Int
            var coreNormRects: [CGRect]
            var ocrLineIDs: Set<Int>
        }

        let preSorted = horizontalTokens.sorted { a, b in
            if abs(a.baselineY - b.baselineY) > 1.2 { return a.baselineY < b.baselineY }
            return a.tightRect.minX < b.tightRect.minX
        }

        var accums: [LineAccum] = []
        for tok in preSorted {
            var bestIdx: Int?
            var bestScore: CGFloat = -CGFloat.greatestFiniteMagnitude
            for li in accums.indices {
                let acc = accums[li]
                if tok.ocrLineID >= 0 && acc.ocrLineIDs.contains(tok.ocrLineID) {
                    bestIdx = li
                    break
                }
                let minFont = max(3.0, min(acc.coreFontSize, tok.fontSize))
                // For scanned lines with gentle 1°-4° skew, compare against nearby right-edge token baseline too
                let nearRight = tok.tightRect.minX >= acc.rightMaxX - minFont * 2.0
                    && tok.tightRect.minX <= acc.rightMaxX + minFont * 8.0
                let refBaseY = (tok.source == .visionOCR && nearRight) ? acc.rightBaseY : acc.baseY
                let baseDiff = abs(refBaseY - tok.baselineY)
                let vOv = min(acc.bot, tok.rect.maxY) - max(acc.top, tok.rect.minY)
                let minH = max(2.5, min(acc.bot - acc.top, tok.rect.height))
                if baseDiff <= max(2.5, minFont * 0.36) || vOv > minH * 0.30 {
                    let score = vOv - baseDiff * 1.5
                    if score > bestScore {
                        bestScore = score
                        bestIdx = li
                    }
                }
            }
            if let li = bestIdx {
                accums[li].tokens.append(tok)
                if tok.ocrLineID >= 0 { accums[li].ocrLineIDs.insert(tok.ocrLineID) }
                if tok.tightRect.maxX > accums[li].rightMaxX {
                    accums[li].rightMaxX = tok.tightRect.maxX
                    accums[li].rightBaseY = tok.baselineY
                }
                if !tok.isDotLeader {
                    let n = CGFloat(accums[li].coreWeight)
                    accums[li].baseY = (accums[li].baseY * n + tok.baselineY) / (n + 1)
                    accums[li].coreFontSize = (accums[li].coreFontSize * n + tok.fontSize) / (n + 1)
                    accums[li].coreWeight += 1
                    accums[li].coreNormRects.append(tok.rect)
                    accums[li].top = min(accums[li].top, tok.rect.minY)
                    accums[li].bot = max(accums[li].bot, tok.rect.maxY)
                }
            } else {
                accums.append(LineAccum(
                    tokens: [tok],
                    baseY: tok.baselineY,
                    rightBaseY: tok.baselineY,
                    rightMaxX: tok.tightRect.maxX,
                    top: tok.rect.minY,
                    bot: tok.rect.maxY,
                    coreFontSize: tok.fontSize,
                    coreWeight: tok.isDotLeader ? 0 : 1,
                    coreNormRects: tok.isDotLeader ? [] : [tok.rect],
                    ocrLineIDs: tok.ocrLineID >= 0 ? [tok.ocrLineID] : []
                ))
            }
        }

        // Compute robust coreTop/coreBottom (immune to dot leaders and single giant/tiny glyph outliers)
        var rawLines: [VisualLine] = accums.compactMap { acc in
            let lineTokens = acc.tokens.sorted { $0.tightRect.minX < $1.tightRect.minX }
            guard !lineTokens.isEmpty else { return nil }
            var coreTop = acc.top
            var coreBot = acc.bot
            if !acc.coreNormRects.isEmpty {
                let hs = acc.coreNormRects.map(\.height).sorted()
                let maxCoreH = hs.last ?? 10
                let filtered = acc.coreNormRects.filter { $0.height >= maxCoreH * 0.62 }
                let pool = filtered.isEmpty ? acc.coreNormRects : filtered
                let tops = pool.map(\.minY).sorted()
                let bots = pool.map(\.maxY).sorted()
                coreTop = tops[min(tops.count - 1, max(0, Int(CGFloat(tops.count - 1) * 0.15)))]
                coreBot = bots[min(bots.count - 1, max(0, Int(CGFloat(bots.count - 1) * 0.85)))]
            }
            if coreBot - coreTop < 4.0 {
                let estH = max(4.0, acc.coreFontSize * 1.16)
                coreTop = acc.baseY - estH * 0.78
                coreBot = coreTop + estH
            }
            let minX = lineTokens.first!.tightRect.minX
            let maxX = lineTokens.last!.tightRect.maxX
            return VisualLine(
                tokens: lineTokens,
                bounds: CGRect(x: minX, y: coreTop, width: max(1, maxX - minX), height: coreBot - coreTop),
                coreTop: coreTop,
                coreBottom: coreBot,
                baselineY: acc.baseY,
                fontSize: acc.coreFontSize,
                tokenRange: 0..<0
            )
        }

        rawLines.sort { $0.midY < $1.midY }

        // 2. Fold tiny inline stacked fraction denominators / subscripts into parent line
        //    (e.g., "2/3 Vcc", "1/3 Vcc") so they don't spawn stray single-digit horizontal bands.
        var foldedLines: [VisualLine] = []
        for line in rawLines {
            if line.tokens.count <= 4,
               line.bounds.width < max(26, line.height * 2.4),
               let prevIdx = foldedLines.indices.last(where: { pi in
                   let p = foldedLines[pi]
                   let dy = line.coreTop - p.coreBottom
                   let horizContained = line.bounds.midX >= p.bounds.minX - 6 && line.bounds.midX <= p.bounds.maxX + 6
                   return horizContained && dy >= -4 && dy <= p.height * 0.85
               }) {
                var merged = foldedLines[prevIdx].tokens + line.tokens
                merged.sort { $0.tightRect.minX < $1.tightRect.minX }
                foldedLines[prevIdx].tokens = merged
                foldedLines[prevIdx].bounds = foldedLines[prevIdx].bounds.union(line.bounds)
            } else {
                foldedLines.append(line)
            }
        }
        rawLines = foldedLines

        // 3. Column-aware ordering: split across a true central multi-line gutter (e.g., 2-column papers),
        //    while preserving full-width TOC / table / heading lines!
        rawLines = orderLinesColumnAware(rawLines, pageWidth: pageSize.width)

        // 4. Resolve tiny vertical overlaps between stacked lines
        if rawLines.count > 1 {
            let order = rawLines.indices.sorted {
                if abs(rawLines[$0].midY - rawLines[$1].midY) > 1.0 {
                    return rawLines[$0].midY < rawLines[$1].midY
                }
                return rawLines[$0].bounds.minX < rawLines[$1].bounds.minX
            }
            for k in 1..<order.count {
                let pi = order[k - 1]
                let ci = order[k]
                let a = rawLines[pi]
                let b = rawLines[ci]
                let hOv = min(a.bounds.maxX, b.bounds.maxX) - max(a.bounds.minX, b.bounds.minX)
                guard hOv > -4 else { continue }
                let minGap: CGFloat = 0.45
                let gap = b.coreTop - a.coreBottom
                if gap < minGap && gap > -a.height * 0.5 {
                    let trim = (minGap - gap) * 0.5
                    let tA = min(trim, max(0, (a.height - 4.0) * 0.12))
                    let tB = min(trim, max(0, (b.height - 4.0) * 0.12))
                    rawLines[pi].coreBottom = max(a.coreTop + 4.0, a.coreBottom - tA)
                    rawLines[ci].coreTop = min(b.coreBottom - 4.0, b.coreTop + tB)
                }
            }
        }

        // Re-attach vertical text blocks cleanly sorted top-to-bottom
        for (_, vToks) in verticalGroups {
            let sortedV = vToks.sorted { $0.tightRect.minY < $1.tightRect.minY }
            guard let first = sortedV.first else { continue }
            let box = sortedV.reduce(first.rect) { $0.union($1.rect) }
            rawLines.append(VisualLine(
                tokens: sortedV,
                bounds: box,
                coreTop: box.minY,
                coreBottom: box.maxY,
                baselineY: box.midY,
                fontSize: first.fontSize,
                tokenRange: 0..<0,
                isVertical: true
            ))
        }

        // 5. Flatten into 1:1 indexed token + line tables
        var flatTokens: [GlyphToken] = []
        var tokenLineIdx: [Int] = []
        var tokenLocalIdx: [Int] = []
        flatTokens.reserveCapacity(tokens.count)
        tokenLineIdx.reserveCapacity(tokens.count)
        tokenLocalIdx.reserveCapacity(tokens.count)

        for li in rawLines.indices {
            let start = flatTokens.count
            for (localIdx, tok) in rawLines[li].tokens.enumerated() {
                flatTokens.append(tok)
                tokenLineIdx.append(li)
                tokenLocalIdx.append(localIdx)
            }
            rawLines[li].tokenRange = start..<flatTokens.count
        }

        return PageLayout(
            pageSize: pageSize,
            tokens: flatTokens,
            lines: rawLines,
            tokenLineIndex: tokenLineIdx,
            tokenLocalIndex: tokenLocalIdx,
            imageRegions: imageRegions,
            garbledRatio: garbledRatio,
            isScannedPage: isScannedPage,
            hasVisionSupplement: hasVisionSupplement
        )
    }

    /// Detects two-column academic layouts without breaking TOC rows or wide headings.
    private static func orderLinesColumnAware(_ lines: [VisualLine], pageWidth: CGFloat) -> [VisualLine] {
        guard lines.count >= 8, pageWidth > 120 else { return lines }
        let midLo = pageWidth * 0.34
        let midHi = pageWidth * 0.66
        let minGutterW: CGFloat = 22.0

        var bestGutterMid: CGFloat?
        var bestSplitCount = 0
        var candidateX = midLo
        while candidateX <= midHi {
            var splitCount = 0
            for line in lines {
                let leftHas = line.tokens.contains { $0.tightRect.maxX <= candidateX - minGutterW * 0.5 }
                let rightHas = line.tokens.contains { $0.tightRect.minX >= candidateX + minGutterW * 0.5 }
                let bridges = line.tokens.contains { $0.tightRect.maxX > candidateX - minGutterW * 0.5 && $0.tightRect.minX < candidateX + minGutterW * 0.5 }
                if leftHas && rightHas && !bridges {
                    splitCount += 1
                }
            }
            if splitCount >= 4 && splitCount > bestSplitCount {
                bestSplitCount = splitCount
                bestGutterMid = candidateX
            }
            candidateX += 10.0
        }

        guard let gutterX = bestGutterMid else { return lines }

        // Group vertically contiguous multi-column blocks while keeping full-width spanning lines intact
        var out: [VisualLine] = []
        var colLeft: [VisualLine] = []
        var colRight: [VisualLine] = []
        func flushColumns() {
            out.append(contentsOf: colLeft)
            out.append(contentsOf: colRight)
            colLeft.removeAll(keepingCapacity: true)
            colRight.removeAll(keepingCapacity: true)
        }

        for line in lines {
            let bridges = line.tokens.contains { $0.tightRect.maxX > gutterX - minGutterW * 0.5 && $0.tightRect.minX < gutterX + minGutterW * 0.5 }
            if bridges {
                flushColumns()
                out.append(line)
                continue
            }
            let leftToks = line.tokens.filter { $0.tightRect.midX < gutterX }
            let rightToks = line.tokens.filter { $0.tightRect.midX >= gutterX }
            if !leftToks.isEmpty && rightToks.isEmpty && line.bounds.maxX <= gutterX + 4 {
                colLeft.append(line)
            } else if leftToks.isEmpty && !rightToks.isEmpty && line.bounds.minX >= gutterX - 4 {
                colRight.append(line)
            } else if !leftToks.isEmpty && !rightToks.isEmpty {
                var lLine = line
                lLine.tokens = leftToks
                lLine.bounds = CGRect(
                    x: leftToks.first!.tightRect.minX,
                    y: line.coreTop,
                    width: max(1, leftToks.last!.tightRect.maxX - leftToks.first!.tightRect.minX),
                    height: line.height
                )
                var rLine = line
                rLine.tokens = rightToks
                rLine.bounds = CGRect(
                    x: rightToks.first!.tightRect.minX,
                    y: line.coreTop,
                    width: max(1, rightToks.last!.tightRect.maxX - rightToks.first!.tightRect.minX),
                    height: line.height
                )
                colLeft.append(lLine)
                colRight.append(rLine)
            } else {
                flushColumns()
                out.append(line)
            }
        }
        flushColumns()
        return out
    }

    // MARK: - Spatial Hit-Testing & Band Construction

    private func nearestTokenIndex(
        in layout: PageLayout,
        near pt: CGPoint,
        maxVerticalDist: CGFloat?
    ) -> Int? {
        guard !layout.lines.isEmpty else { return nil }
        // 1. Direct or generously padded hit within matching visual line(s)
        var candidateLines: [(Int, CGFloat)] = []
        for (li, line) in layout.lines.enumerated() {
            let charSize = line.isVertical ? line.bounds.width : line.height
            let vPad = maxVerticalDist ?? max(5.0, charSize * 0.42)
            let hPad = max(8.0, charSize * 0.65)
            guard pt.y >= line.coreTop - vPad && pt.y <= line.coreBottom + vPad else { continue }
            guard pt.x >= line.bounds.minX - hPad && pt.x <= line.bounds.maxX + hPad else { continue }
            let dy = max(0, max(line.coreTop - pt.y, pt.y - line.coreBottom))
            let dx = max(0, max(line.bounds.minX - pt.x, pt.x - line.bounds.maxX))
            candidateLines.append((li, dy * 3.0 + dx * (line.isVertical ? 3.0 : 0.35)))
        }
        guard let bestLineIdx = candidateLines.min(by: { $0.1 < $1.1 })?.0 else {
            return nil
        }
        return nearestTokenIndexOnLine(bestLineIdx, near: pt, in: layout)
    }

    private func nearestTokenIndexOnLine(_ lineIdx: Int, near pt: CGPoint, in layout: PageLayout) -> Int {
        let line = layout.lines[lineIdx]
        var bestLocal = 0
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (localIdx, tok) in line.tokens.enumerated() {
            let dist: CGFloat
            if line.isVertical {
                if pt.y < tok.tightRect.minY { dist = tok.tightRect.minY - pt.y }
                else if pt.y > tok.tightRect.maxY { dist = pt.y - tok.tightRect.maxY }
                else { dist = 0 }
            } else {
                if pt.x < tok.tightRect.minX { dist = tok.tightRect.minX - pt.x }
                else if pt.x > tok.tightRect.maxX { dist = pt.x - tok.tightRect.maxX }
                else { dist = 0 }
            }
            if dist < bestDist {
                bestDist = dist
                bestLocal = localIdx
                if dist == 0 { break }
            }
        }
        return line.tokenRange.lowerBound + bestLocal
    }

    private func buildBandsAndText(
        from loGlobal: Int,
        to hiGlobal: Int,
        in layout: PageLayout
    ) -> (bands: [CGRect], text: String) {
        guard loGlobal >= 0, hiGlobal < layout.tokens.count, loGlobal <= hiGlobal else {
            return ([], "")
        }
        let loLine = layout.tokenLineIndex[loGlobal]
        let hiLine = layout.tokenLineIndex[hiGlobal]
        var bands: [CGRect] = []
        var textLines: [String] = []
        let padX: CGFloat = 0.5

        for li in loLine...hiLine {
            let line = layout.lines[li]
            let localLo = li == loLine ? layout.tokenLocalIndex[loGlobal] : 0
            let localHi = li == hiLine ? layout.tokenLocalIndex[hiGlobal] : line.tokens.count - 1
            guard localLo <= localHi, localLo >= 0, localHi < line.tokens.count else { continue }
            let slice = line.tokens[localLo...localHi]
            if line.isVertical {
                textLines.append(slice.map(\.text).joined())
                let y0 = max(0, slice.first!.tightRect.minY - padX)
                let y1 = min(layout.pageSize.height, slice.last!.tightRect.maxY + padX)
                bands.append(CGRect(x: line.bounds.minX, y: y0, width: max(2.0, line.bounds.width), height: max(2.0, y1 - y0)))
                continue
            }
            textLines.append(Self.buildLineText(tokens: slice, lineHeight: line.height))

            // Split same-line band ONLY across huge whitespace gaps (> max(48pt, line.height * 4.2)),
            // so TOC titles + tabs ("附件四     Keil5") & dates ("2026 年 09 月") stay cleanly unified
            // while wide detached columns/captions split neatly.
            let splitGap = max(48.0, line.height * 4.2)
            var segMinX = slice.first!.tightRect.minX
            var segMaxX = slice.first!.tightRect.maxX
            var prev = slice.first!
            for tok in slice.dropFirst() {
                let gap = tok.tightRect.minX - prev.tightRect.maxX
                if gap > splitGap {
                    let x0 = max(0, segMinX - padX)
                    let x1 = min(layout.pageSize.width, segMaxX + padX)
                    bands.append(CGRect(x: x0, y: line.coreTop, width: max(1.5, x1 - x0), height: line.height))
                    segMinX = tok.tightRect.minX
                    segMaxX = tok.tightRect.maxX
                } else {
                    segMinX = min(segMinX, tok.tightRect.minX)
                    segMaxX = max(segMaxX, tok.tightRect.maxX)
                }
                prev = tok
            }
            let x0 = max(0, segMinX - padX)
            let x1 = min(layout.pageSize.width, segMaxX + padX)
            bands.append(CGRect(x: x0, y: line.coreTop, width: max(1.5, x1 - x0), height: line.height))
        }
        return (bands, textLines.joined(separator: "\n"))
    }

    private static func buildLineText(tokens: ArraySlice<GlyphToken>, lineHeight: CGFloat) -> String {
        guard let first = tokens.first else { return "" }
        var out = first.text
        var prev = first
        let asciiThreshold = max(1.5, lineHeight * 0.22)
        let cjkThreshold = max(6.0, lineHeight * 0.78)
        for tok in tokens.dropFirst() {
            let gap = tok.tightRect.minX - prev.tightRect.maxX
            let bothCJKOrPunct = (isCJKOrFullWidthPunct(prev.text) || isCJKOrFullWidthPunct(tok.text))
            let threshold = bothCJKOrPunct ? cjkThreshold : asciiThreshold
            if gap > threshold {
                out.append(" ")
            }
            out.append(tok.text)
            prev = tok
        }
        return out
    }

    // MARK: - Character Classifiers & Unicode Normalization

    private static func isCJKOrFullWidthPunct(_ s: String) -> Bool {
        guard let scalar = s.unicodeScalars.first else { return false }
        let v = scalar.value
        return (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0x3000 && v <= 0x303F)
            || (v >= 0xFF00 && v <= 0xFFEF)
    }

    private static func isASCIIWordChar(_ s: String) -> Bool {
        guard s.count == 1, let scalar = s.unicodeScalars.first else { return false }
        return (scalar >= "0" && scalar <= "9")
            || (scalar >= "A" && scalar <= "Z")
            || (scalar >= "a" && scalar <= "z")
            || scalar == "_" || scalar == "°" || scalar == "Ω" || scalar == "α"
    }

    private static func shouldJoinWordToken(left: GlyphToken, right: GlyphToken, lineHeight: CGFloat) -> Bool {
        let gap = right.tightRect.minX - left.tightRect.maxX
        guard gap < max(3.0, lineHeight * 0.28) else { return false }
        let lWord = isASCIIWordChar(left.text)
        let rWord = isASCIIWordChar(right.text)
        if lWord && rWord { return true }
        // Allow single '-' or '.' or '%' inside values like "STC-ISP", "1.1", "20%", "45°"
        if lWord && (right.text == "." || right.text == "-" || right.text == "%") { return true }
        if (left.text == "." || left.text == "-") && rWord && left.tightRect.width <= lineHeight * 0.7 { return true }
        return false
    }

    static func isLeaderOrDot(_ s: String) -> Bool {
        guard s.count == 1, let ch = s.first else { return false }
        return ch == "." || ch == "·" || ch == "…" || ch == "_" || ch == "—" || ch == "~"
            || ch == "," || ch == "、" || ch == "。" || ch == "，" || ch == "．"
    }

    private static func isGarbledText(_ s: String) -> Bool {
        if s.isEmpty { return true }
        for scalar in s.unicodeScalars {
            if scalar == "\u{FFFD}" || scalar.value == 0 { return true }
            if scalar.value >= 0xE000 && scalar.value <= 0xF8FF { return true }
        }
        return false
    }

    private static func computeGarbledRatio(_ tokens: [GlyphToken]) -> Double {
        guard !tokens.isEmpty else { return 0 }
        let bad = tokens.reduce(0) { $0 + (isGarbledText($1.text) ? 1 : 0) }
        return Double(bad) / Double(tokens.count)
    }

    /// Maps Windows Symbol / WPS equation PUA glyphs (U+F020..U+F0FF) to standard Unicode.
    static func normalizeUnicode(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            if let mapped = symbolPUAMap[scalar.value] {
                out.append(mapped)
            } else if scalar.value == 0xFB01 {
                out.append("fi")
            } else if scalar.value == 0xFB02 {
                out.append("fl")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static let symbolPUAMap: [UInt32: String] = [
        0xF020: " ", 0xF02B: "+", 0xF02D: "-", 0xF02F: "/", 0xF03D: "=",
        0xF03C: "<", 0xF03E: ">", 0xF0A3: "≤", 0xF0B3: "≥", 0xF0B9: "≠",
        0xF0BB: "≈", 0xF0B4: "×", 0xF0B8: "÷", 0xF0B1: "±", 0xF0D7: "×",
        0xF061: "α", 0xF062: "β", 0xF067: "γ", 0xF064: "δ", 0xF065: "ε",
        0xF06D: "μ", 0xF070: "π", 0xF072: "ρ", 0xF073: "σ", 0xF074: "τ",
        0xF066: "φ", 0xF077: "ω", 0xF057: "Ω", 0xF044: "Δ", 0xF053: "Σ"
    ]
}

// MARK: - Tier 1: CoreGraphics CGPDF Content-Stream Extractor

private enum CGPDFTextExtractor {
    private static let maxGlyphsPerPage = 60_000
    private static let maxXObjectDepth = 8

    struct FontMetrics {
        let isTwoByte: Bool
        let codeByteLengths: [Int]
        let toUnicode: [Int: String]
        let widths: [Int: CGFloat]
        let defaultWidth: CGFloat
        let simpleEncoding: [Int: String]
        let ascent: CGFloat     // Clamped normalized ascent (typically ~0.85..0.95)
        let descent: CGFloat    // Clamped normalized descent (typically ~-0.34..-0.22)
        let fontMatrixScale: CGFloat // 1.0 for normal fonts; scaled for Type3 fonts
    }

    final class ScanState {
        struct GState {
            var ctm: CGAffineTransform
            var fontName: String?
            var fontSize: CGFloat
            var charSpace: CGFloat
            var wordSpace: CGFloat
            var horizScale: CGFloat
            var leading: CGFloat
            var textRise: CGFloat
        }

        let pageSize: CGSize
        let baseCTM: CGAffineTransform
        var gstate: GState
        var gstack: [GState] = []
        var tm: CGAffineTransform = .identity
        var tlm: CGAffineTransform = .identity
        var currentStream: CGPDFContentStreamRef
        var fontCache: [String: FontMetrics] = [:]
        var tokens: [PDFTextLayoutEngine.GlyphToken] = []
        var imageRegions: [CGRect] = []
        var xobjectDepth: Int

        init(pageSize: CGSize, baseCTM: CGAffineTransform, stream: CGPDFContentStreamRef, depth: Int = 0) {
            self.pageSize = pageSize
            self.baseCTM = baseCTM
            self.currentStream = stream
            self.xobjectDepth = depth
            self.gstate = GState(
                ctm: baseCTM,
                fontName: nil,
                fontSize: 12.0,
                charSpace: 0,
                wordSpace: 0,
                horizScale: 100.0,
                leading: 0,
                textRise: 0
            )
        }

        func metrics(for fontName: String) -> FontMetrics? {
            if let cached = fontCache[fontName] { return cached }
            guard let fontObj = fontName.withCString({ cname in
                CGPDFContentStreamGetResource(currentStream, "Font", cname)
            }) else { return nil }
            var fontDict: CGPDFDictionaryRef?
            guard CGPDFObjectGetValue(fontObj, .dictionary, &fontDict), let fontDict else { return nil }
            let parsed = FontParser.parse(fontDict: fontDict)
            fontCache[fontName] = parsed
            return parsed
        }
    }

    private static let sharedOperatorTable: CGPDFOperatorTableRef? = {
        guard let table = CGPDFOperatorTableCreate() else { return nil }
        let ops: [(String, CGPDFOperatorCallback)] = [
            ("q", opSaveGState),
            ("Q", opRestoreGState),
            ("cm", opConcatCTM),
            ("Do", opDoXObject),
            ("BT", opBeginText),
            ("ET", opEndText),
            ("Tf", opSetFont),
            ("Tc", opSetCharSpace),
            ("Tw", opSetWordSpace),
            ("Tz", opSetHorizScale),
            ("TL", opSetLeading),
            ("Ts", opSetTextRise),
            ("Tm", opSetTextMatrix),
            ("Td", opMoveText),
            ("TD", opMoveTextSetLeading),
            ("T*", opNextLine),
            ("Tj", opShowText),
            ("TJ", opShowTextArray),
            ("'", opMoveNextShowText),
            ("\"", opMoveSetShowText)
        ]
        for (name, cb) in ops {
            name.withCString { CGPDFOperatorTableSetCallback(table, $0, cb) }
        }
        return table
    }()

    static func extract(from cgPage: CGPDFPage, pageSize: CGSize) -> (tokens: [PDFTextLayoutEngine.GlyphToken], imageRegions: [CGRect]) {
        guard let table = sharedOperatorTable else { return ([], []) }
        let baseCTM = cgPage.getDrawingTransform(
            .cropBox,
            rect: CGRect(origin: .zero, size: pageSize),
            rotate: 0,
            preserveAspectRatio: true
        )
        let stream = CGPDFContentStreamCreateWithPage(cgPage)
        let state = ScanState(pageSize: pageSize, baseCTM: baseCTM, stream: stream, depth: 0)
        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(state).toOpaque())
        CGPDFScannerScan(scanner)
        return (state.tokens, state.imageRegions)
    }

    // MARK: Operator Callbacks

    private static func state(from info: UnsafeMutableRawPointer?) -> ScanState? {
        guard let info else { return nil }
        return Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
    }

    private static func popNumber(_ scanner: CGPDFScannerRef) -> CGFloat? {
        var val: CGPDFReal = 0
        guard CGPDFScannerPopNumber(scanner, &val) else { return nil }
        return CGFloat(val)
    }

    private static let opSaveGState: CGPDFOperatorCallback = { _, info in
        guard let st = state(from: info) else { return }
        st.gstack.append(st.gstate)
    }

    private static let opRestoreGState: CGPDFOperatorCallback = { _, info in
        guard let st = state(from: info), let prev = st.gstack.popLast() else { return }
        st.gstate = prev
    }

    private static let opConcatCTM: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info),
              let ty = popNumber(scanner),
              let tx = popNumber(scanner),
              let d = popNumber(scanner),
              let c = popNumber(scanner),
              let b = popNumber(scanner),
              let a = popNumber(scanner) else { return }
        let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
        st.gstate.ctm = m.concatenating(st.gstate.ctm)
    }

    private static let opDoXObject: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info) else { return }
        var cname: UnsafePointer<CChar>?
        guard CGPDFScannerPopName(scanner, &cname), let cname else { return }
        guard let obj = CGPDFContentStreamGetResource(st.currentStream, "XObject", cname) else { return }
        var xstream: CGPDFStreamRef?
        guard CGPDFObjectGetValue(obj, .stream, &xstream), let xstream,
              let dict = CGPDFStreamGetDictionary(xstream) else { return }
        var subtypePtr: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dict, "Subtype", &subtypePtr), let subtypePtr else { return }
        let subtype = String(cString: subtypePtr)

        if subtype == "Image" {
            let corners = [
                CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0),
                CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)
            ].map { $0.applying(st.gstate.ctm) }
            let minX = corners.map(\.x).min() ?? 0
            let maxX = corners.map(\.x).max() ?? 0
            let minYUp = corners.map(\.y).min() ?? 0
            let maxYUp = corners.map(\.y).max() ?? 0
            let rect = CGRect(
                x: minX,
                y: st.pageSize.height - maxYUp,
                width: max(0, maxX - minX),
                height: max(0, maxYUp - minYUp)
            )
            if rect.width > 12 && rect.height > 12 {
                st.imageRegions.append(rect)
            }
            return
        }

        guard subtype == "Form", st.xobjectDepth < maxXObjectDepth, let table = sharedOperatorTable else { return }
        var formMatrix = CGAffineTransform.identity
        var matArr: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dict, "Matrix", &matArr), let matArr, CGPDFArrayGetCount(matArr) == 6 {
            var v = [CGFloat](repeating: 0, count: 6)
            for idx in 0..<6 {
                var num: CGPDFReal = 0
                if CGPDFArrayGetNumber(matArr, idx, &num) { v[idx] = CGFloat(num) }
            }
            formMatrix = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
        }
        var resDict: CGPDFDictionaryRef?
        let hasRes = CGPDFDictionaryGetDictionary(dict, "Resources", &resDict)
        let savedG = st.gstate
        let savedStream = st.currentStream
        let savedTm = st.tm
        let savedTlm = st.tlm
        let savedCache = st.fontCache

        st.gstate.ctm = formMatrix.concatenating(st.gstate.ctm)
        if hasRes, let resDict {
            let subStream = CGPDFContentStreamCreateWithStream(xstream, resDict, savedStream)
            st.currentStream = subStream
            st.fontCache = [:]
            st.xobjectDepth += 1
            let subScanner = CGPDFScannerCreate(subStream, table, Unmanaged.passUnretained(st).toOpaque())
            CGPDFScannerScan(subScanner)
            st.xobjectDepth -= 1
        }
        st.fontCache = savedCache
        st.currentStream = savedStream
        st.gstate = savedG
        st.tm = savedTm
        st.tlm = savedTlm
    }

    private static let opBeginText: CGPDFOperatorCallback = { _, info in
        guard let st = state(from: info) else { return }
        st.tm = .identity
        st.tlm = .identity
    }

    private static let opEndText: CGPDFOperatorCallback = { _, _ in }

    private static let opSetFont: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info), let sz = popNumber(scanner) else { return }
        var cname: UnsafePointer<CChar>?
        guard CGPDFScannerPopName(scanner, &cname), let cname else { return }
        st.gstate.fontName = String(cString: cname)
        st.gstate.fontSize = sz
    }

    private static let opSetCharSpace: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info), let v = popNumber(scanner) else { return }
        st.gstate.charSpace = v
    }

    private static let opSetWordSpace: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info), let v = popNumber(scanner) else { return }
        st.gstate.wordSpace = v
    }

    private static let opSetHorizScale: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info), let v = popNumber(scanner) else { return }
        st.gstate.horizScale = v
    }

    private static let opSetLeading: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info), let v = popNumber(scanner) else { return }
        st.gstate.leading = v
    }

    private static let opSetTextRise: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info), let v = popNumber(scanner) else { return }
        st.gstate.textRise = v
    }

    private static let opSetTextMatrix: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info),
              let ty = popNumber(scanner),
              let tx = popNumber(scanner),
              let d = popNumber(scanner),
              let c = popNumber(scanner),
              let b = popNumber(scanner),
              let a = popNumber(scanner) else { return }
        let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
        st.tm = m
        st.tlm = m
    }

    private static let opMoveText: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info), let ty = popNumber(scanner), let tx = popNumber(scanner) else { return }
        st.tlm = CGAffineTransform(translationX: tx, y: ty).concatenating(st.tlm)
        st.tm = st.tlm
    }

    private static let opMoveTextSetLeading: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info), let ty = popNumber(scanner), let tx = popNumber(scanner) else { return }
        st.gstate.leading = -ty
        st.tlm = CGAffineTransform(translationX: tx, y: ty).concatenating(st.tlm)
        st.tm = st.tlm
    }

    private static let opNextLine: CGPDFOperatorCallback = { _, info in
        guard let st = state(from: info) else { return }
        st.tlm = CGAffineTransform(translationX: 0, y: -st.gstate.leading).concatenating(st.tlm)
        st.tm = st.tlm
    }

    private static let opShowText: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info) else { return }
        var pdfStr: CGPDFStringRef?
        guard CGPDFScannerPopString(scanner, &pdfStr), let pdfStr else { return }
        emit(pdfString: pdfStr, into: st)
    }

    private static let opMoveNextShowText: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info) else { return }
        st.tlm = CGAffineTransform(translationX: 0, y: -st.gstate.leading).concatenating(st.tlm)
        st.tm = st.tlm
        var pdfStr: CGPDFStringRef?
        guard CGPDFScannerPopString(scanner, &pdfStr), let pdfStr else { return }
        emit(pdfString: pdfStr, into: st)
    }

    private static let opMoveSetShowText: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info) else { return }
        var pdfStr: CGPDFStringRef?
        guard CGPDFScannerPopString(scanner, &pdfStr), let pdfStr,
              let tc = popNumber(scanner),
              let tw = popNumber(scanner) else { return }
        st.gstate.wordSpace = tw
        st.gstate.charSpace = tc
        st.tlm = CGAffineTransform(translationX: 0, y: -st.gstate.leading).concatenating(st.tlm)
        st.tm = st.tlm
        emit(pdfString: pdfStr, into: st)
    }

    private static let opShowTextArray: CGPDFOperatorCallback = { scanner, info in
        guard let st = state(from: info) else { return }
        var arr: CGPDFArrayRef?
        guard CGPDFScannerPopArray(scanner, &arr), let arr else { return }
        let count = CGPDFArrayGetCount(arr)
        let tfs = st.gstate.fontSize
        let hScale = st.gstate.horizScale / 100.0
        for idx in 0..<count {
            var strRef: CGPDFStringRef?
            if CGPDFArrayGetString(arr, idx, &strRef), let strRef {
                emit(pdfString: strRef, into: st)
            } else {
                var num: CGPDFReal = 0
                if CGPDFArrayGetNumber(arr, idx, &num) {
                    let tx = -(CGFloat(num) / 1000.0) * tfs * hScale
                    st.tm = CGAffineTransform(translationX: tx, y: 0).concatenating(st.tm)
                }
            }
        }
    }

    private static func emit(pdfString: CGPDFStringRef, into st: ScanState) {
        guard st.tokens.count < maxGlyphsPerPage,
              let fontName = st.gstate.fontName,
              let metrics = st.metrics(for: fontName),
              let ptr = CGPDFStringGetBytePtr(pdfString) else { return }
        let len = CGPDFStringGetLength(pdfString)
        guard len > 0 else { return }

        let tfs = st.gstate.fontSize
        let hScale = st.gstate.horizScale / 100.0
        let tc = st.gstate.charSpace
        let tw = st.gstate.wordSpace
        let trise = st.gstate.textRise

        var offset = 0
        while offset < len && st.tokens.count < maxGlyphsPerPage {
            let step: Int
            let code: Int
            if metrics.isTwoByte {
                guard offset + 1 < len else { break }
                step = 2
                code = (Int(ptr[offset]) << 8) | Int(ptr[offset + 1])
            } else if metrics.codeByteLengths.contains(2), offset + 1 < len {
                let code2 = (Int(ptr[offset]) << 8) | Int(ptr[offset + 1])
                if metrics.toUnicode[code2] != nil {
                    step = 2
                    code = code2
                } else {
                    step = 1
                    code = Int(ptr[offset])
                }
            } else {
                step = 1
                code = Int(ptr[offset])
            }
            offset += step

            let rawUnicode: String
            if let mapped = metrics.toUnicode[code] {
                rawUnicode = mapped
            } else if !metrics.isTwoByte, let encStr = metrics.simpleEncoding[code] {
                rawUnicode = encStr
            } else if !metrics.isTwoByte, code >= 32, code <= 126, let scalar = UnicodeScalar(code) {
                rawUnicode = String(scalar)
            } else {
                rawUnicode = "\u{FFFD}"
            }

            let unicode = PDFTextLayoutEngine.normalizeUnicode(rawUnicode)
            let wUnits = (metrics.widths[code] ?? metrics.defaultWidth) * metrics.fontMatrixScale
            let wText = (wUnits / 1000.0) * tfs * hScale
            let advX = ((wUnits / 1000.0) * tfs + tc + (unicode == " " ? tw : 0.0)) * hScale

            let trm = st.tm.concatenating(st.gstate.ctm)
            let yOrigin = trise
            let yLow = yOrigin + metrics.descent * tfs
            let yHigh = yOrigin + metrics.ascent * tfs

            // Clamped normalized vertical box gives consistent height across mixed CJK & Latin fonts!
            let normLow = yOrigin + max(-0.34, min(-0.24, metrics.descent)) * tfs
            let normHigh = yOrigin + min(0.94, max(0.84, metrics.ascent)) * tfs

            let pBase = CGPoint(x: 0, y: yOrigin).applying(trm)
            let tightBox = transformedPageRect(x0: 0, x1: wText, y0: yLow, y1: yHigh, trm: trm, pageH: st.pageSize.height)
            let normBox = transformedPageRect(x0: 0, x1: wText, y0: normLow, y1: normHigh, trm: trm, pageH: st.pageSize.height)

            if !unicode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               tightBox.width > 0.05, tightBox.height > 0.2,
               tightBox.width.isFinite, tightBox.height.isFinite {
                let effectiveFont = max(2.0, abs(normBox.height / 1.16))
                let baseY = st.pageSize.height - pBase.y
                st.tokens.append(PDFTextLayoutEngine.GlyphToken(
                    rect: normBox,
                    tightRect: tightBox,
                    text: unicode,
                    fontSize: effectiveFont,
                    baselineY: baseY,
                    isDotLeader: PDFTextLayoutEngine.isLeaderOrDot(unicode),
                    source: .cgpdf
                ))
            }

            st.tm = CGAffineTransform(translationX: advX, y: 0).concatenating(st.tm)
        }
    }

    private static func transformedPageRect(
        x0: CGFloat,
        x1: CGFloat,
        y0: CGFloat,
        y1: CGFloat,
        trm: CGAffineTransform,
        pageH: CGFloat
    ) -> CGRect {
        let loX = min(x0, x1), hiX = max(x0, x1)
        let loY = min(y0, y1), hiY = max(y0, y1)
        let c0 = CGPoint(x: loX, y: loY).applying(trm)
        let c1 = CGPoint(x: hiX, y: loY).applying(trm)
        let c2 = CGPoint(x: loX, y: hiY).applying(trm)
        let c3 = CGPoint(x: hiX, y: hiY).applying(trm)
        let minX = min(min(c0.x, c1.x), min(c2.x, c3.x))
        let maxX = max(max(c0.x, c1.x), max(c2.x, c3.x))
        let minYUp = min(min(c0.y, c1.y), min(c2.y, c3.y))
        let maxYUp = max(max(c0.y, c1.y), max(c2.y, c3.y))
        return CGRect(
            x: minX,
            y: pageH - maxYUp,
            width: max(0.5, maxX - minX),
            height: max(1.0, maxYUp - minYUp)
        )
    }
}

// MARK: - PDF Font, /ToUnicode CMap & Encoding Parser

private enum FontParser {
    static func parse(fontDict: CGPDFDictionaryRef) -> CGPDFTextExtractor.FontMetrics {
        var subtypePtr: UnsafePointer<CChar>?
        CGPDFDictionaryGetName(fontDict, "Subtype", &subtypePtr)
        let subtype = subtypePtr.map { String(cString: $0) } ?? ""

        // Parse /ToUnicode stream if present
        var toUnicode: [Int: String] = [:]
        var codeByteLengths: [Int] = []
        var tuStream: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(fontDict, "ToUnicode", &tuStream), let tuStream {
            var fmt: CGPDFDataFormat = .raw
            if let cfData = CGPDFStreamCopyData(tuStream, &fmt) {
                let parsed = parseToUnicodeCMap(cfData as Data)
                toUnicode = parsed.mapping
                codeByteLengths = parsed.byteLengths
            }
        }

        var isTwoByte = subtype == "Type0"
        if subtype == "Type0" {
            var encNamePtr: UnsafePointer<CChar>?
            if CGPDFDictionaryGetName(fontDict, "Encoding", &encNamePtr), let encNamePtr {
                let encName = String(cString: encNamePtr)
                if encName.contains("Identity") || encName.contains("UCS") || encName.contains("UTF16") {
                    isTwoByte = true
                }
            } else if codeByteLengths.contains(1) && !codeByteLengths.contains(2) {
                isTwoByte = false
            }
        } else {
            isTwoByte = false
        }

        var widths: [Int: CGFloat] = [:]
        var defaultWidth: CGFloat = subtype == "Type0" ? 1000.0 : 500.0
        var ascent: CGFloat = 0.86
        var descent: CGFloat = -0.26
        var fontMatrixScale: CGFloat = 1.0

        if subtype == "Type0" {
            var descArr: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(fontDict, "DescendantFonts", &descArr),
               let descArr, CGPDFArrayGetCount(descArr) > 0 {
                var cidDict: CGPDFDictionaryRef?
                if CGPDFArrayGetDictionary(descArr, 0, &cidDict), let cidDict {
                    var dwVal: CGPDFReal = 0
                    if CGPDFDictionaryGetNumber(cidDict, "DW", &dwVal) {
                        defaultWidth = CGFloat(dwVal)
                    }
                    var wArr: CGPDFArrayRef?
                    if CGPDFDictionaryGetArray(cidDict, "W", &wArr), let wArr {
                        widths = parseCIDWidths(wArr)
                    }
                    var fdDict: CGPDFDictionaryRef?
                    if CGPDFDictionaryGetDictionary(cidDict, "FontDescriptor", &fdDict), let fdDict {
                        parseAscentDescent(fdDict, ascent: &ascent, descent: &descent)
                    }
                }
            }
        } else {
            var firstChar: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(fontDict, "FirstChar", &firstChar)
            var wArr: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(fontDict, "Widths", &wArr), let wArr {
                let n = CGPDFArrayGetCount(wArr)
                for i in 0..<n {
                    var w: CGPDFReal = 0
                    if CGPDFArrayGetNumber(wArr, i, &w) {
                        widths[Int(firstChar) + i] = CGFloat(w)
                    }
                }
            }
            var fdDict: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(fontDict, "FontDescriptor", &fdDict), let fdDict {
                var mw: CGPDFReal = 0
                if CGPDFDictionaryGetNumber(fdDict, "MissingWidth", &mw), mw > 0 {
                    defaultWidth = CGFloat(mw)
                }
                parseAscentDescent(fdDict, ascent: &ascent, descent: &descent)
            }
            if subtype == "Type3" {
                var fmArr: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(fontDict, "FontMatrix", &fmArr),
                   let fmArr, CGPDFArrayGetCount(fmArr) >= 4 {
                    var sx: CGPDFReal = 0.001
                    if CGPDFArrayGetNumber(fmArr, 0, &sx), abs(sx) > 1e-6 {
                        fontMatrixScale = CGFloat(sx) * 1000.0
                    }
                }
            }
        }

        let simpleEnc = subtype == "Type0" ? [:] : parseSimpleEncoding(fontDict: fontDict)

        return CGPDFTextExtractor.FontMetrics(
            isTwoByte: isTwoByte,
            codeByteLengths: codeByteLengths,
            toUnicode: toUnicode,
            widths: widths,
            defaultWidth: defaultWidth,
            simpleEncoding: simpleEnc,
            ascent: ascent,
            descent: descent,
            fontMatrixScale: fontMatrixScale
        )
    }

    private static func parseAscentDescent(_ fd: CGPDFDictionaryRef, ascent: inout CGFloat, descent: inout CGFloat) {
        var asc: CGPDFReal = 0
        if CGPDFDictionaryGetNumber(fd, "Ascent", &asc), asc > 100, asc < 1600 {
            ascent = CGFloat(asc) / 1000.0
        }
        var desc: CGPDFReal = 0
        if CGPDFDictionaryGetNumber(fd, "Descent", &desc), desc < -20, desc > -900 {
            descent = CGFloat(desc) / 1000.0
        }
    }

    private static func parseCIDWidths(_ arr: CGPDFArrayRef) -> [Int: CGFloat] {
        var result: [Int: CGFloat] = [:]
        let count = CGPDFArrayGetCount(arr)
        var i = 0
        while i < count {
            var cidFirst: CGPDFInteger = 0
            guard CGPDFArrayGetInteger(arr, i, &cidFirst) else { i += 1; continue }
            var subArr: CGPDFArrayRef?
            if i + 1 < count && CGPDFArrayGetArray(arr, i + 1, &subArr), let subArr {
                let n = CGPDFArrayGetCount(subArr)
                for k in 0..<n {
                    var w: CGPDFReal = 0
                    if CGPDFArrayGetNumber(subArr, k, &w) {
                        result[Int(cidFirst) + k] = CGFloat(w)
                    }
                }
                i += 2
            } else if i + 2 < count {
                var cidLast: CGPDFInteger = 0
                var w: CGPDFReal = 0
                if CGPDFArrayGetInteger(arr, i + 1, &cidLast),
                   CGPDFArrayGetNumber(arr, i + 2, &w),
                   cidLast >= cidFirst, cidLast - cidFirst < 65536 {
                    for c in Int(cidFirst)...Int(cidLast) {
                        result[c] = CGFloat(w)
                    }
                    i += 3
                } else {
                    i += 1
                }
            } else {
                i += 1
            }
        }
        return result
    }

    private static func parseToUnicodeCMap(_ data: Data) -> (mapping: [Int: String], byteLengths: [Int]) {
        guard let raw = String(data: data, encoding: .isoLatin1) else { return ([:], []) }
        var map: [Int: String] = [:]
        var lengths = Set<Int>()

        // Tokenize hex literals, '[' / ']', and keywords cleanly
        let tokens = tokenizeCMap(raw)
        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            if tok == "begincodespacerange" {
                i += 1
                while i + 1 < tokens.count && tokens[i] != "endcodespacerange" {
                    if let s = parseHexToken(tokens[i]) {
                        lengths.insert(max(1, s.byteCount))
                    }
                    i += 2
                }
            } else if tok == "beginbfchar" {
                i += 1
                while i + 1 < tokens.count && tokens[i] != "endbfchar" {
                    if let src = parseHexToken(tokens[i]),
                       let dst = parseHexToken(tokens[i + 1]),
                       let u = decodeUTF16BE(dst.bytes) {
                        map[src.intVal] = u
                        lengths.insert(max(1, src.byteCount))
                    }
                    i += 2
                }
            } else if tok == "beginbfrange" {
                i += 1
                while i + 2 < tokens.count && tokens[i] != "endbfrange" {
                    guard let start = parseHexToken(tokens[i]),
                          let end = parseHexToken(tokens[i + 1]) else {
                        i += 1
                        continue
                    }
                    lengths.insert(max(1, start.byteCount))
                    if tokens[i + 2] == "[" {
                        var j = i + 3
                        var code = start.intVal
                        while j < tokens.count && tokens[j] != "]" {
                            if code <= end.intVal,
                               let dst = parseHexToken(tokens[j]),
                               let u = decodeUTF16BE(dst.bytes) {
                                map[code] = u
                            }
                            code += 1
                            j += 1
                        }
                        i = j + 1
                    } else if let dst = parseHexToken(tokens[i + 2]) {
                        let span = end.intVal - start.intVal
                        if span >= 0 && span < 65536 && !dst.bytes.isEmpty {
                            var curBytes = dst.bytes
                            for offset in 0...span {
                                if let u = decodeUTF16BE(curBytes) {
                                    map[start.intVal + offset] = u
                                }
                                incrementBigEndianBytes(&curBytes)
                            }
                        }
                        i += 3
                    } else {
                        i += 1
                    }
                }
            }
            i += 1
        }
        return (map, Array(lengths))
    }

    private static func tokenizeCMap(_ s: String) -> [String] {
        var out: [String] = []
        let utf8 = Array(s.utf8)
        var i = 0
        let n = utf8.count
        while i < n {
            let c = utf8[i]
            if c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A || c == 0x0C || c == 0x00 {
                i += 1
            } else if c == 0x25 { // '%'
                while i < n && utf8[i] != 0x0A && utf8[i] != 0x0D { i += 1 }
            } else if c == 0x3C { // '<'
                if i + 1 < n && utf8[i + 1] == 0x3C {
                    i += 2
                } else {
                    var j = i + 1
                    while j < n && utf8[j] != 0x3E { j += 1 }
                    if j < n {
                        let hex = String(bytes: utf8[(i + 1)..<j], encoding: .ascii) ?? ""
                        out.append("<" + hex.filter { !$0.isWhitespace } + ">")
                        i = j + 1
                    } else {
                        break
                    }
                }
            } else if c == 0x5B || c == 0x5D { // '[' or ']'
                out.append(c == 0x5B ? "[" : "]")
                i += 1
            } else {
                var j = i + 1
                while j < n {
                    let ch = utf8[j]
                    if ch == 0x20 || ch == 0x09 || ch == 0x0D || ch == 0x0A || ch == 0x0C
                        || ch == 0x3C || ch == 0x5B || ch == 0x5D || ch == 0x25 {
                        break
                    }
                    j += 1
                }
                if let tok = String(bytes: utf8[i..<j], encoding: .ascii) {
                    out.append(tok)
                }
                i = j
            }
        }
        return out
    }

    private static func parseHexToken(_ tok: String) -> (intVal: Int, bytes: [UInt8], byteCount: Int)? {
        guard tok.hasPrefix("<"), tok.hasSuffix(">") else { return nil }
        let hex = String(tok.dropFirst().dropLast())
        guard !hex.isEmpty else { return nil }
        let padded = hex.count % 2 == 0 ? hex : "0" + hex
        var bytes: [UInt8] = []
        bytes.reserveCapacity(padded.count / 2)
        var intVal = 0
        var idx = padded.startIndex
        while idx < padded.endIndex {
            let next = padded.index(idx, offsetBy: 2)
            guard let b = UInt8(padded[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            intVal = (intVal << 8) | Int(b)
            idx = next
        }
        return (intVal, bytes, bytes.count)
    }

    private static func decodeUTF16BE(_ bytes: [UInt8]) -> String? {
        guard !bytes.isEmpty else { return nil }
        let padded = bytes.count == 1 ? [0, bytes[0]] : bytes
        return String(data: Data(padded), encoding: .utf16BigEndian)
    }

    private static func incrementBigEndianBytes(_ bytes: inout [UInt8]) {
        for idx in stride(from: bytes.count - 1, through: 0, by: -1) {
            if bytes[idx] < 0xFF {
                bytes[idx] &+= 1
                return
            }
            bytes[idx] = 0
        }
    }

    // MARK: Simple Font Encodings + Adobe Glyph List

    private static func parseSimpleEncoding(fontDict: CGPDFDictionaryRef) -> [Int: String] {
        var encObj: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(fontDict, "Encoding", &encObj), let encObj else {
            return standardASCIIEncoding
        }
        var baseTable = standardASCIIEncoding
        var namePtr: UnsafePointer<CChar>?
        if CGPDFObjectGetValue(encObj, .name, &namePtr), let namePtr {
            baseTable = baseEncodingTable(named: String(cString: namePtr))
            return baseTable
        }
        var encDict: CGPDFDictionaryRef?
        if CGPDFObjectGetValue(encObj, .dictionary, &encDict), let encDict {
            var basePtr: UnsafePointer<CChar>?
            if CGPDFDictionaryGetName(encDict, "BaseEncoding", &basePtr), let basePtr {
                baseTable = baseEncodingTable(named: String(cString: basePtr))
            }
            var diffArr: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(encDict, "Differences", &diffArr), let diffArr {
                let n = CGPDFArrayGetCount(diffArr)
                var code = 0
                for i in 0..<n {
                    var num: CGPDFInteger = 0
                    var gNamePtr: UnsafePointer<CChar>?
                    if CGPDFArrayGetInteger(diffArr, i, &num) {
                        code = Int(num)
                    } else if CGPDFArrayGetName(diffArr, i, &gNamePtr), let gNamePtr {
                        if let u = unicodeForGlyphName(String(cString: gNamePtr)) {
                            baseTable[code] = u
                        }
                        code += 1
                    }
                }
            }
        }
        return baseTable
    }

    private static func baseEncodingTable(named: String) -> [Int: String] {
        switch named {
        case "MacRomanEncoding": return macRomanTable
        default: return winAnsiTable
        }
    }

    private static func unicodeForGlyphName(_ name: String) -> String? {
        if let mapped = adobeGlyphMap[name] { return mapped }
        if name.hasPrefix("uni"), name.count >= 7 {
            let hex = String(name.dropFirst(3).prefix(4))
            if let v = UInt32(hex, radix: 16), let scalar = UnicodeScalar(v) {
                return String(scalar)
            }
        }
        if name.hasPrefix("u"), name.count >= 5 {
            let hex = String(name.dropFirst(1))
            if let v = UInt32(hex, radix: 16), let scalar = UnicodeScalar(v) {
                return String(scalar)
            }
        }
        return nil
    }

    private static let standardASCIIEncoding: [Int: String] = {
        var d: [Int: String] = [:]
        for c in 32...126 {
            if let sc = UnicodeScalar(c) { d[c] = String(sc) }
        }
        return d
    }()

    private static let winAnsiTable: [Int: String] = {
        var d = standardASCIIEncoding
        let ext: [Int: String] = [
            0x80: "€", 0x82: "‚", 0x83: "ƒ", 0x84: "„", 0x85: "…", 0x86: "†",
            0x87: "‡", 0x88: "ˆ", 0x89: "‰", 0x8A: "Š", 0x8B: "‹", 0x8C: "Œ",
            0x8E: "Ž", 0x91: "‘", 0x92: "’", 0x93: "“", 0x94: "”", 0x95: "•",
            0x96: "–", 0x97: "—", 0x98: "˜", 0x99: "™", 0x9A: "š", 0x9B: "›",
            0x9C: "œ", 0x9E: "ž", 0x9F: "Ÿ"
        ]
        for (k, v) in ext { d[k] = v }
        for c in 0xA0...0xFF {
            if let sc = UnicodeScalar(c) { d[c] = String(sc) }
        }
        return d
    }()

    private static let macRomanTable: [Int: String] = {
        var d = standardASCIIEncoding
        let macBytes = Array(0x80...0xFF).map { UInt8($0) }
        for (idx, b) in macBytes.enumerated() {
            if let s = String(bytes: [b], encoding: .macOSRoman) {
                d[0x80 + idx] = s
            }
        }
        return d
    }()

    private static let adobeGlyphMap: [String: String] = [
        "space": " ", "exclam": "!", "quotedbl": "\"", "numbersign": "#", "dollar": "$",
        "percent": "%", "ampersand": "&", "quotesingle": "'", "parenleft": "(", "parenright": ")",
        "asterisk": "*", "plus": "+", "comma": ",", "hyphen": "-", "minus": "−", "period": ".",
        "slash": "/", "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "colon": ":",
        "semicolon": ";", "less": "<", "equal": "=", "greater": ">", "question": "?", "at": "@",
        "bracketleft": "[", "backslash": "\\", "bracketright": "]", "asciicircum": "^",
        "underscore": "_", "grave": "`", "braceleft": "{", "bar": "|", "braceright": "}",
        "asciitilde": "~", "endash": "–", "emdash": "—", "bullet": "•", "ellipsis": "…",
        "quoteleft": "‘", "quoteright": "’", "quotedblleft": "“", "quotedblright": "”",
        "multiply": "×", "divide": "÷", "plusminus": "±", "lessequal": "≤", "greaterequal": "≥",
        "notequal": "≠", "approxequal": "≈", "degree": "°", "fi": "fi", "fl": "fl"
    ]
}
