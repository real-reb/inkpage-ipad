import SwiftUI
import SwiftMath

// MARK: - Handwriting Recognition Language (Default Smart Auto-Detect + Single-Language Picker)

enum InkRecognitionLanguage: String, CaseIterable, Identifiable {
    case auto = "智能检测"
    case zhHans = "简体中文"
    case zhHant = "繁體中文"
    case english = "English"
    case japanese = "日本語"
    case korean = "한국어"

    var id: String { rawValue }

    static let storageKey = "inkRecognitionLanguage"

    var visionLanguages: [String] {
        switch self {
        case .auto: return ["zh-Hans", "zh-Hant", "en-US"]
        case .zhHans: return ["zh-Hans"]
        case .zhHant: return ["zh-Hant"]
        case .english: return ["en-US"]
        case .japanese: return ["ja-JP"]
        case .korean: return ["ko-KR"]
        }
    }

    var displayText: String {
        self == .auto ? L10n("智能检测") : rawValue
    }
}

// MARK: - Geometric Math / LaTeX Recognition & Typesetting Engine

enum MathInk {
    static func bounds(_ strokes: [InkStroke]) -> CGRect {
        strokes.reduce(CGRect.null) { $0.union(InkGeometry.bounds(of: $1.points.map(\.cgPoint))) }
    }

    static func normalize(_ text: String) -> String {
        let symbols: [String: String] = [
            "δ": "\\delta ", "λ": "\\lambda ", "μ": "\\mu ", "ω": "\\omega ", "φ": "\\phi ", "ϕ": "\\phi ",
            "ε": "\\epsilon ", "ρ": "\\rho ", "τ": "\\tau ", "η": "\\eta ", "ψ": "\\psi ", "ξ": "\\xi ",
            "Δ": "\\Delta ", "Φ": "\\Phi ", "Ψ": "\\Psi ", "Ω": "\\Omega ", "Σ": "\\Sigma ", "Π": "\\Pi ",
            "∂": "\\partial ", "∇": "\\nabla ", "≈": "\\approx ", "→": "\\to ", "←": "\\leftarrow ",
            "·": "\\cdot ", "∙": "\\cdot ", "∏": "\\prod ", "∈": "\\in ", "∉": "\\notin ",
            "⊂": "\\subset ", "⊆": "\\subseteq ", "∪": "\\cup ", "∩": "\\cap ",
            "σ": "\\sigma ", "γ": "\\gamma ", "×": "\\times ", "÷": "\\div ",
            "−": "-", "—": "-", "–": "-", "一": "-", "＝": "=", "＋": "+",
            "∫": "\\int ", "π": "\\pi ", "α": "\\alpha ", "β": "\\beta ", "θ": "\\theta ",
            "∑": "\\sum ", "∞": "\\infty ", "≤": "\\leq ", "≥": "\\geq ", "≠": "\\neq ",
            "⁰": "^{0}", "¹": "^{1}", "²": "^{2}", "³": "^{3}", "⁴": "^{4}",
            "⁵": "^{5}", "⁶": "^{6}", "⁷": "^{7}", "⁸": "^{8}", "⁹": "^{9}",
            "±": "\\pm ", "√": "\\sqrt ", "（": "(", "）": ")", "［": "[", "］": "]"
        ]
        var out = text.folding(options: .widthInsensitive, locale: nil)
            .filter { !$0.isWhitespace }
            .map { symbols[String($0)] ?? String($0) }
            .joined()

        // Promote standard math functions to LaTeX commands when not already prefixed by backslash.
        let funcs = ["arcsin", "arccos", "arctan", "sinh", "cosh", "tanh",
                     "sin", "cos", "tan", "cot", "sec", "csc", "ln", "log", "exp", "lim", "max", "min"]
        for fn in funcs {
            out = out.replacingOccurrences(
                of: "(?<!\\\\)\\b\(fn)(?![a-zA-Z])",
                with: "\\\\\(fn) ",
                options: .regularExpression
            )
        }

        // Balance braces so SwiftMath never fails on an unclosed group.
        var openCount = 0
        var balanced = ""
        for ch in out {
            if ch == "{" {
                openCount += 1
                balanced.append(ch)
            } else if ch == "}" {
                if openCount > 0 {
                    openCount -= 1
                    balanced.append(ch)
                }
            } else {
                balanced.append(ch)
            }
        }
        if openCount > 0 {
            balanced.append(String(repeating: "}", count: openCount))
        }
        return balanced
    }

