import Foundation

extension Email {
    /// The whole body as plain text, for quoting it in a reply or a forwarded mail.
    ///
    /// `bestText` alone isn't enough: for a mail without a text version the server lists
    /// the HTML part in `textBody` (RFC 8621 §4.1.4), which `bestText` skips. What was left
    /// was the preview of at most 256 characters, or just a mailing list's plain footer.
    var quotableText: String {
        for parts in [textBody, htmlBody] {
            let text = Self.plainText(of: parts ?? [], in: self)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        }
        return preview ?? ""
    }

    /// Everything a forwarded mail has to carry along besides its text. Forwarding sends
    /// plain text, so embedded images are lost unless they go as attachments - including
    /// those the server lists only among the body parts (RFC 8621 §4.1.4).
    var forwardedParts: [EmailBodyPart] {
        var seen = Set<String>()
        let media = ((textBody ?? []) + (htmlBody ?? [])).filter { !$0.isPlainText && !$0.isHTML }
        return ((attachments ?? []) + media).filter { part in
            guard !part.isSMIMESignaturePart, let blobId = part.blobId else { return false }
            return seen.insert("\(blobId)|\(part.partId ?? "")").inserted
        }
    }

    private static func plainText(of parts: [EmailBodyPart], in email: Email) -> String {
        parts.compactMap { part -> String? in
            if part.isHTML {
                guard let partId = part.partId, let html = email.bodyValues?[partId]?.value else { return nil }
                return HTMLPlainText.convert(html)
            }
            var single = email
            single.textBody = [part]
            return single.bestText
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }
}

/// Reduces a mail's HTML to readable plain text: paragraphs, lists, quotes and link targets
/// survive, everything else goes.
///
/// Written by hand instead of using `NSAttributedString`'s HTML import, which runs WebKit
/// and may load remote content - the tracking `RemoteContentPolicy` exists to prevent.
enum HTMLPlainText {
    static func convert(_ html: String) -> String {
        var converter = Converter(source: Array(html.unicodeScalars))
        return converter.run()
    }

    /// Elements whose content is never shown.
    private static let hidden: Set<String> = ["style", "script", "head", "title", "template"]
    private static let blocks: Set<String> = [
        "address", "article", "aside", "center", "dd", "div", "dl", "dt", "fieldset", "figure",
        "footer", "form", "header", "hr", "li", "main", "nav", "section", "table", "tr",
    ]
    /// Blocks set apart by an empty line.
    private static let paragraphs: Set<String> = [
        "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "ol", "p", "pre", "ul",
    ]

    private struct Converter {
        private static let bullet = "- "

        let source: [Unicode.Scalar]
        var position = 0
        var lines: [(depth: Int, text: String)] = []
        var line = ""
        var pendingSpace = false
        var quoteDepth = 0
        var preDepth = 0
        /// The open link and the text written since, to leave out a target the text repeats.
        var link: (target: String, text: String)?
        /// Elements known to have no end tag further on, so a broken mail isn't searched
        /// to its end again for every one of them.
        var unclosed: Set<String> = []
        /// Tags without an end. Each took a search through the rest of the mail, so after a
        /// few of them every further `<` is taken for text.
        var endlessTags = 0

        init(source: [Unicode.Scalar]) { self.source = source }

        mutating func run() -> String {
            while position < source.count {
                let scalar = source[position]
                if scalar == "<", readMarkup() { continue }
                if scalar == "&", let (text, end) = readEntity(in: source, at: position) {
                    write(text)
                    position = end
                    continue
                }
                position += 1
                if preDepth > 0 {
                    if scalar == "\n" { breakLine() } else if scalar != "\r" { write(String(scalar)) }
                } else if Self.isSpace(scalar) {
                    pendingSpace = true
                } else {
                    write(String(scalar))
                }
            }
            endLink()
            endBlock()
            return assembled()
        }

        // MARK: Output

        private mutating func write(_ text: String) {
            guard !text.isEmpty else { return }
            if pendingSpace, !line.isEmpty, line.last != " " {
                line += " "
                link?.text += " "
            }
            pendingSpace = false
            line += text
            link?.text += text
        }

        private mutating func breakLine() {
            lines.append((quoteDepth, line))
            line = ""
            pendingSpace = false
        }

        private mutating func endBlock() {
            // A paragraph right inside a list item stays on the line of its bullet.
            if !line.isEmpty, line != Self.bullet { breakLine() }
            pendingSpace = false
        }

        private mutating func endParagraph() {
            endBlock()
            guard line.isEmpty, let last = lines.last else { return }
            if !last.text.isEmpty || last.depth > quoteDepth { lines.append((quoteDepth, "")) }
        }

        private mutating func endLink() {
            guard let current = link else { return }
            link = nil
            let text = current.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, Self.bareAddress(text) != Self.bareAddress(current.target) else { return }
            pendingSpace = true
            write("<\(current.target)>")
        }

