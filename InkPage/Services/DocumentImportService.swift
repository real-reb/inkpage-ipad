import Foundation
import UIKit
import WebKit
import SwiftMath

// MARK: - Markdown (GFM) -> HTML, VS Code Markdown PDF style

enum MarkdownHTML {
    @MainActor
    static func html(from markdown: String, baseDirectory: URL?) -> String {
        let body = bodyHTML(from: markdown, baseDirectory: baseDirectory)
        return """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        body{font-family:-apple-system,"PingFang SC","Helvetica Neue",sans-serif;font-size:15px;line-height:1.65;color:#24292f;margin:0;padding:8px 4px;word-wrap:break-word}
        h1{font-size:1.9em;font-weight:600;border-bottom:1px solid #d8dee4;padding-bottom:.3em;margin:.6em 0 .5em}
        h2{font-size:1.5em;font-weight:600;border-bottom:1px solid #d8dee4;padding-bottom:.3em;margin:1em 0 .5em}
        h3{font-size:1.25em;font-weight:600;margin:1em 0 .4em}
        h4{font-size:1.05em;font-weight:600;margin:1em 0 .4em}
        h5,h6{font-size:.95em;font-weight:600;margin:1em 0 .4em;color:#57606a}
        p{margin:.55em 0}
        a{color:#0969da;text-decoration:none}
        code{font-family:ui-monospace,Menlo,Consolas,monospace;font-size:.88em;background:#eff1f3;border-radius:6px;padding:.15em .35em}
        pre{background:#f6f8fa;border-radius:8px;padding:14px 16px;overflow:hidden;white-space:pre-wrap;word-break:break-all}
        pre code{background:transparent;padding:0;font-size:.85em;line-height:1.55}
        blockquote{border-left:4px solid #d0d7de;color:#57606a;margin:.7em 0;padding:.1em 1em}
        table{border-collapse:collapse;margin:.8em 0;width:100%;table-layout:auto;word-break:break-word}
        th,td{border:1px solid #d0d7de;padding:6px 13px}
        th{background:#f6f8fa;font-weight:600}
        tr:nth-child(even) td{background:#f6f8fa}
        ul,ol{padding-left:1.6em;margin:.5em 0}
        li{margin:.25em 0}
        li.task{list-style:none;margin-left:-1.35em}
        hr{border:none;border-top:2px solid #d8dee4;margin:1.4em 0}
        img{max-width:100%;height:auto}
        .math-block{text-align:center;margin:.8em 0}
        .math-inline{vertical-align:-0.35em}
        del{color:#57606a}
        </style></head><body>\(body)</body></html>
        """
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Render LaTeX to a PNG data URI via SwiftMath; nil on failure.
    @MainActor
    private static func mathImage(_ latex: String, display: Bool) -> String? {
        let label = MTMathUILabel()
        label.latex = latex
        label.fontSize = display ? 20 : 16
        label.textColor = UIColor(red: 0.14, green: 0.16, blue: 0.18, alpha: 1)
        label.labelMode = display ? .display : .text
        label.backgroundColor = .clear
        let size = label.sizeThatFits(CGSize(width: 2000, height: 2000))
        guard size.width > 1, size.height > 1, size.width < 4000, size.height < 2000 else { return nil }
        let pad: CGFloat = 4
        label.frame = CGRect(x: pad, y: pad, width: size.width, height: size.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: size.width + pad * 2, height: size.height + pad * 2), format: format)
        let image = renderer.image { ctx in
            label.layer.render(in: ctx.cgContext)
        }
        guard let data = image.pngData() else { return nil }
        let w = Int(size.width + pad * 2), h = Int(size.height + pad * 2)
        let cls = display ? "math-block-img" : "math-inline"
        return "<img class=\"\(cls)\" width=\"\(w)\" height=\"\(h)\" src=\"data:image/png;base64,\(data.base64EncodedString())\">"
    }

