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

// MARK: - Native OOXML (.docx) -> Paginated Print HTML Converter

enum DocxHTMLConverter {
    struct ConvertedDocument {
        let html: String
        let pageSize: CGSize
        let margins: UIEdgeInsets
    }

    private struct StyleDef {
        var fontSizePt: Double?
        var bold: Bool?
        var italic: Bool?
        var colorHex: String?
        var align: String?
        var spaceBeforePt: Double?
        var spaceAfterPt: Double?
        var lineSpacing: Double?
        var firstLineIndentPt: Double?
        var leftIndentPt: Double?
        var outlineLevel: Int?
        var basedOn: String?
    }

    static func convert(url: URL) -> ConvertedDocument? {
        guard let entries = try? AudioArchiveExporter.readZip(from: url),
              let docXML = entries["word/document.xml"] else { return nil }

        let rels = parseRelationships(entries["word/_rels/document.xml.rels"])
        let styles = parseStyles(entries["word/styles.xml"])
        let parser = DocumentXMLParser(entries: entries, rels: rels, styles: styles)
        let xml = XMLParser(data: docXML)
        xml.delegate = parser
        xml.shouldProcessNamespaces = false
        guard xml.parse(), !parser.bodyHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let pgSize = parser.pageSize
        let margins = parser.margins
        let defaultFontPt = parser.defaultFontPt
        let html = """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        html,body{margin:0;padding:0;background:#fff;color:#111;-webkit-text-size-adjust:100%;}
        body{font-family:"Songti SC","STSong","PingFang SC","Times New Roman",serif;font-size:\(String(format: "%.2f", defaultFontPt))pt;line-height:1.45;word-wrap:break-word;overflow-wrap:break-word;}
        p{margin:0 0 4pt 0;min-height:0.6em;}
        h1,h2,h3,h4,h5,h6{break-after:avoid;page-break-after:avoid;color:#111;}
        a{color:inherit;text-decoration:none;}
        a.ext-link{color:#0969da;text-decoration:underline;}
        .docx-page-break{page-break-before:always;break-before:page;height:0;margin:0;padding:0;}
        table{border-collapse:collapse;width:100%;max-width:100%;margin:6pt 0;table-layout:auto;font-size:0.95em;}
        tr{break-inside:avoid;page-break-inside:avoid;}
        td,th{border:0.6pt solid #555;padding:3pt 5pt;vertical-align:top;word-break:break-word;}
        table.no-border td,table.no-border th{border:none;}
        img{max-width:100%;height:auto;vertical-align:middle;break-inside:avoid;page-break-inside:avoid;}
        .docx-img-block{display:block;margin:6pt auto;max-width:100%;height:auto;break-inside:avoid;page-break-inside:avoid;}
        .docx-math{font-family:"Times New Roman",Georgia,serif;font-style:italic;}
        .docx-frac{display:inline-flex;flex-direction:column;vertical-align:middle;text-align:center;font-size:0.88em;margin:0 2pt;}
        .docx-frac>span:first-child{border-bottom:0.6pt solid currentColor;padding:0 2pt;}
        .docx-frac>span:last-child{padding:0 2pt;}
        </style></head><body>\(parser.bodyHTML)</body></html>
        """
        return ConvertedDocument(html: html, pageSize: pgSize, margins: margins)
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func parseRelationships(_ data: Data?) -> [String: (target: String, external: Bool)] {
        guard let data else { return [:] }
        final class RelParser: NSObject, XMLParserDelegate {
            var map: [String: (String, Bool)] = [:]
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName qName: String?, attributes: [String: String]) {
                guard elementName == "Relationship" || elementName.hasSuffix(":Relationship"),
                      let id = attributes["Id"], let target = attributes["Target"] else { return }
                let ext = attributes["TargetMode"]?.lowercased() == "external"
                map[id] = (target, ext)
            }
        }
        let p = RelParser()
        let xml = XMLParser(data: data)
        xml.delegate = p
        _ = xml.parse()
        return p.map
    }