        /// A web address the way people write it, to tell `example.com` as the text of a
        /// link to `https://www.example.com/` from a text that hides its target.
        private static func bareAddress(_ text: String) -> String {
            var result = text.lowercased()
            for prefix in ["https://", "http://", "www."] where result.hasPrefix(prefix) {
                result.removeFirst(prefix.count)
            }
            if result.hasSuffix("/") { result.removeLast() }
            return result
        }

        private func assembled() -> String {
            var result: [String] = []
            for (depth, text) in lines {
                let trimmed = text.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
                let markers = String(repeating: ">", count: min(depth, 20))
                let rendered = depth == 0 ? trimmed : (trimmed.isEmpty ? markers : "\(markers) \(trimmed)")
                if trimmed.isEmpty, let last = result.last, last.allSatisfy({ $0 == ">" }) {
                    // One empty line is enough, and behind a quote it belongs to neither.
                    if rendered.count < last.count { result[result.count - 1] = rendered }
                    continue
                }
                if trimmed.isEmpty, result.isEmpty { continue }
                result.append(rendered)
            }
            while let last = result.last, last.allSatisfy({ $0 == ">" }) { result.removeLast() }
            return result.joined(separator: "\n")
        }

        // MARK: Markup

        /// Consumes a tag or comment. False if the `<` turns out to be ordinary text.
        private mutating func readMarkup() -> Bool {
            if matches("<!--", at: position) {
                position = find("-->", from: position + 4).map { $0 + 3 } ?? source.count
                return true
            }
            var index = position + 1
            guard index < source.count, endlessTags < 20 else { return false }
            let isEnd = source[index] == "/"
            if isEnd { index += 1 }
            guard index < source.count,
                  Self.isLetter(source[index]) || source[index] == "!" || source[index] == "?" else { return false }
            var name = ""
            while index < source.count, !Self.isSpace(source[index]), source[index] != ">", source[index] != "/" {
                name.unicodeScalars.append(source[index])
                index += 1
            }
            name = name.lowercased()
            let attributesStart = index
            var quote: Unicode.Scalar?
            while index < source.count {
                let scalar = source[index]
                if let open = quote {
                    if scalar == open { quote = nil }
                } else if scalar == ">" {
                    break
                } else if (scalar == "\"" || scalar == "'") && Self.followsEquals(source, index, from: attributesStart) {
                    quote = scalar
                }
                index += 1
            }
            guard index < source.count else {
                endlessTags += 1
                return false
            }
            let attributes = source[attributesStart..<index]
            position = index + 1
            if isEnd { close(name) } else { open(name, attributes: attributes) }
            return true
        }

        private mutating func open(_ name: String, attributes: ArraySlice<Unicode.Scalar>) {
            if HTMLPlainText.hidden.contains(name) {
                guard !unclosed.contains(name) else { return }
                if let end = find("</\(name)", from: position) { position = end } else { unclosed.insert(name) }
                return
            }
            switch name {
            case "br":
                breakLine()
            case "a":
                endLink()
                if let target = Self.attribute("href", in: attributes),
                   target.lowercased().hasPrefix("http://") || target.lowercased().hasPrefix("https://") {
                    link = (target, "")
                }
            case "img":
                if let alt = Self.attribute("alt", in: attributes) {
                    write(alt.split(whereSeparator: \.isWhitespace).joined(separator: " "))
                }
            case "td", "th":
                pendingSpace = true
            case _ where HTMLPlainText.paragraphs.contains(name):
                endParagraph()
                if name == "blockquote" { quoteDepth += 1 }
                if name == "pre" { preDepth += 1 }
            case _ where HTMLPlainText.blocks.contains(name):
                endBlock()
                if name == "li", line.isEmpty { write(Self.bullet) }
            default:
                break
            }
        }

        private mutating func close(_ name: String) {
            if name == "a" {
                endLink()
            } else if HTMLPlainText.paragraphs.contains(name) {
                endBlock()
                if name == "blockquote" { quoteDepth = max(0, quoteDepth - 1) }
                if name == "pre" { preDepth = max(0, preDepth - 1) }
                endParagraph()
            } else if HTMLPlainText.blocks.contains(name) {
                endBlock()
            }
        }

        // MARK: Reading

        /// Whether the quote at `index` opens an attribute value. A stray quote elsewhere
        /// in a tag must not hide the tag's end.
        private static func followsEquals(_ source: [Unicode.Scalar], _ index: Int, from start: Int) -> Bool {
            var previous = index - 1
            while previous >= start, isSpace(source[previous]) { previous -= 1 }
            return previous >= start && source[previous] == "="
        }

