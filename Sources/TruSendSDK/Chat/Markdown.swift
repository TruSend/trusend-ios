#if canImport(UIKit)
import UIKit

/// Reply Markdown into `NSAttributedString`. Inline markup is parsed by the system (`AttributedString(markdown:)`),
/// blocks (headings, lists, quotes, code) line by line: system block parsing loses line breaks.
enum Markdown {
    /// Line step relative to font size: 22 at text size 16, as in system messages. The widget's `leading-relaxed`
    /// (1.625) makes the bubble too loose on a phone.
    static let leading: CGFloat = 1.375

    /// Text without markup as one line: quote, pinned message, VoiceOver caption.
    static func plain(_ text: String) -> String {
        render(text, font: .systemFont(ofSize: 12), color: DS.ink, link: DS.ink).string
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func render(_ text: String, font: UIFont, color: UIColor, link: UIColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var inCode = false
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for (index, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                inCode.toggle()
                continue
            }
            var piece: NSMutableAttributedString
            if inCode {
                piece = NSMutableAttributedString(string: raw, attributes: [.font: mono(font), .foregroundColor: color])
            } else if let heading = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                piece = inline(String(line[heading.upperBound...]), bold(font), color, link)
            } else if let bullet = line.range(of: #"^[-*•]\s+"#, options: .regularExpression) {
                piece = listItem("•", String(line[bullet.upperBound...]), font, color, link)
            } else if let number = line.range(of: #"^\d{1,3}[.)]\s+"#, options: .regularExpression) {
                let marker = line[number].trimmingCharacters(in: .whitespaces)
                piece = listItem(marker, String(line[number.upperBound...]), font, color, link)
            } else if line.hasPrefix(">") {
                piece = inline(String(line.dropFirst()).trimmingCharacters(in: .whitespaces), font, color.withAlphaComponent(0.7), link)
            } else {
                piece = inline(raw, font, color, link)
            }
            out.append(piece)
            if index < lines.count - 1 { out.append(NSAttributedString(string: "\n", attributes: [.font: font])) }
        }
        // List items have their own paragraph style: the spacing is added to it.
        let leading = max(0, font.pointSize * Self.leading - font.lineHeight)
        out.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: out.length)) { value, range, _ in
            let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            style.lineSpacing = leading
            out.addAttribute(.paragraphStyle, value: style, range: range)
        }
        // Empty lines at the edges are left over from code fences and trailing line breaks.
        let string = out.string as NSString
        var (first, end) = (0, string.length)
        while end > 0, string.character(at: end - 1) == 10 { end -= 1 }
        while first < end, string.character(at: first) == 10 { first += 1 }
        return out.attributedSubstring(from: NSRange(location: first, length: end - first))
    }

    private static func listItem(_ marker: String, _ text: String, _ font: UIFont, _ color: UIColor, _ link: UIColor) -> NSMutableAttributedString {
        let item = NSMutableAttributedString(string: "\(marker)\t", attributes: [.font: font, .foregroundColor: color])
        item.append(inline(text, font, color, link))
        let style = NSMutableParagraphStyle()
        let indent = ceil(font.pointSize * 1.4)
        style.tabStops = [NSTextTab(textAlignment: .natural, location: indent)]
        style.headIndent = indent
        item.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: item.length))
        return item
    }

    private static func inline(_ text: String, _ font: UIFont, _ color: UIColor, _ link: UIColor) -> NSMutableAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let parsed = try? AttributedString(markdown: text, options: options) else {
            return NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        }
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                attributes[.font] = mono(font)
            } else {
                var traits: UIFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                if !traits.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
                    attributes[.font] = UIFont(descriptor: descriptor, size: 0)
                }
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let url = run.link, ["http", "https", "mailto", "tel"].contains(url.scheme?.lowercased() ?? "") {
                attributes[.link] = url
                attributes[.foregroundColor] = link
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        linkBareURLs(in: out, link)
        // A direction control reverses how an address reads even from outside the link: a line with a link keeps
        // none. Lines without links keep theirs, right-to-left text may need them.
        var linked = false
        out.enumerateAttribute(.link, in: NSRange(location: 0, length: out.length)) { value, _, stop in
            guard value != nil else { return }
            linked = true
            stop.pointee = true
        }
        if linked {
            let string = out.string as NSString
            for index in stride(from: string.length - 1, through: 0, by: -1) {
                if Unicode.Scalar(string.character(at: index)).map(LinkLabel.turnsText) == true {
                    out.deleteCharacters(in: NSRange(location: index, length: 1))
                }
            }
        }
        exposeTargets(in: out)
        return out
    }

    /// A link whose text names another site gets the real one after it (`LinkLabel`). Links that touch are read as
    /// one text, the way they look: two halves of a name may lead to two addresses. Bold inside a link splits it too.
    private static func exposeTargets(in text: NSMutableAttributedString) {
        var groups: [(range: NSRange, urls: [URL])] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let url = value as? URL else { return }
            if let last = groups.last, NSMaxRange(last.range) == range.location {
                groups[groups.count - 1] = (NSUnionRange(last.range, range), last.urls + [url])
            } else {
                groups.append((range, [url]))
            }
        }
        // The word the last link stood in, read once for all the links in it: it may be as long as the message.
        var word = NSRange(location: text.length, length: 0)
        var named = LinkLabel.Named("")
        for group in groups.reversed() {
            // Checked alone, then with the plain text that touches it: a name may be finished outside the link.
            var place = NSMaxRange(group.range)
            var note = LinkLabel.disguise(LinkLabel.Named(text.mutableString.substring(with: group.range)), group.urls)
            if note == nil {
                if group.range.location < word.location {
                    word = LinkLabel.reach(of: group.range, in: text.mutableString)
                    named = LinkLabel.Named(text.mutableString.substring(with: word))
                }
                place = NSMaxRange(word)
                note = LinkLabel.disguise(named, group.urls)
            }
            guard let note else { continue }
            let attributes = text.attributes(at: NSMaxRange(group.range) - 1, effectiveRange: nil)
            text.insert(NSAttributedString(string: note, attributes: attributes), at: place)
            // The next address of this word stands before this one, by its own link.
            if NSLocationInRange(place, word) { word.length = place - word.location }
        }
    }

    /// A bare address is a link too: the bot and agents write them as is.
    private static func linkBareURLs(in text: NSMutableAttributedString, _ link: UIColor) {
        for match in LinkLabel.addresses(in: text.mutableString) {
            guard let url = match.url, text.attribute(.link, at: match.range.location, effectiveRange: nil) == nil else { continue }
            text.addAttributes(
                [.link: url, .foregroundColor: link, .underlineStyle: NSUnderlineStyle.single.rawValue], range: match.range)
        }
    }

    private static func bold(_ font: UIFont) -> UIFont {
        font.fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: 0) } ?? font
    }

    private static func mono(_ font: UIFont) -> UIFont {
        .monospacedSystemFont(ofSize: font.pointSize * 0.92, weight: .regular)
    }
}
#endif