    /// Cleans common handwriting OCR confusions inside an isolated math leaf token
    /// (e.g., `q8` -> `98`, `2l` -> `21`, `1OO` -> `100`, `68X` / `a×` -> `68x` / `ax`)
    /// without touching recognized math function names (`sin`, `cos`, `log`, `ln`, etc.).
    private static func cleanMathLeaf(_ raw: String) -> String {
        let folded = raw.folding(options: .widthInsensitive, locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
        guard !folded.isEmpty else { return "" }

        let knownFuncs: Set<String> = [
            "sin", "cos", "tan", "cot", "sec", "csc", "ln", "log", "exp", "lim", "max", "min",
            "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh"
        ]
        if knownFuncs.contains(folded.lowercased()) {
            return normalize(folded.lowercased())
        }

        var s = folded
        // Digit-adjacent OCR slip fixes: `2l` -> `21`, `I00` -> `100`, `1OO` -> `100`, `q8` -> `98`, `8q4` -> `894`
        if s.rangeOfCharacter(from: .decimalDigits) != nil {
            var chars = Array(s)
            for i in chars.indices {
                let prevIsDigit = i > 0 && chars[i - 1].isNumber
                let nextIsDigit = i + 1 < chars.count && chars[i + 1].isNumber
                if prevIsDigit || nextIsDigit {
                    switch chars[i] {
                    case "l", "I", "|":
                        chars[i] = "1"
                    case "O", "o":
                        chars[i] = "0"
                    case "q", "Q":
                        // Handwritten `9` frequently OCRs as `q` beside digits (`q8` -> `98`, `8q4` -> `894`)
                        chars[i] = "9"
                    case "S" where prevIsDigit && nextIsDigit:
                        chars[i] = "5"
                    case "B" where prevIsDigit && nextIsDigit:
                        chars[i] = "8"
                    default:
                        break
                    }
                }
            }
            s = String(chars)
        }

        // Cursive handwritten `x` frequently OCRs as `X` or `×` at the end of a term (`68X`, `a×`, `2×`, `98×`, or standalone `x`).
        if s == "×" || s == "X" {
            s = "x"
        } else if let last = s.last, (last == "×" || last == "X"), s.count >= 2 {
            let prev = s[s.index(before: s.index(before: s.endIndex))]
            if prev.isNumber || prev.isLetter {
                s.removeLast()
                s.append("x")
            }
        }
        return normalize(s)
    }

    /// Promotes plain `(...)` wrapping tall constructs (`\frac`, `\sqrt`, `\sum`, `\int`)
    /// into auto-sizing `\left( ... \right)` and cleans spacing around operators for textbook typesetting.
    static func beautifyLatex(_ raw: String) -> String {
        var out = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty else { return "" }

        // Upgrade parentheses enclosing tall constructs (`\frac`, `\sqrt`, `\sum`, `\int`) to `\left( ... \right)`.
        let chars = Array(out)
        var stack: [(idx: Int, hasTall: Bool)] = []
        var replacements: [(Int, String)] = []
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" {
                let start = i
                i += 1
                while i < chars.count && chars[i].isLetter { i += 1 }
                let cmd = String(chars[start..<i])
                if cmd == "\\frac" || cmd == "\\sqrt" || cmd == "\\sum" || cmd == "\\int" {
                    for sIdx in stack.indices { stack[sIdx].hasTall = true }
                }
                continue
            }
            if chars[i] == "(" {
                let alreadyLeft = i >= 5 && String(chars[(i - 5)..<i]) == "\\left"
                if !alreadyLeft {
                    stack.append((i, false))
                }
            } else if chars[i] == ")" {
                let alreadyRight = i >= 6 && String(chars[(i - 6)..<i]) == "\\right"
                if !alreadyRight, let open = stack.popLast() {
                    if open.hasTall {
                        replacements.append((open.idx, "\\left("))
                        replacements.append((i, "\\right)"))
                    }
                }
            }
            i += 1
        }
        if !replacements.isEmpty {
            let map = Dictionary(uniqueKeysWithValues: replacements)
            var rebuilt = ""
            rebuilt.reserveCapacity(out.count + replacements.count * 6)
            for (idx, ch) in chars.enumerated() {
                if let rep = map[idx] {
                    rebuilt.append(rep)
                } else {
                    rebuilt.append(ch)
                }
            }
            out = rebuilt
        }