        private static func attribute(_ wanted: String, in attributes: ArraySlice<Unicode.Scalar>) -> String? {
            var index = attributes.startIndex
            let end = attributes.endIndex
            while index < end {
                while index < end, isSpace(attributes[index]) || attributes[index] == "/" { index += 1 }
                var name = ""
                while index < end, !isSpace(attributes[index]), attributes[index] != "=" {
                    name.unicodeScalars.append(attributes[index])
                    index += 1
                }
                while index < end, isSpace(attributes[index]) { index += 1 }
                guard index < end, attributes[index] == "=" else {
                    continue
                }
                index += 1
                while index < end, isSpace(attributes[index]) { index += 1 }
                var value: [Unicode.Scalar] = []
                if index < end, attributes[index] == "\"" || attributes[index] == "'" {
                    let quote = attributes[index]
                    index += 1
                    while index < end, attributes[index] != quote {
                        value.append(attributes[index])
                        index += 1
                    }
                    index += 1
                } else {
                    while index < end, !isSpace(attributes[index]) {
                        value.append(attributes[index])
                        index += 1
                    }
                }
                if name.lowercased() == wanted {
                    return decodeEntities(value).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return nil
        }

        private static func decodeEntities(_ scalars: [Unicode.Scalar]) -> String {
            var result = ""
            var index = 0
            while index < scalars.count {
                if scalars[index] == "&", let (text, end) = HTMLPlainText.readEntity(in: scalars, at: index) {
                    result += text
                    index = end
                } else {
                    result.unicodeScalars.append(scalars[index])
                    index += 1
                }
            }
            return result
        }

        private func matches(_ text: String, at start: Int) -> Bool {
            var index = start
            for scalar in text.unicodeScalars {
                guard index < source.count, Self.lowercased(source[index]) == scalar else { return false }
                index += 1
            }
            return true
        }

        private func find(_ text: String, from start: Int) -> Int? {
            guard let first = text.unicodeScalars.first, start < source.count else { return nil }
            return (start..<source.count).first { source[$0] == first && matches(text, at: $0) }
        }

        private static func lowercased(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
            (65...90).contains(scalar.value) ? Unicode.Scalar(UInt8(scalar.value + 32)) : scalar
        }

        private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
            (97...122).contains(lowercased(scalar).value)
        }

        private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
            scalar == " " || (9...13).contains(scalar.value)
        }
    }

    // MARK: - Entities

    /// The text of the entity at `start` and the index behind it, nil if it is none.
    fileprivate static func readEntity(in source: [Unicode.Scalar], at start: Int) -> (String, Int)? {
        var name = ""
        var index = start + 1
        while index < source.count, name.utf8.count < 10, source[index] != ";" {
            let scalar = source[index]
            guard scalar.isASCII, scalar.properties.isAlphabetic || scalar == "#" || (48...57).contains(scalar.value)
            else { return nil }
            name.unicodeScalars.append(scalar)
            index += 1
        }
        guard index < source.count, source[index] == ";", let text = text(ofEntity: name) else { return nil }
        return (text, index + 1)
    }

    private static func text(ofEntity name: String) -> String? {
        let code: UInt32?
        if name.lowercased().hasPrefix("#x") {
            code = UInt32(name.dropFirst(2), radix: 16)
        } else if name.hasPrefix("#") {
            code = UInt32(name.dropFirst())
        } else {
            code = entities[name]
        }
        guard let code else { return nil }
        switch code {
        case 0xA0, 0x09, 0x0A, 0x0D: return " "
        // Invisible filler that newsletters pad their preview text with.
        case 0xAD, 0x34F, 0x200B, 0x200C, 0x200E, 0x200F, 0xFEFF: return ""
        case 0..<0x20: return nil
        default: return Unicode.Scalar(code).map { String($0) }
        }
    }

    private static let entities: [String: UInt32] = {
        // U+00A0 to U+00FF, in order.
        let latin1 = """
        nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr deg plusmn \
        sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest Agrave \
        Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml \
        ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN \
        szlig agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute \
        icirc iuml eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml \
        yacute thorn yuml
        """
        var result: [String: UInt32] = [
            "amp": 0x26, "lt": 0x3C, "gt": 0x3E, "quot": 0x22, "apos": 0x27,
            "OElig": 0x152, "oelig": 0x153, "Scaron": 0x160, "scaron": 0x161,
            "ensp": 0x2002, "emsp": 0x2003, "thinsp": 0x2009, "zwnj": 0x200C, "zwj": 0x200D,
            "lrm": 0x200E, "rlm": 0x200F, "ndash": 0x2013, "mdash": 0x2014, "lsquo": 0x2018,
            "rsquo": 0x2019, "sbquo": 0x201A, "ldquo": 0x201C, "rdquo": 0x201D, "bdquo": 0x201E,
            "bull": 0x2022, "hellip": 0x2026, "lsaquo": 0x2039, "rsaquo": 0x203A, "euro": 0x20AC,
            "trade": 0x2122, "larr": 0x2190, "rarr": 0x2192, "minus": 0x2212,
        ]
        for (offset, name) in latin1.split(separator: " ").enumerated() {
            result[String(name)] = 0xA0 + UInt32(offset)
        }
        return result
    }()
}
