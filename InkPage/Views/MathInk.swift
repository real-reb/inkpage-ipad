import SwiftUI
import SwiftMath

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

    /// DeTeXt-inspired geometric primitive classifier for 1-2 stroke math operators
    /// (`-`, `=`, `+`, `\times`) that generic text OCR often misreads as letters.
    private static func classifyPrimitive(_ strokes: [InkStroke]) -> String? {
        guard !strokes.isEmpty, strokes.count <= 2 else { return nil }
        func isStraight(_ s: InkStroke) -> (start: CGPoint, end: CGPoint, len: CGFloat, angle: CGFloat)? {
            guard s.points.count >= 2, let a = s.points.first?.cgPoint, let b = s.points.last?.cgPoint else { return nil }
            let chord = hypot(b.x - a.x, b.y - a.y)
            guard chord > 5 else { return nil }
            var travel: CGFloat = 0
            for i in 1..<s.points.count {
                travel += hypot(s.points[i].x - s.points[i - 1].x, s.points[i].y - s.points[i - 1].y)
            }
            guard travel < chord * 1.24 else { return nil }
            let maxDev = s.points.map { BrushMath.distance(from: $0.cgPoint, toSegment: a, b) }.max() ?? 0
            guard maxDev < max(2.8, chord * 0.09) else { return nil }
            return (a, b, chord, abs(atan2(b.y - a.y, b.x - a.x)))
        }

        if strokes.count == 1, let line = isStraight(strokes[0]) {
            let box = bounds(strokes)
            // Horizontal minus sign
            if box.width > max(7, box.height * 3.8) && (line.angle < 0.28 || line.angle > .pi - 0.28) {
                return "-"
            }
        } else if strokes.count == 2,
                  let l1 = isStraight(strokes[0]),
                  let l2 = isStraight(strokes[1]) {
            let b1 = bounds([strokes[0]]), b2 = bounds([strokes[1]])
            let h1 = l1.angle < 0.30 || l1.angle > .pi - 0.30
            let h2 = l2.angle < 0.30 || l2.angle > .pi - 0.30
            let v1 = abs(l1.angle - .pi / 2) < 0.34
            let v2 = abs(l2.angle - .pi / 2) < 0.34

            // `=` : two stacked horizontal bars with horizontal overlap
            if h1 && h2 {
                let overlapX = min(b1.maxX, b2.maxX) - max(b1.minX, b2.minX)
                let minW = max(1, min(b1.width, b2.width))
                let gapY = abs(b1.midY - b2.midY)
                if overlapX > minW * 0.55 && gapY > 1.5 && gapY < max(b1.width, b2.width) * 0.95 {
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
            // `\times` : two diagonal strokes crossing near centers
            let d1 = l1.angle > 0.35 && l1.angle < .pi - 0.35 && abs(l1.angle - .pi / 2) > 0.22
            let d2 = l2.angle > 0.35 && l2.angle < .pi - 0.35 && abs(l2.angle - .pi / 2) > 0.22
            if d1 && d2 && InkGeometry.segmentsIntersect(l1.start, l1.end, l2.start, l2.end) {
                let ratio = min(l1.len, l2.len) / max(l1.len, l2.len)
                if ratio > 0.52 { return "\\times " }
            }
        }
        return nil
    }

    /// Detects a square-root radical stroke enclosing inner radicand strokes (`\sqrt{...}`).
    private static func isRadicalStroke(_ stroke: InkStroke, box: CGRect, inner: [(InkStroke, CGRect)]) -> Bool {
        guard stroke.points.count >= 6, box.width > 16, box.height > 10, !inner.isEmpty else { return false }
        // Radical has its rightmost point near box.maxX and near the top (`y < box.minY + box.height * 0.35`),
        // and dips near box.maxY in the left 45% of its width.
        guard let endPt = stroke.points.last?.cgPoint else { return false }
        let endsTopRight = endPt.x > box.minX + box.width * 0.72 && endPt.y < box.minY + box.height * 0.38
        let hasLeftBottomDip = stroke.points.contains {
            $0.x < box.minX + box.width * 0.48 && $0.y > box.minY + box.height * 0.68
        }
        return endsTopRight && hasLeftBottomDip
    }

    static func recognize(_ strokes: [InkStroke], depth: Int = 0) async -> String {
        guard !strokes.isEmpty, !Task.isCancelled else { return "" }
        if let primitive = classifyPrimitive(strokes) {
            return primitive
        }

        if depth < 5 && strokes.count <= 110 {
            let parts = strokes.map { ($0, bounds([$0])) }.filter { !$0.1.isNull }

            // 1) Radical `\sqrt{...}` detection
            for (rad, box) in parts.sorted(by: { $0.1.width > $1.1.width }) {
                let inner = parts.filter {
                    $0.0.id != rad.id
                        && $0.1.midX > box.minX + box.width * 0.16
                        && $0.1.midX <= box.maxX + 8
                        && $0.1.midY > box.minY
                        && $0.1.midY < box.maxY + box.height * 0.25
                }
                guard isRadicalStroke(rad, box: box, inner: inner) else { continue }
                let innerIDs = Set(inner.map(\.0.id)).union([rad.id])
                let left = parts.filter { !innerIDs.contains($0.0.id) && $0.1.midX <= box.minX + box.width * 0.16 }.map(\.0)
                let right = parts.filter { !innerIDs.contains($0.0.id) && $0.1.midX > box.maxX + 8 }.map(\.0)
                let radicand = await recognize(inner.map(\.0), depth: depth + 1)
                if !radicand.isEmpty {
                    let lStr = left.isEmpty ? "" : await recognize(left, depth: depth + 1)
                    let rStr = right.isEmpty ? "" : await recognize(right, depth: depth + 1)
                    return lStr + "\\sqrt{\(radicand)}" + rStr
                }
            }

            // 2) Fraction bar `\frac{num}{den}` detection anywhere in expression
            for (bar, box) in parts.sorted(by: { $0.1.width > $1.1.width })
            where box.width > 6 && box.height < max(4, box.width * 0.18) {
                let padX = max(3, box.width * 0.08)
                let inside = parts.filter {
                    $0.0.id != bar.id && (box.minX - padX) <= $0.1.midX && $0.1.midX <= (box.maxX + padX)
                }
                let top = inside.filter { $0.1.midY < box.midY && $0.1.maxY <= box.maxY + 4 }
                let bottom = inside.filter { $0.1.midY > box.midY && $0.1.minY >= box.minY - 4 }
                guard !top.isEmpty, !bottom.isEmpty, top.count + bottom.count == inside.count else { continue }
                let usedIDs = Set(inside.map(\.0.id)).union([bar.id])
                let leftStrokes = parts.filter { !usedIDs.contains($0.0.id) && $0.1.midX < box.minX - padX }.map(\.0)
                let rightStrokes = parts.filter { !usedIDs.contains($0.0.id) && $0.1.midX > box.maxX + padX }.map(\.0)
                let left = leftStrokes.isEmpty ? "" : await recognize(leftStrokes, depth: depth + 1)
                let a = await recognize(top.map(\.0), depth: depth + 1)
                let b = await recognize(bottom.map(\.0), depth: depth + 1)
                let right = rightStrokes.isEmpty ? "" : await recognize(rightStrokes, depth: depth + 1)
                if !a.isEmpty && !b.isEmpty {
                    return left + "\\frac{\(a)}{\(b)}" + right
                }
            }

            // 3) Mid-expression & simultaneous Superscript / Subscript (`x^2 + y^2`, `k_{N1}\Phi_0`, `x_i^2`)
            // Group horizontally overlapping strokes into tokens so multi-stroke symbols (`+`, `=`, `N`, `\Phi`) stay intact.
            let xSorted = parts.sorted { $0.1.minX < $1.1.minX }
            var clusters: [(strokes: [InkStroke], box: CGRect)] = []
            for (s, b) in xSorted {
                if let lastIdx = clusters.indices.last {
                    let prevBox = clusters[lastIdx].box
                    let overlapX = min(prevBox.maxX, b.maxX) - max(prevBox.minX, b.minX)
                    let minW = max(1, min(prevBox.width, b.width))
                    if overlapX > minW * 0.32 {
                        clusters[lastIdx].strokes.append(s)
                        clusters[lastIdx].box = prevBox.union(b)
                        continue
                    }
                }
                clusters.append(([s], b))
            }

            if clusters.count >= 2 {
                for idx in 0..<(clusters.count - 1) {
                    let baseCluster = clusters[idx]
                    let baseBox = baseCluster.box
                    // Base must be non-flat (not a minus/equals sign!)
                    guard baseBox.height > max(8, baseBox.width * 0.32) else { continue }

                    var supStrokes: [InkStroke] = []
                    var subStrokes: [InkStroke] = []
                    var consumed = idx + 1
                    var scriptMaxX = baseBox.maxX

                    while consumed < clusters.count {
                        let cand = clusters[consumed]
                        let r = cand.box
                        // Script must sit close to the right of base/previous script stroke and be noticeably shorter
                        let gapX = r.minX - scriptMaxX
                        guard gapX < max(18, baseBox.height * 0.75),
                              r.height < baseBox.height * 0.74 else { break }
                        let isUpper = r.maxY < baseBox.midY + baseBox.height * 0.10 && r.minY < baseBox.minY + baseBox.height * 0.25
                        let isLower = r.minY > baseBox.midY - baseBox.height * 0.10 && r.maxY > baseBox.maxY - baseBox.height * 0.25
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
                        let baseStr = await recognize(prefixStrokes, depth: depth + 1)
                        guard !baseStr.isEmpty else { break }
                        var result = baseStr
                        if !subStrokes.isEmpty {
                            let subStr = await recognize(subStrokes, depth: depth + 1)
                            if !subStr.isEmpty { result += "_{\(subStr)}" }
                        }
                        if !supStrokes.isEmpty {
                            let supStr = await recognize(supStrokes, depth: depth + 1)
                            if !supStr.isEmpty { result += "^{\(supStr)}" }
                        }
                        if !suffixStrokes.isEmpty {
                            let tailStr = await recognize(suffixStrokes, depth: depth + 1)
                            result += tailStr
                        }
                        return result
                    }
                }
            }
        }
        return normalize(await EditorViewModel.recognizeWriting(strokes, math: true))
    }

    static func image(_ value: String) -> UIImage? {
        guard !value.isEmpty, value.count <= 256 else { return nil }
        var renderer = MathImage(latex: value, fontSize: value.count > 60 ? 22 : 44, textColor: .black)
        renderer.contentInsets = UIEdgeInsets(top: 3, left: 3, bottom: 3, right: 3)
        let (error, image, _) = renderer.asImage()
        return error == nil ? image : nil
    }
}

struct ConversionRequest: Identifiable {
    let id = UUID()
    let model: EditorViewModel
    let page: Int
    let strokes: [InkStroke]
}

struct WritingConversion: View {
    let request: ConversionRequest
    @Environment(\.dismiss) private var dismiss
    @State private var english = UserDefaults.standard.bool(forKey:"englishInk")
    @State private var englishText = ""
    @State private var math = false
    @State private var text = ""
    @State private var latex = ""
    @State private var preview: UIImage?
    @State private var rendered = ""
    @State private var busy = true
    @State private var failed = false

    var body: some View {
        NavigationStack {
            VStack {
                Picker("格式", selection: $math) {
                    Text("文字").tag(false)
                    if !UserDefaults.standard.bool(forKey:"noMath") { Text("数学公式 · LaTeX").tag(true) }
                }.pickerStyle(.segmented)
                if !math {
                    Picker("识别语言", selection: $english) {
                        Text("中英混合").tag(false)
                        Text("纯英文").tag(true)
                    }.pickerStyle(.segmented)
                }
                if busy { ProgressView("正在识别手写内容") }
                TextEditor(text: math ? $latex : (english ? $englishText : $text)).disabled(busy)
                    .padding(8).overlay(RoundedRectangle(cornerRadius: 10).stroke(.secondary.opacity(0.25)))
                if math && !busy {
                    if let preview, rendered == latex {
                        Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 110).padding().background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                    } else { Text("请检查 LaTeX 公式，最多 256 个字符").foregroundStyle(.secondary) }
                }
                if failed { Text("请重新圈选同一图层内的手写笔迹").foregroundStyle(.red) }
            }.padding().navigationTitle("转换手写内容").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("插入") {
                        let value = (math ? latex : (english ? englishText : text)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if request.model.replaceWriting(request.strokes, page: request.page, value: value, formula: math ? preview : nil) {
                            dismiss()
                        } else { failed = true }
                    }.disabled(busy || (math ? preview == nil || rendered != latex : (english ? englishText : text).isEmpty))
                }
            }
        }
        .appLocaleScope()
        .task(id: math ? 2 : (english ? 1 : 0)) {
            busy = true
            let mode = math
            if mode && latex.isEmpty {
                let result = await MathInk.recognize(request.strokes)
                guard !Task.isCancelled else { return }
                latex = result
            } else if !mode && english && englishText.isEmpty {
                let result = await EditorViewModel.recognizeWriting(request.strokes, english: true)
                guard !Task.isCancelled else { return }
                englishText = result
            } else if !mode && !english && text.isEmpty {
                let result = await EditorViewModel.recognizeWriting(request.strokes)
                guard !Task.isCancelled else { return }
                text = result
            }
            busy = false
        }.task(id: latex) {
            let input = latex
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            preview = MathInk.image(input)
            rendered = input
        }
    }
}