    private static func parseStyles(_ data: Data?) -> [String: StyleDef] {
        guard let data else { return [:] }
        final class StyleParser: NSObject, XMLParserDelegate {
            var map: [String: StyleDef] = [:]
            private var curID: String?
            private var cur = StyleDef()
            private var inPPr = false
            private var inRPr = false

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName qName: String?, attributes: [String: String]) {
                switch elementName {
                case "w:style":
                    curID = attributes["w:styleId"]
                    cur = StyleDef()
                case "w:basedOn":
                    cur.basedOn = attributes["w:val"]
                case "w:pPr": inPPr = true
                case "w:rPr": inRPr = true
                case "w:jc" where inPPr:
                    cur.align = attributes["w:val"]
                case "w:outlineLvl" where inPPr:
                    if let v = attributes["w:val"], let n = Int(v) { cur.outlineLevel = n }
                case "w:spacing" where inPPr:
                    if let b = attributes["w:before"], let d = Double(b) { cur.spaceBeforePt = d / 20.0 }
                    if let a = attributes["w:after"], let d = Double(a) { cur.spaceAfterPt = d / 20.0 }
                    if let l = attributes["w:line"], let d = Double(l), d > 0 {
                        let rule = attributes["w:lineRule"] ?? "auto"
                        if rule == "auto" { cur.lineSpacing = max(1.0, min(3.0, d / 240.0)) }
                    }
                case "w:ind" where inPPr:
                    if let fl = attributes["w:firstLine"], let d = Double(fl) { cur.firstLineIndentPt = d / 20.0 }
                    if let l = attributes["w:left"], let d = Double(l) { cur.leftIndentPt = d / 20.0 }
                case "w:sz" where inRPr:
                    if let v = attributes["w:val"], let d = Double(v) { cur.fontSizePt = d / 2.0 }
                case "w:b" where inRPr:
                    cur.bold = (attributes["w:val"] != "0" && attributes["w:val"]?.lowercased() != "false")
                case "w:i" where inRPr:
                    cur.italic = (attributes["w:val"] != "0" && attributes["w:val"]?.lowercased() != "false")
                case "w:color" where inRPr:
                    if let v = attributes["w:val"], v.lowercased() != "auto", v.count == 6 { cur.colorHex = "#" + v }
                default: break
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                        qualifiedName qName: String?) {
                switch elementName {
                case "w:pPr": inPPr = false
                case "w:rPr": inRPr = false
                case "w:style":
                    if let id = curID { map[id] = cur }
                    curID = nil
                default: break
                }
            }
        }
        let p = StyleParser()
        let xml = XMLParser(data: data)
        xml.delegate = p
        _ = xml.parse()
        return p.map
    }

    private final class DocumentXMLParser: NSObject, XMLParserDelegate {
        let entries: [String: Data]
        let rels: [String: (target: String, external: Bool)]
        let styles: [String: StyleDef]

        var bodyHTML = ""
        var pageSize = CGSize(width: 595, height: 842)
        var margins = UIEdgeInsets(top: 56, left: 54, bottom: 56, right: 54)
        var defaultFontPt: Double = 10.5

        private var stack: [String] = []
        private var inBody = false
        private var inParagraph = false
        private var inPPr = false
        private var inRun = false
        private var inRPr = false
        private var inText = false
        private var inHyperlink = false
        private var inFieldInstr = false
        private var inDrawingAnchor = false
        private var inMath = false
        private var inTable = false
        private var inTcPr = false

        private var pStyleID: String?
        private var pAlign: String?
        private var pSpaceBefore: Double?
        private var pSpaceAfter: Double?
        private var pLineSpacing: Double?
        private var pFirstIndent: Double?
        private var pLeftIndent: Double?
        private var pPageBreakBefore = false
        private var pHasNumPr = false
        private var pRunsHTML = ""
        private var pHasPageBreakAfter = false
        private var emittedAnything = false