    @MainActor
    static func bodyHTML(from markdown: String, baseDirectory: URL?) -> String {
        var placeholders: [String] = []
        func stash(_ html: String) -> String {
            placeholders.append(html)
            return "\u{E000}\(placeholders.count - 1)\u{E001}"
        }
        var text = markdown.replacingOccurrences(of: "\r\n", with: "\n")

        // Fenced code blocks first (content untouched).
        text = replaceRegex(text, pattern: "(?m)^```[^\\n]*\\n([\\s\\S]*?)^```\\s*$") { m in
            stash("<pre><code>\(escape(m[1]))</code></pre>")
        }
        // Inline code
        text = replaceRegex(text, pattern: "`([^`\\n]+)`") { m in
            stash("<code>\(escape(m[1]))</code>")
        }
        // Block math $$...$$
        text = replaceRegex(text, pattern: "\\$\\$([\\s\\S]+?)\\$\\$") { m in
            let tex = m[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if let img = mathImage(tex, display: true) {
                return stash("<div class=\"math-block\">\(img)</div>")
            }
            return stash("<div class=\"math-block\"><code>\(escape(tex))</code></div>")
        }
        // Inline math $...$ (not escaped, single line)
        text = replaceRegex(text, pattern: "(?<!\\\\)\\$(?!\\s)([^$\\n]+?)(?<!\\s)\\$(?!\\d)") { m in
            let tex = m[1].trimmingCharacters(in: .whitespaces)
            if !tex.isEmpty, let img = mathImage(tex, display: false) {
                return stash(img)
            }
            return stash("<code>$\(escape(tex))$</code>")
        }

        let lines = text.components(separatedBy: "\n")
        var out: [String] = []
        var i = 0
        func isTableSeparator(_ s: String) -> Bool {
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.contains("-") && t.allSatisfy { "|-: ".contains($0) }
        }
        func splitRow(_ s: String) -> [String] {
            var t = s.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("|") { t.removeFirst() }
            if t.hasSuffix("|") { t.removeLast() }
            return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { i += 1; continue }
            // Placeholder-only line (code block / block math)
            if trimmed.hasPrefix("\u{E000}") && trimmed.hasSuffix("\u{E001}") {
                out.append(inline(trimmed, baseDirectory: baseDirectory))
                i += 1; continue
            }
            // Table: header row + separator
            if trimmed.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                let header = splitRow(line)
                let aligns = splitRow(lines[i + 1]).map { cell -> String in
                    let c = cell.trimmingCharacters(in: .whitespaces)
                    if c.hasPrefix(":") && c.hasSuffix(":") { return "center" }
                    if c.hasSuffix(":") { return "right" }
                    return "left"
                }
                var rows: [[String]] = []
                i += 2
                while i < lines.count, lines[i].contains("|"),
                      !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(splitRow(lines[i])); i += 1
                }
                var t = "<table><thead><tr>"
                for (idx, cell) in header.enumerated() {
                    let a = idx < aligns.count ? aligns[idx] : "left"
                    t += "<th style=\"text-align:\(a)\">\(inline(cell, baseDirectory: baseDirectory))</th>"
                }
                t += "</tr></thead><tbody>"
                for row in rows {
                    t += "<tr>"
                    for idx in header.indices {
                        let a = idx < aligns.count ? aligns[idx] : "left"
                        let cell = idx < row.count ? row[idx] : ""
                        t += "<td style=\"text-align:\(a)\">\(inline(cell, baseDirectory: baseDirectory))</td>"
                    }
                    t += "</tr>"
                }
                t += "</tbody></table>"
                out.append(t); continue
            }
            // Headings
            if let m = match(trimmed, pattern: "^(#{1,6})\\s+(.*)$") {
                let level = m[1].count
                out.append("<h\(level)>\(inline(m[2], baseDirectory: baseDirectory))</h\(level)>")
                i += 1; continue
            }
            // Horizontal rule
            if match(trimmed, pattern: "^(---+|\\*\\*\\*+|___+)$") != nil {
                out.append("<hr>"); i += 1; continue
            }
            // Blockquote (consecutive)
            if trimmed.hasPrefix(">") {
                var quote: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    var q = lines[i].trimmingCharacters(in: .whitespaces)
                    q.removeFirst()
                    if q.hasPrefix(" ") { q.removeFirst() }
                    quote.append(q); i += 1
                }
                out.append("<blockquote>\(bodyHTML(from: quote.joined(separator: "\n"), baseDirectory: baseDirectory))</blockquote>")
                continue
            }
            // Lists (flat, with task items)
            let ulMatch = match(trimmed, pattern: "^[-*+]\\s+(.*)$")
            let olMatch = match(trimmed, pattern: "^\\d+[.)]\\s+(.*)$")
            if ulMatch != nil || olMatch != nil {
                let ordered = olMatch != nil
                var items: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    let m = ordered ? match(t, pattern: "^\\d+[.)]\\s+(.*)$")
                                    : match(t, pattern: "^[-*+]\\s+(.*)$")
                    guard let m else { break }
                    var content = m[1]
                    var cls = ""
                    if content.hasPrefix("[ ] ") {
                        cls = " class=\"task\""; content = "☐ " + String(content.dropFirst(4))
                    } else if content.hasPrefix("[x] ") || content.hasPrefix("[X] ") {
                        cls = " class=\"task\""; content = "☑ " + String(content.dropFirst(4))
                    }
                    items.append("<li\(cls)>\(inline(content, baseDirectory: baseDirectory))</li>")
                    i += 1
                }
                out.append(ordered ? "<ol>\(items.joined())</ol>" : "<ul>\(items.joined())</ul>")
                continue
            }
            // Paragraph (until blank / block start)
            var para: [String] = [trimmed]
            i += 1
            while i < lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("#") || t.hasPrefix(">") || t.hasPrefix("\u{E000}")
                    || match(t, pattern: "^[-*+]\\s+") != nil
                    || match(t, pattern: "^\\d+[.)]\\s+") != nil
                    || (t.contains("|") && i + 1 < lines.count && isTableSeparator(lines[i + 1])) {
                    break
                }
                para.append(t); i += 1
            }
            out.append("<p>" + para.map { inline($0, baseDirectory: baseDirectory) }.joined(separator: "<br>") + "</p>")
        }
        var result = out.joined(separator: "\n")
        for (idx, html) in placeholders.enumerated() {
            result = result.replacingOccurrences(of: "\u{E000}\(idx)\u{E001}", with: html)
        }
        return result
    }

    /// Inline formatting on already-placeholder-protected text.
    private static func inline(_ raw: String, baseDirectory: URL?) -> String {
        var s = escape(raw)
        // Images ![alt](src)
        s = replaceRegex(s, pattern: "!\\[([^\\]]*)\\]\\(([^)\\s]+)\\)") { m in
            let alt = m[1], src = m[2]
            if src.hasPrefix("http://") || src.hasPrefix("https://") || src.hasPrefix("data:") {
                return "<img alt=\"\(alt)\" src=\"\(src)\">"
            }
            if let baseDirectory {
                let file = baseDirectory.appendingPathComponent(src.removingPercentEncoding ?? src)
                if let data = try? Data(contentsOf: file), data.count < 8_000_000 {
                    let ext = file.pathExtension.lowercased()
                    let mime = ext == "png" ? "image/png" : ext == "gif" ? "image/gif" : ext == "webp" ? "image/webp" : ext == "svg" ? "image/svg+xml" : "image/jpeg"
                    return "<img alt=\"\(alt)\" src=\"data:\(mime);base64,\(data.base64EncodedString())\">"
                }
            }
            return "<span>[图片：\(alt)]</span>"
        }
        // Links [text](url)
        s = replaceRegex(s, pattern: "\\[([^\\]]+)\\]\\(([^)\\s]+)\\)") { m in
            "<a href=\"\(m[2])\">\(m[1])</a>"
        }
        s = replaceRegex(s, pattern: "\\*\\*\\*([^*]+)\\*\\*\\*") { "<strong><em>\($0[1])</em></strong>" }
        s = replaceRegex(s, pattern: "\\*\\*([^*]+)\\*\\*") { "<strong>\($0[1])</strong>" }
        s = replaceRegex(s, pattern: "__([^_]+)__") { "<strong>\($0[1])</strong>" }
        s = replaceRegex(s, pattern: "(?<!\\*)\\*([^\\*\\n]+)\\*(?!\\*)") { "<em>\($0[1])</em>" }
        s = replaceRegex(s, pattern: "~~([^~]+)~~") { "<del>\($0[1])</del>" }
        return s
    }

    private static func match(_ s: String, pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { idx in
            guard let r = Range(m.range(at: idx), in: s) else { return "" }
            return String(s[r])
        }
    }

    private static func replaceRegex(_ s: String, pattern: String,
                                     _ transform: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        var result = ""
        var last = s.startIndex
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let full = Range(m.range, in: s) else { continue }
            result += s[last..<full.lowerBound]
            let groups = (0..<m.numberOfRanges).map { idx -> String in
                guard let r = Range(m.range(at: idx), in: s) else { return "" }
                return String(s[r])
            }
            result += transform(groups)
            last = full.upperBound
        }
        result += s[last...]
        return result
    }
}