        // Normalize clean operator spacing for readable LaTeX source & balanced preview typesetting.
        out = out.replacingOccurrences(of: "\\s*([+=])\\s*", with: " $1 ", options: .regularExpression)
        out = out.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Geometric Stroke Classifiers

    private struct StraightLineInfo {
        let start: CGPoint
        let end: CGPoint
        let len: CGFloat
        let angle: CGFloat
    }

    private static func straightLine(_ s: InkStroke) -> StraightLineInfo? {
        guard s.points.count >= 2, let a = s.points.first?.cgPoint, let b = s.points.last?.cgPoint else { return nil }
        let chord = hypot(b.x - a.x, b.y - a.y)
        guard chord >= 3.0 else { return nil }
        var travel: CGFloat = 0
        for i in 1..<s.points.count {
            travel += hypot(s.points[i].x - s.points[i - 1].x, s.points[i].y - s.points[i - 1].y)
        }
        guard travel <= chord * 1.30 else { return nil }
        let maxDev = s.points.map { BrushMath.distance(from: $0.cgPoint, toSegment: a, b) }.max() ?? 0
        guard maxDev <= max(3.2, chord * 0.14) else { return nil }
        return StraightLineInfo(start: a, end: b, len: chord, angle: abs(atan2(b.y - a.y, b.x - a.x)))
    }

    private static func isNearHorizontal(_ l: StraightLineInfo) -> Bool {
        l.angle < 0.40 || l.angle > .pi - 0.40
    }

    private static func isNearVertical(_ l: StraightLineInfo) -> Bool {
        abs(l.angle - .pi / 2) < 0.38
    }

    /// Classifies a single tall bowed arc stroke as `(` or `)` so parenthesized fractions
    /// like `(\frac{98}{21})^2` never confuse `(` / `)` with `C` or `1`.
    private static func classifyParenthesis(_ stroke: InkStroke) -> String? {
        let pts = stroke.points
        let b = bounds([stroke])
        guard pts.count >= 6, b.height >= max(13.0, b.width * 1.8) else { return nil }
        guard let a = pts.first, let e = pts.last else { return nil }
        guard abs(e.y - a.y) >= b.height * 0.78 else { return nil }
        let midEndX = 0.5 * (a.x + e.x)
        let lo = pts.count / 3
        let hi = max(lo + 1, (2 * pts.count) / 3)
        let midSlice = pts[lo..<hi]
        let avgMidX = midSlice.reduce(0.0) { $0 + $1.x } / Double(max(1, midSlice.count))
        let bow = avgMidX - midEndX
        if bow < -Double(b.width) * 0.22 { return "(" }
        if bow > Double(b.width) * 0.22 { return ")" }
        return nil
    }

    /// Geometric primitive classifier for 1-3 stroke math operators (`-`, `=`, `+`, `(`, `)`)
    /// that generic text OCR often misreads as letters.
    private static func classifyPrimitive(_ strokes: [InkStroke]) -> String? {
        guard !strokes.isEmpty, strokes.count <= 3 else { return nil }

        if strokes.count == 1 {
            if let line = straightLine(strokes[0]) {
                let box = bounds(strokes)
                if isNearHorizontal(line) && box.width > max(6.0, box.height * 2.2) {
                    return "-"
                }
            }
            if let paren = classifyParenthesis(strokes[0]) {
                return paren
            }
        } else if strokes.count == 2,
                  let l1 = straightLine(strokes[0]),
                  let l2 = straightLine(strokes[1]) {
            let b1 = bounds([strokes[0]]), b2 = bounds([strokes[1]])
            let h1 = isNearHorizontal(l1), h2 = isNearHorizontal(l2)
            let v1 = isNearVertical(l1), v2 = isNearVertical(l2)

            // `=` : two stacked horizontal bars with horizontal overlap
            if h1 && h2 {
                let overlapX = min(b1.maxX, b2.maxX) - max(b1.minX, b2.minX)
                let minW = max(1, min(b1.width, b2.width))
                let gapY = abs(b1.midY - b2.midY)
                if overlapX > minW * 0.40 && gapY > 1.2 && gapY < max(b1.width, b2.width) * 1.2 {
                    return "="
                }
            }
            // `+` : one horizontal and one vertical crossing near midpoints
            if (h1 && v2) || (v1 && h2) {
                if InkGeometry.segmentsIntersect(l1.start, l1.end, l2.start, l2.end)
                    || b1.insetBy(dx: -3, dy: -3).intersects(b2.insetBy(dx: -3, dy: -3)) {
                    return "+"
                }
            }
        } else if strokes.count == 3 {
            // Handle `+` written with a tiny extra horizontal lead-in tick
            let lines = strokes.compactMap { straightLine($0) }
            if lines.count == 3 {
                let hs = lines.indices.filter { isNearHorizontal(lines[$0]) }
                let vs = lines.indices.filter { isNearVertical(lines[$0]) }
                if hs.count == 2 && vs.count == 1 {
                    let bh = bounds([strokes[hs[0]], strokes[hs[1]]])
                    let bv = bounds([strokes[vs[0]]])
                    if bh.insetBy(dx: -3, dy: -3).intersects(bv.insetBy(dx: -3, dy: -3)) {
                        return "+"
                    }
                }
            }
        }
        return nil
    }