        private var rBold: Bool?
        private var rItalic: Bool?
        private var rUnderline = false
        private var rStrike = false
        private var rFontSizePt: Double?
        private var rColorHex: String?
        private var rVertAlign: String?
        private var rBuffer = ""
        private var rImageHTML = ""
        private var pendingExtentEMU: (cx: Double, cy: Double)?

        private var linkHref: String?
        private var linkIsExternal = false

        private var tcColSpan = 1
        private var tcBgHex: String?
        private var tcWidthPt: Double?
        private var tcSkipMerge = false
        private var tableDepth = 0

        private var mathStack: [(tag: String, buf: String, extra: String)] = []

        init(entries: [String: Data], rels: [String: (target: String, external: Bool)], styles: [String: StyleDef]) {
            self.entries = entries
            self.rels = rels
            self.styles = styles
            if let normal = styles["Normal"] ?? styles["a"], let sz = normal.fontSizePt, sz >= 8 && sz <= 18 {
                self.defaultFontPt = sz
            }
        }

        private func resolvedStyle(_ styleID: String?) -> StyleDef {
            guard var curID = styleID else { return StyleDef() }
            var chain: [StyleDef] = []
            var seen = Set<String>()
            while !seen.contains(curID), let s = styles[curID] {
                seen.insert(curID)
                chain.append(s)
                guard let parent = s.basedOn else { break }
                curID = parent
            }
            var merged = StyleDef()
            for s in chain.reversed() {
                if let v = s.fontSizePt { merged.fontSizePt = v }
                if let v = s.bold { merged.bold = v }
                if let v = s.italic { merged.italic = v }
                if let v = s.colorHex { merged.colorHex = v }
                if let v = s.align { merged.align = v }
                if let v = s.spaceBeforePt { merged.spaceBeforePt = v }
                if let v = s.spaceAfterPt { merged.spaceAfterPt = v }
                if let v = s.lineSpacing { merged.lineSpacing = v }
                if let v = s.firstLineIndentPt { merged.firstLineIndentPt = v }
                if let v = s.leftIndentPt { merged.leftIndentPt = v }
                if let v = s.outlineLevel { merged.outlineLevel = v }
            }
            return merged
        }