// MARK: - Web content -> paginated PDF

@MainActor
final class WebPDFConverter: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<Data?, Never>?
    private var finished = false
    private var settleDelay: TimeInterval = 0.8
    private var margin: CGFloat = 36
    private var pageSize = CGSize(width: 595, height: 842)
    private var renderScheduled = false

    func pdf(fromHTML html: String, baseDirectory: URL?,
             progress: @escaping (String) -> Void) async -> Data? {
        progress("正在排版…")
        settleDelay = 0.8; margin = 36; pageSize = CGSize(width: 595, height: 842)
        return await load { web in web.loadHTMLString(html, baseURL: baseDirectory) }
    }

    func pdf(fromOfficeFile url: URL,
             progress: @escaping (String) -> Void) async -> Data? {
        progress("正在打开文档…")
        settleDelay = 2.0; margin = 18
        let ext = url.pathExtension.lowercased()
        pageSize = (ext == "ppt" || ext == "pptx")
            ? CGSize(width: 842, height: 474)   // 16:9 slides, landscape
            : CGSize(width: 595, height: 842)
        return await load { web in
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    private func load(_ start: (WKWebView) -> Void) async -> Data? {
        let config = WKWebViewConfiguration()
        let web = WKWebView(frame: CGRect(origin: .zero, size: pageSize),
                            configuration: config)
        web.navigationDelegate = self
        web.isUserInteractionEnabled = false
        web.alpha = 0.01
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows }).first(where: { $0.isKeyWindow })
            ?? UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first?.windows.first {
            window.insertSubview(web, at: 0)
        }
        webView = web
        renderScheduled = false
        finished = false
        let data: Data? = await withCheckedContinuation { cont in
            continuation = cont
            start(web)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 90_000_000_000)
                self?.finish(nil)
            }
        }
        web.removeFromSuperview()
        webView = nil
        return data
    }

    private func finish(_ data: Data?) {
        guard !finished else { return }
        finished = true
        continuation?.resume(returning: data)
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !renderScheduled else { return }
        renderScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.settleDelay * 1_000_000_000))
            self.renderPDF(webView)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        finish(nil)
    }

    private func renderPDF(_ web: WKWebView) {
        let pageRect = CGRect(origin: .zero, size: pageSize)
        let printable = pageRect.insetBy(dx: margin, dy: margin)
        let renderer = UIPrintPageRenderer()
        let formatter = web.viewPrintFormatter()
        formatter.perPageContentInsets = .zero
        renderer.addPrintFormatter(formatter, startingAtPageAt: 0)
        renderer.setValue(NSValue(cgRect: pageRect), forKey: "paperRect")
        renderer.setValue(NSValue(cgRect: printable), forKey: "printableRect")
        let pages = min(renderer.numberOfPages, 300)
        guard pages > 0 else { finish(nil); return }
        let data = NSMutableData()
        UIGraphicsBeginPDFContextToData(data, pageRect, nil)
        for page in 0..<pages {
            UIGraphicsBeginPDFPageWithInfo(pageRect, nil)
            renderer.drawPage(at: page, in: UIGraphicsGetPDFContextBounds())
        }
        UIGraphicsEndPDFContext()
        finish(data as Data)
    }
}