    /// Detects a true square-root radical stroke enclosing inner radicand strokes (`\sqrt{...}`),
    /// verifying a genuine top horizontal roof bar so digits like `2` are never misclassified as `\sqrt`.
    private static func isRadicalStroke(_ stroke: InkStroke, box: CGRect, inner: [(InkStroke, CGRect)]) -> Bool {
        let pts = stroke.points
        guard pts.count >= 12, box.width >= 24, box.height >= 18, !inner.isEmpty else { return false }
        guard let endPt = pts.last?.cgPoint else { return false }
        let endsTopRight = endPt.x > box.minX + box.width * 0.72 && endPt.y < box.minY + box.height * 0.36
        let hasLeftBottomDip = pts.contains {
            $0.x < box.minX + box.width * 0.48 && $0.y > box.minY + box.height * 0.68
        }
        guard endsTopRight && hasLeftBottomDip else { return false }

        // Confirm a real top roof bar spanning >= 45% of the radical width near box.minY
        let topPts = pts.filter { $0.y <= Double(box.minY + box.height * 0.38) }
        guard topPts.count >= 4,
              let minTopX = topPts.map(\.x).min(),
              let maxTopX = topPts.map(\.x).max(),
              CGFloat(maxTopX - minTopX) >= box.width * 0.45 else { return false }
        let avgRoofY = CGFloat(topPts.reduce(0.0) { $0 + $1.y } / Double(topPts.count))
        return inner.allSatisfy { $0.1.midY > avgRoofY }
    }

    static func recognize(_ strokes: [InkStroke], depth: Int = 0) async -> String {
        let raw = await recognizeInternal(strokes, depth: depth)
        return depth == 0 ? beautifyLatex(raw) : raw
    }