        private func mediaDataURI(forRelID rID: String) -> String? {
            guard let rel = rels[rID], !rel.external else { return nil }
            var path = rel.target
            if path.hasPrefix("/") { path.removeFirst() }
            if !path.hasPrefix("word/") { path = "word/" + path }
            guard let data = entries[path], !data.isEmpty, data.count < 16_000_000 else { return nil }
            let ext = (path as NSString).pathExtension.lowercased()
            let mime: String
            switch ext {
            case "png": mime = "image/png"
            case "gif": mime = "image/gif"
            case "webp": mime = "image/webp"
            case "bmp": mime = "image/bmp"
            case "tif", "tiff": mime = "image/tiff"
            case "svg": mime = "image/svg+xml"
            case "jpg", "jpeg": mime = "image/jpeg"
            case "emf", "wmf":
                // Skip raw WMF/EMF binaries that WebKit cannot render; fallback image if any.
                return nil
            default: mime = "image/png"
            }
            return "data:\(mime);base64,\(data.base64EncodedString())"
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes: [String: String]) {
            stack.append(elementName)
            if elementName == "w:body" { inBody = true; return }
            guard inBody else { return }

            // Page geometry & section breaks
            if elementName == "w:pgSz" {
                if let wStr = attributes["w:w"], let hStr = attributes["w:h"],
                   let wTw = Double(wStr), let hTw = Double(hStr), wTw > 1000, hTw > 1000 {
                    pageSize = CGSize(width: wTw / 20.0, height: hTw / 20.0)
                }
            } else if elementName == "w:pgMar" {
                let top = (Double(attributes["w:top"] ?? "") ?? 1440) / 20.0
                let bot = (Double(attributes["w:bottom"] ?? "") ?? 1440) / 20.0
                let left = (Double(attributes["w:left"] ?? "") ?? 1440) / 20.0
                let right = (Double(attributes["w:right"] ?? "") ?? 1440) / 20.0
                margins = UIEdgeInsets(
                    top: CGFloat(max(24, min(96, top))),
                    left: CGFloat(max(24, min(96, left))),
                    bottom: CGFloat(max(24, min(96, bot))),
                    right: CGFloat(max(24, min(96, right)))
                )
            } else if elementName == "w:sectPr" && inPPr && emittedAnything {
                pHasPageBreakAfter = true
            }

            // Tables
            if elementName == "w:tbl" {
                tableDepth += 1
                inTable = true
                bodyHTML += "<table>"
                return
            } else if elementName == "w:tr" {
                bodyHTML += "<tr>"
                return
            } else if elementName == "w:tc" {
                tcColSpan = 1; tcBgHex = nil; tcWidthPt = nil; tcSkipMerge = false
                return
            } else if elementName == "w:tcPr" {
                inTcPr = true
                return
            } else if inTcPr {
                if elementName == "w:gridSpan", let v = attributes["w:val"], let n = Int(v), n > 1 {
                    tcColSpan = n
                } else if elementName == "w:shd", let fill = attributes["w:fill"],
                          fill.lowercased() != "auto", fill.count == 6 {
                    tcBgHex = "#" + fill
                } else if elementName == "w:tcW", let w = attributes["w:w"], let d = Double(w),
                          (attributes["w:type"] ?? "dxa") == "dxa", d > 0 {
                    tcWidthPt = d / 20.0
                } else if elementName == "w:vMerge" && attributes["w:val"] != "restart" {
                    tcSkipMerge = true
                }
                return
            }

            // Paragraphs
            if elementName == "w:p" {
                inParagraph = true
                pStyleID = nil; pAlign = nil; pSpaceBefore = nil; pSpaceAfter = nil
                pLineSpacing = nil; pFirstIndent = nil; pLeftIndent = nil
                pPageBreakBefore = false; pHasNumPr = false; pHasPageBreakAfter = false
                pRunsHTML = ""
                return
            }
            if inParagraph && elementName == "w:pPr" { inPPr = true; return }
            if inPPr {
                switch elementName {
                case "w:pStyle": pStyleID = attributes["w:val"]
                case "w:jc": pAlign = attributes["w:val"]
                case "w:pageBreakBefore" where attributes["w:val"] != "0" && attributes["w:val"]?.lowercased() != "false":
                    pPageBreakBefore = true
                case "w:numPr": pHasNumPr = true
                case "w:spacing":
                    if let b = attributes["w:before"], let d = Double(b) { pSpaceBefore = d / 20.0 }
                    if let a = attributes["w:after"], let d = Double(a) { pSpaceAfter = d / 20.0 }
                    if let l = attributes["w:line"], let d = Double(l), d > 0 {
                        let rule = attributes["w:lineRule"] ?? "auto"
                        if rule == "auto" { pLineSpacing = max(1.0, min(3.0, d / 240.0)) }
                    }
                case "w:ind":
                    if let fl = attributes["w:firstLine"], let d = Double(fl) { pFirstIndent = d / 20.0 }
                    if let l = attributes["w:left"], let d = Double(l) { pLeftIndent = d / 20.0 }
                default: break
                }
                return
            }

            // Hyperlinks
            if elementName == "w:hyperlink" {
                inHyperlink = true
                linkHref = nil; linkIsExternal = false
                if let rID = attributes["r:id"], let rel = rels[rID], rel.external {
                    linkHref = rel.target
                    linkIsExternal = true
                }
                return
            }

            // Math
            if elementName == "m:oMath" || elementName == "m:oMathPara" {
                inMath = true
                mathStack.append((elementName, "", ""))
                return
            }
            if inMath {
                if ["m:f", "m:num", "m:den", "m:sSup", "m:sSub", "m:sSubSup", "m:e", "m:sup", "m:sub", "m:rad", "m:t"].contains(elementName) {
                    mathStack.append((elementName, "", ""))
                }
                return
            }

            // Runs
            if elementName == "w:r" {
                inRun = true
                rBold = nil; rItalic = nil; rUnderline = false; rStrike = false
                rFontSizePt = nil; rColorHex = nil; rVertAlign = nil
                rBuffer = ""; rImageHTML = ""; pendingExtentEMU = nil
                return
            }
            if inRun && elementName == "w:rPr" { inRPr = true; return }
            if inRPr {
                switch elementName {
                case "w:b": rBold = (attributes["w:val"] != "0" && attributes["w:val"]?.lowercased() != "false")
                case "w:i": rItalic = (attributes["w:val"] != "0" && attributes["w:val"]?.lowercased() != "false")
                case "w:u": rUnderline = (attributes["w:val"]?.lowercased() != "none")
                case "w:strike", "w:dstrike": rStrike = (attributes["w:val"] != "0" && attributes["w:val"]?.lowercased() != "false")
                case "w:sz":
                    if let v = attributes["w:val"], let d = Double(v) { rFontSizePt = d / 2.0 }
                case "w:color":
                    if let v = attributes["w:val"], v.lowercased() != "auto", v.count == 6 { rColorHex = "#" + v }
                case "w:vertAlign": rVertAlign = attributes["w:val"]
                default: break
                }
                return
            }

            if elementName == "w:instrText" { inFieldInstr = true; return }
            if elementName == "w:t" { inText = true; return }
            if elementName == "w:tab" && inRun { rBuffer += "&emsp;"; return }
            if elementName == "w:br" && inRun {
                if attributes["w:type"] == "page" {
                    if emittedAnything { pHasPageBreakAfter = true }
                } else {
                    rBuffer += "<br>"
                }
                return
            }
            if elementName == "wp:anchor" { inDrawingAnchor = true; return }
            if elementName == "wp:extent" {
                if let cx = Double(attributes["cx"] ?? ""), let cy = Double(attributes["cy"] ?? ""), cx > 0, cy > 0 {
                    pendingExtentEMU = (cx, cy)
                }
                return
            }
            if elementName == "a:blip", let rID = attributes["r:embed"] ?? attributes["r:link"],
               let uri = mediaDataURI(forRelID: rID) {
                let cls = inDrawingAnchor ? " class=\"docx-img-block\"" : ""
                var sizeAttr = ""
                if let ext = pendingExtentEMU {
                    let wPt = ext.cx / 12700.0
                    let maxW = Double(pageSize.width - margins.left - margins.right)
                    let scale = wPt > maxW ? (maxW / wPt) : 1.0
                    sizeAttr = String(format: " style=\"width:%.1fpt;max-width:100%%;height:auto;\"", wPt * scale)
                }
                rImageHTML += "<img\(cls)\(sizeAttr) src=\"\(uri)\">"
                return
            }
            if elementName == "v:imagedata", let rID = attributes["r:id"] ?? attributes["o:relid"],
               let uri = mediaDataURI(forRelID: rID) {
                rImageHTML += "<img class=\"docx-img-block\" src=\"\(uri)\">"
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inFieldInstr { return }
            if inMath, !mathStack.isEmpty, mathStack.last?.tag == "m:t" {
                mathStack[mathStack.count - 1].buf += DocxHTMLConverter.escape(string)
                return
            }
            if inText && inRun {
                rBuffer += DocxHTMLConverter.escape(string)
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            if !stack.isEmpty { stack.removeLast() }
            if elementName == "w:body" { inBody = false; return }
            guard inBody else { return }

            if elementName == "w:tcPr" {
                inTcPr = false
                if !tcSkipMerge {
                    var attrs = ""
                    if tcColSpan > 1 { attrs += " colspan=\"\(tcColSpan)\"" }
                    var st = ""
                    if let bg = tcBgHex { st += "background:\(bg);" }
                    if let w = tcWidthPt, w > 12 { st += String(format: "width:%.1fpt;", w) }
                    if !st.isEmpty { attrs += " style=\"\(st)\"" }
                    bodyHTML += "<td\(attrs)>"
                }
                return
            }
            if elementName == "w:tc" {
                if !tcSkipMerge { bodyHTML += "</td>" }
                tcSkipMerge = false
                return
            }
            if elementName == "w:tr" { bodyHTML += "</tr>"; return }
            if elementName == "w:tbl" {
                bodyHTML += "</table>"
                tableDepth = max(0, tableDepth - 1)
                inTable = tableDepth > 0
                emittedAnything = true
                return
            }
            if elementName == "w:pPr" { inPPr = false; return }
            if elementName == "w:rPr" { inRPr = false; return }
            if elementName == "w:t" { inText = false; return }
            if elementName == "w:instrText" { inFieldInstr = false; return }
            if elementName == "wp:anchor" { inDrawingAnchor = false; return }

            if inMath, let top = mathStack.last, top.tag == elementName {
                mathStack.removeLast()
                var rendered = top.buf
                switch elementName {
                case "m:sup": rendered = "<sup>\(top.buf)</sup>"
                case "m:sub": rendered = "<sub>\(top.buf)</sub>"
                case "m:rad": rendered = "&radic;<span style=\"border-top:0.6pt solid currentColor;padding:0 1pt;\">\(top.buf)</span>"
                case "m:f": rendered = "<span class=\"docx-frac\">\(top.buf)</span>"
                case "m:num", "m:den": rendered = "<span>\(top.buf)</span>"
                case "m:oMath", "m:oMathPara":
                    inMath = false
                    pRunsHTML += "<span class=\"docx-math\">\(top.buf)</span>"
                    return
                default: break
                }
                if !mathStack.isEmpty {
                    mathStack[mathStack.count - 1].buf += rendered
                }
                return
            }

            if elementName == "w:r" {
                inRun = false
                let styleDef = resolvedStyle(pStyleID)
                var content = rBuffer + rImageHTML
                if !content.isEmpty {
                    let isBold = rBold ?? styleDef.bold ?? false
                    let isItalic = rItalic ?? styleDef.italic ?? false
                    var css = ""
                    if let sz = rFontSizePt { css += String(format: "font-size:%.1fpt;", sz) }
                    if let col = rColorHex { css += "color:\(col);" }
                    if isBold { content = "<strong>\(content)</strong>" }
                    if isItalic { content = "<em>\(content)</em>" }
                    if rUnderline { content = "<u>\(content)</u>" }
                    if rStrike { content = "<del>\(content)</del>" }
                    if rVertAlign == "superscript" { content = "<sup>\(content)</sup>" }
                    else if rVertAlign == "subscript" { content = "<sub>\(content)</sub>" }
                    if !css.isEmpty { content = "<span style=\"\(css)\">\(content)</span>" }
                    if inHyperlink && linkIsExternal, let href = linkHref {
                        content = "<a class=\"ext-link\" href=\"\(DocxHTMLConverter.escape(href))\">\(content)</a>"
                    }
                    pRunsHTML += content
                }
                rBuffer = ""; rImageHTML = ""
                return
            }

            if elementName == "w:hyperlink" {
                inHyperlink = false; linkHref = nil; linkIsExternal = false
                return
            }

            if elementName == "w:p" {
                inParagraph = false
                let st = resolvedStyle(pStyleID)
                if pPageBreakBefore && emittedAnything && !inTable {
                    bodyHTML += "<div class=\"docx-page-break\"></div>"
                }
                var css = ""
                let align = pAlign ?? st.align
                switch align {
                case "center": css += "text-align:center;"
                case "right", "end": css += "text-align:right;"
                case "both", "distribute": css += "text-align:justify;"
                default: break
                }
                if let sb = pSpaceBefore ?? st.spaceBeforePt, sb > 0 { css += String(format: "margin-top:%.1fpt;", sb) }
                if let sa = pSpaceAfter ?? st.spaceAfterPt { css += String(format: "margin-bottom:%.1fpt;", max(0, sa)) }
                if let ls = pLineSpacing ?? st.lineSpacing { css += String(format: "line-height:%.2f;", ls) }
                if let fi = pFirstIndent ?? st.firstLineIndentPt, fi > 0 { css += String(format: "text-indent:%.1fpt;", fi) }
                if let li = pLeftIndent ?? st.leftIndentPt, li > 0 { css += String(format: "margin-left:%.1fpt;", li) }
                if let sz = st.fontSizePt { css += String(format: "font-size:%.1fpt;", sz) }
                if let col = st.colorHex { css += "color:\(col);" }

                let tag: String
                if let lvl = st.outlineLevel, (0...5).contains(lvl) {
                    tag = "h\(lvl + 1)"
                } else if let sid = pStyleID?.lowercased(), sid.hasPrefix("heading"), let n = Int(sid.dropFirst(7)), (1...6).contains(n) {
                    tag = "h\(n)"
                } else {
                    tag = "p"
                }
                let inner = pRunsHTML.isEmpty ? "&nbsp;" : (pHasNumPr ? "• " + pRunsHTML : pRunsHTML)
                let styleAttr = css.isEmpty ? "" : " style=\"\(css)\""
                bodyHTML += "<\(tag)\(styleAttr)>\(inner)</\(tag)>"
                if !pRunsHTML.isEmpty { emittedAnything = true }
                if pHasPageBreakAfter && !inTable {
                    bodyHTML += "<div class=\"docx-page-break\"></div>"
                }
                return
            }
        }
    }
}

// MARK: - Web content -> paginated PDF

@MainActor
final class WebPDFConverter: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<Data?, Never>?
    private var finished = false
    private var settleDelay: TimeInterval = 0.8
    private var margins = UIEdgeInsets(top: 36, left: 36, bottom: 36, right: 36)
    private var pageSize = CGSize(width: 595, height: 842)
    private var normalizeOfficeDOM = false
    private var renderScheduled = false

