import UIKit
import AVFoundation
import NaturalLanguage

struct BoxRun: Codable, Hashable {
    var start: Int
    var count: Int
    var face: String
    var ratio: Double
    var color: String
    var bold: Bool
    var italic: Bool
    var underline: Bool
    var alignment: Int
    var indent: Double
    var highlight: String?
    var link: String?

    init(_ attrs: [NSAttributedString.Key:Any], range: NSRange, base: CGFloat) {
        let font = attrs[.font] as? UIFont ?? UIFont.systemFont(ofSize: base)
        let style = attrs[.paragraphStyle] as? NSParagraphStyle
        start = range.location
        count = range.length
        face = font.fontName
        ratio = font.pointSize / max(0.01,base)
        color = (attrs[.foregroundColor] as? UIColor ?? UIColor.black).hexString
        bold = font.fontDescriptor.symbolicTraits.contains(.traitBold)
        italic = font.fontDescriptor.symbolicTraits.contains(.traitItalic)
        underline = (attrs[.underlineStyle] as? Int ?? 0) != 0
        alignment = (style?.alignment ?? .natural).rawValue
        indent = (style?.headIndent ?? 0)/max(0.01,base)
        highlight = (attrs[.backgroundColor] as? UIColor)?.hexString
        link = (attrs[.link] as? URL)?.absoluteString ?? (attrs[.link] as? String)
    }

    func attributes(_ base: CGFloat) -> [NSAttributedString.Key:Any] {
        let size = max(0.1,ratio*base)
        let font = UIFont(name:face,size:size) ?? StrokeRenderer.annotationFont(size:size,bold:bold,italic:italic)
        let style = NSMutableParagraphStyle()
        style.alignment = NSTextAlignment(rawValue:alignment) ?? .natural
        style.headIndent = indent*base
        style.firstLineHeadIndent = style.headIndent
        var attrs: [NSAttributedString.Key:Any] = [.font:font,.foregroundColor:UIColor(hex:color),.paragraphStyle:style]
        if underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if let highlight { attrs[.backgroundColor] = UIColor(hex:highlight) }
        if let link, let url = URL(string:link) { attrs[.link] = url }
        return attrs
    }

    static func capture(_ string: NSAttributedString, base: CGFloat) -> [BoxRun] {
        var result: [BoxRun] = []
        let detected = NSMutableAttributedString(attributedString:string)
        if !UserDefaults.standard.bool(forKey:"box.noDetect"),
           let detector = try? NSDataDetector(types:NSTextCheckingResult.CheckingType.link.rawValue | NSTextCheckingResult.CheckingType.phoneNumber.rawValue) {
            for match in detector.matches(in:string.string,range:NSRange(location:0,length:string.length)) {
                if let url = match.url ?? match.phoneNumber.flatMap({ URL(string:"tel:"+$0.filter { $0.isNumber || $0 == "+" }) }),
                   string.attribute(.link,at:match.range.location,effectiveRange:nil) == nil {
                    detected.addAttribute(.link,value:url,range:match.range)
                }
            }
        }
        detected.enumerateAttributes(in:NSRange(location:0,length:string.length)) { attrs,range,_ in
            result.append(BoxRun(attrs,range:range,base:base))
        }
        return result
    }
}

struct BoxPaper: Codable, Equatable {
    var color: String?
    var pattern: String
    var spacing: Double
    static var current: BoxPaper {
        let d = UserDefaults.standard
        return BoxPaper(color:d.string(forKey:"box.fill"), pattern:d.string(forKey:"box.pattern") ?? "空白",
                        spacing:max(8,d.object(forKey:"box.spacing") as? Double ?? 22))
    }
    func draw(_ rect: CGRect, in context: CGContext, scale: CGFloat = 1) {
        if let color, !color.isEmpty { context.setFillColor(UIColor(hex:color).cgColor); context.fill(rect) }
        guard pattern != "空白" else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to:rect)
        context.translateBy(x:rect.minX,y:rect.minY)
        let step = max(1,spacing*scale)
        context.setStrokeColor(UIColor.systemBlue.withAlphaComponent(0.22).cgColor)
        context.setLineWidth(0.5*scale)
        if pattern == "点阵" {
            context.setFillColor(UIColor.systemBlue.withAlphaComponent(0.35).cgColor)
            for y in stride(from:step,to:rect.height,by:step) {
                for x in stride(from:step,to:rect.width,by:step) {
                    context.fillEllipse(in:CGRect(x:x-scale,y:y-scale,width:2*scale,height:2*scale))
                }
            }
            return
        }
        for y in stride(from:step,to:rect.height,by:step) {
            context.move(to:CGPoint(x:0,y:y))
            context.addLine(to:CGPoint(x:rect.width,y:y))
        }
        if pattern == "方格" {
            for x in stride(from:step,to:rect.width,by:step) {
                context.move(to:CGPoint(x:x,y:0))
                context.addLine(to:CGPoint(x:x,y:rect.height))
            }
        }
        context.strokePath()
    }
}

final class BoxEditor: UITextView {
    override func draw(_ rect: CGRect) {
        if let c = UIGraphicsGetCurrentContext() { paper.draw(bounds,in:c,scale:unitScale) }
        super.draw(rect)
    }
    var paper = BoxPaper.current
    var unitScale: CGFloat = 1
    private let speaker = AVSpeechSynthesizer()
    var refresh: (() -> Void)?