    private static func recognizeInternal(_ strokes: [InkStroke], depth: Int) async -> String {
        guard !strokes.isEmpty, !Task.isCancelled else { return "" }
        if let primitive = classifyPrimitive(strokes) {
            return primitive
        }

        if depth < 6 && strokes.count <= 140 {
            let parts = strokes.map { ($0, bounds([$0])) }.filter { !$0.1.isNull }

            // 1) Radical `\sqrt{...}` detection
            for (rad, box) in parts.sorted(by: { $0.1.width > $1.1.width }) {
                let inner = parts.filter {
                    $0.0.id != rad.id
                        && $0.1.midX > box.minX + box.width * 0.14
                        && $0.1.midX <= box.maxX + 8
                        && $0.1.midY > box.minY
                        && $0.1.midY < box.maxY + box.height * 0.25
                }
                guard isRadicalStroke(rad, box: box, inner: inner) else { continue }
                let innerIDs = Set(inner.map(\.0.id)).union([rad.id])
                let left = parts.filter { !innerIDs.contains($0.0.id) && $0.1.midX <= box.minX + box.width * 0.14 }.map(\.0)
                let right = parts.filter { !innerIDs.contains($0.0.id) && $0.1.midX > box.maxX + 8 }.map(\.0)
                let radicand = await recognizeInternal(inner.map(\.0), depth: depth + 1)
                if !radicand.isEmpty {
                    let lStr = left.isEmpty ? "" : await recognizeInternal(left, depth: depth + 1)
                    let rStr = right.isEmpty ? "" : await recognizeInternal(right, depth: depth + 1)
                    return lStr + "\\sqrt{\(radicand)}" + rStr
                }
            }

            // 2) Slant-aware Fraction bar `\frac{num}{den}` detection (supports natural handwriting slant up to ~22°,
            // ignores `+` crossbars, excludes boundary parentheses `(`/`)`, and tolerates slight descender touch like `9`).
            for (bar, box) in parts.sorted(by: { $0.1.width > $1.1.width }) {
                guard let line = straightLine(bar), isNearHorizontal(line), box.width >= 12 else { continue }
                // Reject horizontal bars crossed by a vertical stroke (`+` sign)
                let crossedByVertical = parts.contains { other, _ in
                    guard other.id != bar.id, let ol = straightLine(other), isNearVertical(ol) else { return false }
                    return InkGeometry.segmentsIntersect(line.start, line.end, ol.start, ol.end)
                }
                if crossedByVertical { continue }

                let pA = line.start.x <= line.end.x ? line.start : line.end
                let pB = line.start.x <= line.end.x ? line.end : line.start
                func barY(at x: CGFloat) -> CGFloat {
                    let dx = max(1e-4, pB.x - pA.x)
                    let t = min(1, max(0, (x - pA.x) / dx))
                    return pA.y + t * (pB.y - pA.y)
                }

                let padX = max(3, box.width * 0.08)
                let inside = parts.filter { stroke, sBox in
                    guard stroke.id != bar.id else { return false }
                    let mx = sBox.midX
                    guard (box.minX - padX) <= mx && mx <= (box.maxX + padX) else { return false }
                    // Keep enclosing `(` or `)` sitting right at the tips outside the fraction!
                    if classifyParenthesis(stroke) != nil && (mx < box.minX + 6.0 || mx > box.maxX - 6.0) {
                        return false
                    }
                    return true
                }
                let top = inside.filter { $0.1.midY < barY(at: $0.1.midX) }
                let bottom = inside.filter { $0.1.midY > barY(at: $0.1.midX) }
                guard !top.isEmpty, !bottom.isEmpty else { continue }
                if top.contains(where: { $0.1.maxY > barY(at: $0.1.midX) + max(8.0, $0.1.height * 0.35) }) { continue }
                if bottom.contains(where: { $0.1.minY < barY(at: $0.1.midX) - max(8.0, $0.1.height * 0.35) }) { continue }

                let usedIDs = Set(inside.map(\.0.id)).union([bar.id])
                let leftStrokes = parts.filter { !usedIDs.contains($0.0.id) && $0.1.midX < box.midX }.map(\.0)
                let rightStrokes = parts.filter { !usedIDs.contains($0.0.id) && $0.1.midX >= box.midX }.map(\.0)
                let left = leftStrokes.isEmpty ? "" : await recognizeInternal(leftStrokes, depth: depth + 1)
                let a = await recognizeInternal(top.map(\.0), depth: depth + 1)
                let b = await recognizeInternal(bottom.map(\.0), depth: depth + 1)
                let right = rightStrokes.isEmpty ? "" : await recognizeInternal(rightStrokes, depth: depth + 1)
                if !a.isEmpty && !b.isEmpty {
                    return left + "\\frac{\(a)}{\(b)}" + right
                }
            }

            // 3) 2D Vertical-Aware Symbol Clustering
            // Prevents merging high superscripts (e.g. `^2`) with adjacent lower operators (`+`).
            let xSorted = parts.sorted { $0.1.minX < $1.1.minX }
            var clusters: [(strokes: [InkStroke], box: CGRect)] = []
            for (s, b) in xSorted {
                var merged = false
                let checkStart = max(0, clusters.count - 5)
                for idx in stride(from: clusters.count - 1, through: checkStart, by: -1) {
                    let prevBox = clusters[idx].box
                    let overlapX = min(prevBox.maxX, b.maxX) - max(prevBox.minX, b.minX)
                    let minW = max(1, min(prevBox.width, b.width))
                    let overlapY = min(prevBox.maxY, b.maxY) - max(prevBox.minY, b.minY)
                    let minH = max(1, min(prevBox.height, b.height))

                    var isEqualsPair = false
                    if clusters[idx].strokes.count == 1,
                       let l1 = straightLine(clusters[idx].strokes[0]),
                       let l2 = straightLine(s),
                       isNearHorizontal(l1), isNearHorizontal(l2),
                       overlapX > minW * 0.40,
                       abs(prevBox.midY - b.midY) < max(prevBox.width, b.width) * 1.2 {
                        isEqualsPair = true
                    }
                    let verticallyClose = overlapY > -max(2.5, minH * 0.22)
                    if isEqualsPair || (overlapX > minW * 0.28 && verticallyClose) {
                        clusters[idx].strokes.append(s)
                        clusters[idx].box = prevBox.union(b)
                        merged = true
                        break
                    }
                }
                if !merged {
                    clusters.append(([s], b))
                }
            }
            clusters.sort { $0.box.minX < $1.box.minX }

            // 4) Split deterministically at top-level binary operators (`=`, `+`) so sub-expressions
            // are clean, isolated, and operators are never misread by OCR.
            if clusters.count >= 2 {
                for opTarget in ["=", "+"] {
                    for idx in clusters.indices {
                        if classifyPrimitive(clusters[idx].strokes) == opTarget {
                            let leftStrokes = clusters[..<idx].flatMap(\.strokes)
                            let rightStrokes = clusters[(idx + 1)...].flatMap(\.strokes)
                            let lStr = leftStrokes.isEmpty ? "" : await recognizeInternal(leftStrokes, depth: depth + 1)
                            let rStr = rightStrokes.isEmpty ? "" : await recognizeInternal(rightStrokes, depth: depth + 1)
                            return "\(lStr) \(opTarget) \(rStr)".trimmingCharacters(in: .whitespaces)
                        }
                    }
                }
            }

            // 5) Mid-expression & Post-parenthesis Superscript / Subscript (`x^{2}`, `68x^{3}`, `(\frac{98}{21})^{2}`, `x_i^2`)
            // Requires true upward elevation above the base top edge so descenders like `9` in `894`
            // or tall `1` in `100` never trigger false superscripts.
            if clusters.count >= 2 {
                for idx in 0..<(clusters.count - 1) {
                    let baseCluster = clusters[idx]
                    let baseBox = baseCluster.box
                    guard baseBox.height > max(8, baseBox.width * 0.32) else { continue }

                    var supStrokes: [InkStroke] = []
                    var subStrokes: [InkStroke] = []
                    var consumed = idx + 1
                    var scriptMaxX = baseBox.maxX

                    while consumed < clusters.count {
                        let cand = clusters[consumed]
                        let r = cand.box
                        if let prim = classifyPrimitive(cand.strokes), ["=", "+", "-"].contains(prim) {
                            break
                        }
                        let gapX = r.minX - scriptMaxX
                        guard gapX < max(20, baseBox.height * 0.95) else { break }

                        let isUpper = r.minY < baseBox.minY - max(2.2, baseBox.height * 0.14)
                            && r.midY < baseBox.minY + baseBox.height * 0.28
                            && r.maxY < baseBox.midY + baseBox.height * 0.08
                            && r.height < baseBox.height * 0.95
                        let isLower = r.maxY > baseBox.maxY + max(2.2, baseBox.height * 0.12)
                            && r.midY > baseBox.maxY - baseBox.height * 0.28
                            && r.minY > baseBox.midY - baseBox.height * 0.08
                            && r.height < baseBox.height * 0.85

                        if isUpper && !isLower {
                            supStrokes.append(contentsOf: cand.strokes)
                            scriptMaxX = max(scriptMaxX, r.maxX)
                            consumed += 1
                        } else if isLower && !isUpper {
                            subStrokes.append(contentsOf: cand.strokes)
                            scriptMaxX = max(scriptMaxX, r.maxX)
                            consumed += 1
                        } else {
                            break
                        }
                    }

                    if !supStrokes.isEmpty || !subStrokes.isEmpty {
                        let prefixStrokes = clusters[0...idx].flatMap(\.strokes)
                        let suffixStrokes = consumed < clusters.count ? clusters[consumed...].flatMap(\.strokes) : []
                        let baseStr = await recognizeInternal(prefixStrokes, depth: depth + 1)
                        guard !baseStr.isEmpty else { break }
                        var result = baseStr
                        if !subStrokes.isEmpty {
                            let subStr = await recognizeInternal(subStrokes, depth: depth + 1)
                            if !subStr.isEmpty { result += "_{\(subStr)}" }
                        }
                        if !supStrokes.isEmpty {
                            let supStr = await recognizeInternal(supStrokes, depth: depth + 1)
                            if !supStr.isEmpty { result += "^{\(supStr)}" }
                        }
                        if !suffixStrokes.isEmpty {
                            let tailStr = await recognizeInternal(suffixStrokes, depth: depth + 1)
                            result += tailStr
                        }
                        return result
                    }
                }
            }
        }
        return cleanMathLeaf(await EditorViewModel.recognizeWriting(strokes, language: .english, math: true))
    }

