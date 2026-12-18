import SwiftUI
import SwiftMath

enum MathInk {
    static func bounds(_ strokes: [InkStroke]) -> CGRect {
        strokes.reduce(CGRect.null) { $0.union(InkGeometry.bounds(of: $1.points.map(\.cgPoint))) }
    }

    static func normalize(_ text: String) -> String {
        let symbols = ["×":"\\times ", "÷":"\\div ", "−":"-", "一":"-", "＝":"=", "＋":"+",
                       "∫":"\\int ", "π":"\\pi ", "α":"\\alpha ", "β":"\\beta ", "θ":"\\theta ",
                       "∑":"\\sum ", "∞":"\\infty ", "≤":"\\leq ", "≥":"\\geq ", "≠":"\\neq ",
                       "²":"^{2}", "³":"^{3}", "±":"\\pm ", "√":"\\sqrt ", "（":"(", "）":")"]
        return text.filter { !$0.isWhitespace }.map { symbols[String($0)] ?? String($0) }.joined()
    }

    static func recognize(_ strokes: [InkStroke], depth: Int = 0) async -> String {
        guard !strokes.isEmpty, !Task.isCancelled else { return "" }
        if depth < 4 && strokes.count <= 96 {
            let parts = strokes.map { ($0, bounds([$0])) }
            for (bar,box) in parts.sorted(by: { $0.1.width > $1.1.width })
            where box.width > 3 && box.height < box.width*0.14 {
                let inside = parts.filter { $0.0.id != bar.id && box.minX <= $0.1.midX && $0.1.midX <= box.maxX }
                let top = inside.filter { $0.1.maxY < box.midY }
                let bottom = inside.filter { $0.1.minY > box.midY }
                guard !top.isEmpty, !bottom.isEmpty, top.count+bottom.count == inside.count else { continue }
                let left = await recognize(parts.filter { $0.1.midX < box.minX }.map { $0.0 }, depth: depth+1)
                let a = await recognize(top.map { $0.0 }, depth: depth+1)
                let b = await recognize(bottom.map { $0.0 }, depth: depth+1)
                let right = await recognize(parts.filter { $0.1.midX > box.maxX }.map { $0.0 }, depth: depth+1)
                if !a.isEmpty && !b.isEmpty { return left + "\\frac{\(a)}{\(b)}" + right }
            }
            if let base = parts.max(by: { $0.1.height < $1.1.height })?.1, base.height > 3 {
                for upper in [true,false] {
                    let script = parts.filter { pair in
                        let r = pair.1
                        return r.midX > base.maxX && r.height < base.height*0.8 &&
                            (upper ? r.maxY < base.midY : r.minY > base.midY)
                    }
                    guard let start = script.map({ $0.1.minX }).min() else { continue }
                    let rest = parts.filter { $0.1.midX < start }
                    guard !rest.isEmpty, rest.count+script.count == parts.count else { continue }
                    let a = await recognize(rest.map { $0.0 }, depth: depth+1)
                    let b = await recognize(script.map { $0.0 }, depth: depth+1)
                    if !a.isEmpty && !b.isEmpty { return a + (upper ? "^" : "_") + "{\(b)}" }
                }
            }
        }
        return normalize(await EditorViewModel.recognizeWriting(strokes))
    }

    static func image(_ value: String) -> UIImage? {
        guard !value.isEmpty, value.count <= 256 else { return nil }
        var renderer = MathImage(latex: value, fontSize: value.count > 60 ? 22 : 44, textColor: .black)
        renderer.contentInsets = UIEdgeInsets(top: 3,left: 3,bottom: 3,right: 3)
        let (error,image,_) = renderer.asImage()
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
                    Text("数学公式 · LaTeX").tag(true)
                }.pickerStyle(.segmented)
                if busy { ProgressView("正在识别手写内容") }
                TextEditor(text: math ? $latex : $text).disabled(busy)
                    .padding(8).overlay(RoundedRectangle(cornerRadius: 10).stroke(.secondary.opacity(0.25)))
                if math && !busy {
                    if let preview, rendered == latex {
                        Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 110).padding().background(Color.white)
                    } else { Text("请检查 LaTeX 公式，最多 256 个字符").foregroundStyle(.secondary) }
                }
                if failed { Text("请重新圈选同一图层内的手写笔迹").foregroundStyle(.red) }
            }.padding().navigationTitle("转换手写内容").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("插入") {
                        let value = (math ? latex : text).trimmingCharacters(in: .whitespacesAndNewlines)
                        if request.model.replaceWriting(request.strokes, page: request.page, value: value, formula: math ? preview : nil) {
                            dismiss()
                        } else { failed = true }
                    }.disabled(busy || (math ? preview == nil || rendered != latex : text.isEmpty))
                }
            }
        }.task(id: math) {
            busy = true
            let mode = math
            if mode && latex.isEmpty {
                let result = await MathInk.recognize(request.strokes)
                guard !Task.isCancelled else { return }
                latex = result
            } else if !mode && text.isEmpty {
                let result = await EditorViewModel.recognizeWriting(request.strokes)
                guard !Task.isCancelled else { return }
                text = result
            }
            busy = false
        }.task(id: latex) {
            let input = latex
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            preview = MathInk.image(input)
            rendered = input
        }
    }
}