    func pdf(fromHTML html: String, baseDirectory: URL?,
             progress: @escaping (String) -> Void) async -> Data? {
        progress(L10n("正在排版…"))
        settleDelay = 0.8
        margins = UIEdgeInsets(top: 36, left: 36, bottom: 36, right: 36)
        pageSize = CGSize(width: 595, height: 842)
        normalizeOfficeDOM = false
        return await load { web in web.loadHTMLString(html, baseURL: baseDirectory) }
    }

    func pdf(fromOfficeFile url: URL,
             progress: @escaping (String) -> Void) async -> Data? {
        let ext = url.pathExtension.lowercased()
        // 1) Native OOXML `.docx` converter: preserves page size, margins, explicit page breaks,
        //    headings, tables, in-flow images, math, and clean non-underlined TOC without QuickLook drift!
        if ext == "docx" || (ext == "doc" && Self.isPKZipFile(url)) {
            progress(L10n("正在解析 Word 文档…"))
            if let converted = DocxHTMLConverter.convert(url: url) {
                progress(L10n("正在排版生成 PDF…"))
                settleDelay = 0.9
                pageSize = converted.pageSize
                margins = converted.margins
                normalizeOfficeDOM = false
                return await load { web in
                    web.loadHTMLString(converted.html, baseURL: url.deletingLastPathComponent())
                }
            }
        }

        // 2) Legacy binary `.doc`, `.ppt/.pptx`, `.xls/.xlsx` via WebKit with true A4 printable width
        //    and post-load DOM/CSS cleanup so floating shapes never overlap text and fonts stay true-scale.
        progress(L10n("正在打开文档…"))
        settleDelay = 1.8
        if ext == "ppt" || ext == "pptx" {
            pageSize = CGSize(width: 842, height: 474)   // 16:9 slides, landscape
            margins = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
            normalizeOfficeDOM = false
        } else {
            pageSize = CGSize(width: 595, height: 842)
            margins = (ext == "doc" || ext == "docx" || ext == "rtf")
                ? UIEdgeInsets(top: 42, left: 42, bottom: 42, right: 42)
                : UIEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
            normalizeOfficeDOM = (ext == "doc" || ext == "docx" || ext == "rtf")
        }
        return await load { web in
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    private static func isPKZipFile(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let hdr = (try? fh.read(upToCount: 4)) ?? Data()
        return hdr.count >= 4 && hdr[0] == 0x50 && hdr[1] == 0x4B && hdr[2] == 0x03 && hdr[3] == 0x04
    }

    private func load(_ start: (WKWebView) -> Void) async -> Data? {
        let config = WKWebViewConfiguration()
        // Size the WebView strictly to the printable content box so UIPrintPageRenderer prints at 1:1 scale
        // instead of shrinking a wide viewport down to tiny 8pt text and collapsing 89 pages into 49!
        let contentSize = CGSize(
            width: max(200, pageSize.width - margins.left - margins.right),
            height: max(200, pageSize.height - margins.top - margins.bottom)
        )
        let web = WKWebView(frame: CGRect(origin: .zero, size: contentSize),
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
            if self.normalizeOfficeDOM {
                await self.applyOfficeDOMCleanup(to: webView)
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
            self.renderPDF(webView)
        }
    }

    private func applyOfficeDOMCleanup(to webView: WKWebView) async {
        let js = """
        (function() {
            try {
                var style = document.createElement('style');
                style.textContent = [
                    'html, body { max-width: 100% !important; box-sizing: border-box !important; -webkit-text-size-adjust: 100% !important; overflow-x: hidden !important; }',
                    'a[href^="#"], a[name] { color: inherit !important; text-decoration: none !important; }',
                    'table { max-width: 100% !important; border-collapse: collapse !important; }',
                    'td, th { word-break: break-word !important; }',
                    'tr, img, figure { break-inside: avoid !important; page-break-inside: avoid !important; }',
                    'h1, h2, h3 { break-after: avoid !important; page-break-after: avoid !important; }',
                    'img { max-width: 100% !important; height: auto !important; }',
                    'br[clear="all"] { display: block !important; page-break-before: always !important; break-before: page !important; }'
                ].join('\\n');
                (document.head || document.documentElement).appendChild(style);

                // Neutralize runaway position:absolute floating VML/QuickLook diagrams that fly onto wrong pages
                // and overlap body text, keeping them cleanly in document flow.
                var all = document.querySelectorAll('*');
                for (var i = 0; i < all.length; i++) {
                    var el = all[i];
                    var cs = window.getComputedStyle(el);
                    if (cs && (cs.position === 'absolute' || cs.position === 'fixed')) {
                        var hasMedia = el.tagName === 'IMG' || el.tagName === 'SVG' || el.querySelector('img, svg, canvas');
                        var rect = el.getBoundingClientRect();
                        if (hasMedia || rect.height > 40) {
                            el.style.position = 'relative';
                            el.style.left = 'auto';
                            el.style.top = 'auto';
                            el.style.right = 'auto';
                            el.style.bottom = 'auto';
                            el.style.margin = '6px auto';
                            el.style.maxWidth = '100%';
                            el.style.breakInside = 'avoid';
                        }
                    }
                    // Prevent fixed huge pixel widths on wrapper divs from shrinking the whole document
                    if (el.tagName === 'DIV' || el.tagName === 'SECTION') {
                        var w = parseFloat(cs.width || '0');
                        if (w > window.innerWidth + 16) {
                            el.style.width = 'auto';
                            el.style.maxWidth = '100%';
                        }
                    }
                }
            } catch (e) {}
            return true;
        })();
        """
        _ = try? await webView.evaluateJavaScript(js)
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
        let printable = pageRect.inset(by: margins)
        let renderer = UIPrintPageRenderer()
        let formatter = web.viewPrintFormatter()
        formatter.perPageContentInsets = .zero
        renderer.addPrintFormatter(formatter, startingAtPageAt: 0)
        renderer.setValue(NSValue(cgRect: pageRect), forKey: "paperRect")
        renderer.setValue(NSValue(cgRect: printable), forKey: "printableRect")
        let pages = min(renderer.numberOfPages, 500)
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