    /// High-resolution LaTeX typesetting with generous margins so tall radicals, fractions,
    /// and superscripts are never clipped in either preview cards or inserted note annotations.
    static func image(_ value: String, textColor: UIColor = .black) -> UIImage? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512 else { return nil }
        let fontSize: CGFloat = trimmed.count > 100 ? 28 : (trimmed.count > 52 ? 36 : 44)
        var renderer = MathImage(latex: trimmed, fontSize: fontSize, textColor: textColor)
        renderer.contentInsets = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        let (error, image, _) = renderer.asImage()
        return error == nil ? image : nil
    }
}

// MARK: - Handwriting Conversion Sheet (Beautified UI + Smart Language Detection)

struct ConversionRequest: Identifiable {
    let id = UUID()
    let model: EditorViewModel
    let page: Int
    let strokes: [InkStroke]
}

struct WritingConversion: View {
    let request: ConversionRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var appTheme = AppTheme.shared

    @State private var language: InkRecognitionLanguage = {
        if let saved = UserDefaults.standard.string(forKey: InkRecognitionLanguage.storageKey),
           let parsed = InkRecognitionLanguage(rawValue: saved) {
            return parsed
        }
        return .auto
    }()
    @State private var math = false
    @State private var textCache: [InkRecognitionLanguage: String] = [:]
    @State private var activeText = ""
    @State private var latex = ""
    @State private var preview: UIImage?
    @State private var insertImage: UIImage?
    @State private var rendered = ""
    @State private var busy = true
    @State private var failed = false
    @State private var copiedFeedback = false
    @State private var reRunToken = 0