    func apply(_ change: (inout [NSAttributedString.Key:Any]) -> Void, paragraph: Bool = false) {
        unmarkText()
        var range = selectedRange
        if paragraph { range = (text as NSString).paragraphRange(for:range) }
        if range.length == 0 {
            var attrs = typingAttributes
            change(&attrs)
            typingAttributes = attrs
        } else {
            let old = NSAttributedString(attributedString:textStorage)
            textStorage.beginEditing()
            old.enumerateAttributes(in:range) { attrs,r,_ in
                var next = attrs
                change(&next)
                self.textStorage.setAttributes(next,range:r)
            }
            textStorage.endEditing()
        }
        refresh?()
    }

    func fontChange(_ transform: (UIFont)->UIFont) {
        apply { attrs in attrs[.font] = transform(attrs[.font] as? UIFont ?? UIFont.systemFont(ofSize:18*unitScale)) }
    }

    func toggle(_ trait: UIFontDescriptor.SymbolicTraits) {
        let enabled = !(currentFont.fontDescriptor.symbolicTraits.contains(trait))
        fontChange { font in
            var traits = font.fontDescriptor.symbolicTraits
            if enabled { traits.insert(trait) } else { traits.remove(trait) }
            guard let d = font.fontDescriptor.withSymbolicTraits(traits) else { return font }
            return UIFont(descriptor:d,size:font.pointSize)
        }
    }

    var currentFont: UIFont {
        typingAttributes[.font] as? UIFont ?? font ?? UIFont.systemFont(ofSize:18*unitScale)
    }

    func resize(to scale: CGFloat) {
        guard abs(scale-unitScale) > 0.0001, markedTextRange == nil else { return }
        let old = NSAttributedString(attributedString:textStorage)
        let attrs = BoxRun(typingAttributes,range:selectedRange,base:unitScale)
        textStorage.beginEditing()
        for run in BoxRun.capture(old,base:unitScale) {
            textStorage.setAttributes(run.attributes(scale),range:NSRange(location:run.start,length:run.count))
        }
        textStorage.endEditing()
        unitScale = scale
        if selectedRange.length == 0 { typingAttributes = attrs.attributes(scale) }
    }

    func paragraph(_ alignment: NSTextAlignment? = nil, shift: CGFloat = 0) {
        apply({ attrs in
            let style = (attrs[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            if let alignment { style.alignment = alignment }
            style.headIndent = max(0,style.headIndent+shift*unitScale)
            style.firstLineHeadIndent = style.headIndent
            attrs[.paragraphStyle] = style
        },paragraph:true)
    }

    func speak() {
        if speaker.isSpeaking { speaker.stopSpeaking(at:.immediate); return }
        let plain = selectedRange.length > 0 ? (text as NSString).substring(with:selectedRange) : (text ?? "")
        let utterance = AVSpeechUtterance(string:plain)
        if let rate = UserDefaults.standard.object(forKey:"box.speechRate") as? Double {
            utterance.rate = Float(rate)
        }
        if let language = NLLanguageRecognizer.dominantLanguage(for:plain) {
            utterance.voice = AVSpeechSynthesisVoice(language:language.rawValue)
        }
        speaker.speak(utterance)
    }

    func tools() -> UIMenu {
        func action(_ title:String,_ fn:@escaping (BoxEditor)->Void) -> UIAction {
            UIAction(title:title) { [weak self] _ in if let self { fn(self) } }
        }
        let fonts = ["系统字体","Georgia","Helvetica Neue","Courier New","PingFang SC"].map { face in
            action(face) { editor in editor.fontChange { font in
                let base = face == "系统字体" ? UIFont.systemFont(ofSize:font.pointSize) : UIFont(name:face,size:font.pointSize) ?? UIFont(descriptor:UIFontDescriptor(fontAttributes:[.family:face]),size:font.pointSize)
                return base
            }}
        }
        let styles = (1...3).map { i -> UIMenu in
            let key = "box.font.\(i)"
            return UIMenu(title:"样式 \(i)",children:[
                action("应用") { editor in
                    guard let data = UserDefaults.standard.data(forKey:key), let run = try? JSONDecoder().decode(BoxRun.self,from:data) else { return }
                    editor.apply { $0 = run.attributes(editor.unitScale) }
                },
                action("保存当前样式") { editor in
                    var run = BoxRun(editor.typingAttributes,range:NSRange(location:0,length:0),base:editor.unitScale)
                    run.link = nil
                    UserDefaults.standard.set(try? JSONEncoder().encode(run),forKey:key)
                },
                action("删除样式") { _ in UserDefaults.standard.removeObject(forKey:key) }
            ])
        }
        return UIMenu(children:[
            UIMenu(title:"字体",children:fonts),
            UIMenu(title:"常用样式",children:styles),
            UIMenu(title:"段落",children:[
                action("左对齐"){ $0.paragraph(.left) },action("居中"){ $0.paragraph(.center) },action("右对齐"){ $0.paragraph(.right) },
                action("增加缩进"){ $0.paragraph(shift:16) },action("减少缩进"){ $0.paragraph(shift:-16) }
            ]),
            UIMenu(title:"列表",children:["• ","1. ","☐ ","☑ ","❝ "].map { prefix in
                action(prefix) { editor in
                    let start = (editor.text as NSString).paragraphRange(for:editor.selectedRange).location
                    editor.selectedRange = NSRange(location:start,length:0)
                    editor.insertText(prefix)
                }
            }),
            action("高亮 / 取消高亮"){ editor in editor.apply { attrs in
                if attrs[.backgroundColor] != nil { attrs.removeValue(forKey:.backgroundColor) }
                else { attrs[.backgroundColor] = UIColor(hex:"#FFF099") }
            }},
            action("朗读 / 停止"){ $0.speak() }
        ])
    }
}
