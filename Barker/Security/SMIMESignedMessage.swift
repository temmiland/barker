import Foundation

/// Makes sure OpenSSL checks the same text the mail server took the displayed body from.
///
/// Both read the raw message with a MIME parser of their own, and those disagree on
/// malformed input: OpenSSL cuts lines after 1023 bytes, takes any line that merely starts
/// with the boundary for the boundary itself, and picks one of several Content-Type fields.
/// With that, someone could wrap a genuine signed mail from another person so that OpenSSL
/// finds the original while the server delivers a text of the attacker's - shown under a
/// trusted seal. So the message is split here, strictly, and refused if there is more than
/// one way to read it. OpenSSL then gets the two parts in a wrapper that leaves no choice.
enum SMIMESignedMessage {
    /// The signed part and its signature as a new `multipart/signed` message, or nil if
    /// `raw` isn't one or is ambiguous.
    static func unambiguous(_ raw: Data) -> Data? {
        // Indices below start at 0, which those of a slice would not.
        let raw = raw.startIndex == 0 ? raw : Data(raw)
        guard let (contentType, bodyStart) = header(of: raw),
              let boundary = boundary(ofSigned: contentType),
              let parts = parts(of: raw, from: bodyStart, boundary: boundary) else { return nil }

        let wrapper = "barker-\(UUID().uuidString)"
        var message = Data("Content-Type: multipart/signed; boundary=\"\(wrapper)\"\r\n\r\n--\(wrapper)\r\n".utf8)
        message.append(raw[parts.content])
        message.append(Data("\r\n--\(wrapper)\r\n".utf8))
        message.append(raw[parts.signature])
        message.append(Data("\r\n--\(wrapper)--\r\n".utf8))
        return message
    }

    /// The value of the only Content-Type field, unfolded, and where the body starts.
    private static func header(of raw: Data) -> (contentType: String, bodyStart: Int)? {
        var contentTypes: [String] = []
        var isContentType = false
        var position = 0
        while position < raw.endIndex {
            let lineEnd = raw[position...].firstIndex(of: 0x0A) ?? raw.endIndex
            var line = raw[position..<lineEnd]
            position = min(lineEnd + 1, raw.endIndex)
            if line.last == 0x0D { line = line.dropLast() }
            if line.isEmpty {
                guard contentTypes.count == 1 else { return nil }
                return (contentTypes[0], position)
            }
            // Some parsers take a lone CR for the end of a line.
            guard !line.contains(0x0D) else { return nil }
            if line.first == 0x20 || line.first == 0x09 {
                if isContentType { contentTypes[contentTypes.count - 1] += String(decoding: line, as: UTF8.self) }
                continue
            }
            let name = String(decoding: line.prefix { $0 != 0x3A }, as: UTF8.self)
            isContentType = name.trimmingCharacters(in: .whitespaces).lowercased() == "content-type"
            if isContentType {
                contentTypes.append(String(decoding: line.dropFirst(name.utf8.count + 1), as: UTF8.self))
            }
        }
        return nil
    }

    /// The boundary of a `multipart/signed` Content-Type value (RFC 2045 §5.1).
    private static func boundary(ofSigned contentType: String) -> String? {
        var fields: [String] = [""]
        var isQuoted = false
        var isEscaped = false
        for character in contentType {
            if isEscaped {
                isEscaped = false
            } else if isQuoted, character == "\\" {
                isEscaped = true
                continue
            } else if character == "\"" {
                isQuoted.toggle()
                continue
            } else if character == ";", !isQuoted {
                fields.append("")
                continue
            } else if character == "(", !isQuoted {
                // A comment. Valid, but nobody writes them, and not every parser knows them.
                return nil
            }
            fields[fields.count - 1].append(character)
        }
        guard !isQuoted, fields[0].trimmingCharacters(in: .whitespaces).lowercased() == "multipart/signed" else {
            return nil
        }
        var boundaries: [String] = []
        for field in fields.dropFirst() {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            // The split and encoded forms of RFC 2231, `boundary*0` and `boundary*`.
            guard !name.hasPrefix("boundary*") else { return nil }
            if name == "boundary", pair.count == 2 {
                boundaries.append(pair[1].trimmingCharacters(in: .whitespaces))
            }
        }
        guard boundaries.count == 1, !boundaries[0].isEmpty else { return nil }
        return boundaries[0]
    }

    /// Exactly two parts, and the boundary nowhere but in the three lines around them.
    private static func parts(
        of raw: Data, from bodyStart: Int, boundary: String
    ) -> (content: Range<Int>, signature: Range<Int>)? {
        let delimiter = Data("--\(boundary)".utf8)
        var lines: [(range: Range<Int>, isClosing: Bool)] = []
        var position = bodyStart
        while let found = raw.range(of: delimiter, in: position..<raw.endIndex) {
            guard lines.count < 3, found.lowerBound == bodyStart || raw[found.lowerBound - 1] == 0x0A else { return nil }
            let lineEnd = raw[found.upperBound...].firstIndex(of: 0x0A) ?? raw.endIndex
            // Padding after the boundary is allowed (RFC 2046 §5.1.1).
            var rest = raw[found.upperBound..<lineEnd]
            while let last = rest.last, last == 0x0D || last == 0x20 || last == 0x09 { rest = rest.dropLast() }
            guard rest.isEmpty || rest.elementsEqual("--".utf8) else { return nil }
            lines.append((found.lowerBound..<min(lineEnd + 1, raw.endIndex), !rest.isEmpty))
            position = lines[lines.count - 1].range.upperBound
        }
        guard lines.map(\.isClosing) == [false, false, true] else { return nil }

        // The line break before a delimiter belongs to the delimiter.
        func part(_ index: Int) -> Range<Int> {
            let start = lines[index].range.upperBound
            var end = lines[index + 1].range.lowerBound
            if end > start { end -= 1 }
            if end > start, raw[end - 1] == 0x0D { end -= 1 }
            return start..<end
        }
        return (part(0), part(1))
    }
}