    private static let quickMathSnippets: [(label: String, insert: String)] = [
        ("a/b", "\\frac{}{}"),
        ("√", "\\sqrt{}"),
        ("x²", "^{2}"),
        ("xₙ", "_{}"),
        ("( )", "\\left(\\right)"),
        ("±", "\\pm "),
        ("×", "\\times "),
        ("π", "\\pi "),
        ("=", " = ")
    ]

    private var canInsert: Bool {
        if busy { return false }
        if math {
            return insertImage != nil && rendered == latex && !latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !activeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var taskKey: String {
        "\(math ? "math" : "text")-\(language.rawValue)-\(reRunToken)"
    }

    var body: some View {
        let _ = appTheme.themeHex
        return NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // 1) Top Mode Switcher + Compact Language Dropdown (Text mode only)
                    VStack(spacing: 12) {
                        Picker("格式", selection: $math) {
                            Text("文字").tag(false)
                            if !UserDefaults.standard.bool(forKey: "noMath") {
                                Text("数学公式 · LaTeX").tag(true)
                            }
                        }
                        .pickerStyle(.segmented)

                        if !math {
                            HStack(spacing: 10) {
                                Label("识别语言", systemImage: "globe")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Picker("识别语言", selection: $language) {
                                    ForEach(InkRecognitionLanguage.allCases) { option in
                                        Text(verbatim: option.displayText).tag(option)
                                    }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .tint(Color.markAccent)
                                .onChange(of: language) { next in
                                    UserDefaults.standard.set(next.rawValue, forKey: InkRecognitionLanguage.storageKey)
                                    if let cached = textCache[next] {
                                        activeText = cached
                                    }
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                        }
                    }

                    // 2) Main Content Area
                    if math {
                        mathPreviewCard
                        mathSourceCard
                    } else {
                        textResultCard
                    }

                    if failed {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text("请重新圈选同一图层内的手写笔迹")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.red)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("转换手写内容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("取消")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        let value = (math ? latex : activeText).trimmingCharacters(in: .whitespacesAndNewlines)
                        let formulaImg = math ? (insertImage ?? MathInk.image(value, textColor: .black)) : nil
                        if request.model.replaceWriting(request.strokes, page: request.page, value: value, formula: formulaImg) {
                            dismiss()
                        } else {
                            failed = true
                        }
                    } label: {
                        Text("插入")
                            .fontWeight(.semibold)
                    }
                    .prominentGlassToolbarButton(tint: Color.markButton)
                    .disabled(!canInsert)
                }
            }
        }
        .tint(Color.markAccent)
        .appLocaleScope()
        .task(id: taskKey) {
            await runRecognition(forceRefresh: reRunToken > 0)
        }
        .task(id: "\(latex)-\(colorScheme == .dark ? 1 : 0)") {
            let input = latex
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            let previewColor: UIColor = (colorScheme == .dark) ? .white : .black
            preview = MathInk.image(input, textColor: previewColor)
            insertImage = MathInk.image(input, textColor: .black)
            rendered = input
        }
    }

    // MARK: - Math Live Preview Card

    private var mathPreviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("公式排版预览", systemImage: "function")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !busy && !latex.isEmpty {
                    Button {
                        UIPasteboard.general.string = latex
                        triggerCopiedBadge()
                    } label: {
                        Label(LocalizedStringKey(copiedFeedback ? "已拷贝" : "拷贝 LaTeX"),
                              systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(copiedFeedback ? .green : Color.markAccent)
                    }
                    .buttonStyle(.plain)
                }
            }

            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(colorScheme == .dark ? Color(white: 0.13) : Color.white)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.8)
                    )

                if busy {
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(Color.markAccent)
                        Text("正在智能解析公式结构…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 28)
                } else if let preview, rendered == latex {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Image(uiImage: preview)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(minHeight: 46, maxHeight: 126)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 16)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                } else if latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("未能识别到公式，可直接在下方输入 LaTeX")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 28)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.title3)
                            .foregroundStyle(.orange)
                        Text("请检查 LaTeX 语法（最多 512 个字符）")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 24)
                }
            }
            .frame(minHeight: 124)
        }
        .padding(14)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    // MARK: - Editable LaTeX Source Card

    private var mathSourceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("LaTeX 源码")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    latex = ""
                    reRunToken += 1
                } label: {
                    Label("重新识别", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.markAccent)
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }

            TextEditor(text: $latex)
                .font(.system(.callout, design: .monospaced))
                .scrollContentBackground(.hidden)
                .disabled(busy)
                .frame(minHeight: 74, maxHeight: 120)
                .padding(10)
                .background(
                    Color(uiColor: .tertiarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
                )

            // Quick math symbol insertion strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(Self.quickMathSnippets, id: \.label) { chip in
                        Button {
                            latex += chip.insert
                        } label: {
                            Text(verbatim: chip.label)
                                .font(.caption.weight(.semibold).monospaced())
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    Color(uiColor: .tertiarySystemFill),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                    }
                }
            }
        }
        .padding(14)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    // MARK: - Text Result Card

    private var textResultCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("识别结果", systemImage: "text.alignleft")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !busy && !activeText.isEmpty {
                    Text("\(activeText.count) 字")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Button {
                        UIPasteboard.general.string = activeText
                        triggerCopiedBadge()
                    } label: {
                        Label(LocalizedStringKey(copiedFeedback ? "已拷贝" : "拷贝"),
                              systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(copiedFeedback ? .green : Color.markAccent)
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    textCache.removeValue(forKey: language)
                    reRunToken += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.markAccent)
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel("重新识别")
            }

            ZStack {
                TextEditor(text: Binding(
                    get: { activeText },
                    set: { newVal in
                        activeText = newVal
                        textCache[language] = newVal
                    }
                ))
                .font(.system(size: 17))
                .lineSpacing(5)
                .scrollContentBackground(.hidden)
                .disabled(busy)
                .frame(minHeight: 180)
                .padding(12)
                .background(
                    Color(uiColor: .tertiarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
                )

                if busy {
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(Color.markAccent)
                        Text("正在识别手写内容…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
        .padding(14)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    private func triggerCopiedBadge() {
        copiedFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedFeedback = false
        }
    }

    @MainActor
    private func runRecognition(forceRefresh: Bool) async {
        failed = false
        if math {
            if !forceRefresh && !latex.isEmpty {
                busy = false
                return
            }
            busy = true
            let result = await MathInk.recognize(request.strokes)
            guard !Task.isCancelled else { return }
            latex = result
            busy = false
        } else {
            let lang = language
            if !forceRefresh, let cached = textCache[lang], !cached.isEmpty {
                activeText = cached
                busy = false
                return
            }
            busy = true
            let result = await EditorViewModel.recognizeWriting(request.strokes, language: lang)
            guard !Task.isCancelled else { return }
            textCache[lang] = result
            if language == lang {
                activeText = result
            }
            busy = false
        }
    }
}
