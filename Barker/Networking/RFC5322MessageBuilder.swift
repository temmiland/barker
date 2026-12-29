import Foundation

/// Builds a minimal but correct raw RFC 5322 message for the signed send path
/// (`JMAPClient.importSigned`, JMAP `Email/import`) - the normal, unsigned path
/// (`JMAPClient.saveDraft`) still leaves MIME serialization entirely to the server
/// (`Email/set create`), since there it only accepts structured properties instead of
/// raw bytes.
enum RFC5322MessageBuilder {
    /// `bodyPart` is an already finished MIME body part including its own MIME-Version and
    /// Content-Type headers (`SMIME_write_PKCS7` writes both itself, see
    /// SMIMEOutgoingSigner.signedBodyPart) - here only the remaining envelope headers
    /// (From/To/Subject/...) are prepended, without duplicating the ones `bodyPart` has
    /// already set.
    static func build(
        from: EmailAddress,
        to: [EmailAddress],
        cc: [EmailAddress],
        subject: String,
        messageId: String,
        date: Date,
        inReplyTo: [String]?,
        references: [String]?,
        bodyPart: Data
    ) -> Data {
        // Every value below can come from someone else's mail - a reply's subject and
        // message ids, a sender's display name - so none of them may carry a line break
        // into the header block, where it would start a header of the sender's choosing.
        var headers = ""
        headers += "From: \(encodeAddress(from))\r\n"
        headers += folded("To", to.map(encodeAddress), separator: ",")
        if !cc.isEmpty { headers += folded("Cc", cc.map(encodeAddress), separator: ",") }
        headers += "Subject: \(encodedHeaderValue(headerSafe(subject)))\r\n"
        headers += "Date: \(rfc5322Date(date))\r\n"
        headers += "Message-Id: \(headerSafe(messageId))\r\n"
        if let inReplyTo = messageIdList(inReplyTo) {
            headers += folded("In-Reply-To", inReplyTo)
        }
        if let references = messageIdList(references) {
            headers += folded("References", references)
        }

        var message = Data(headers.utf8)
        message.append(bodyPart)
        return message
    }

    /// A header of several items, continued on a new line before it gets too long: beyond 998
    /// characters (RFC 5322 §2.1.1) mail servers reject or break up a line, and with it the
    /// message. Many recipients or a long thread's references get there.
    private static func folded(_ name: String, _ items: [String], separator: String = "") -> String {
        var header = "\(name):"
        var lineLength = header.utf8.count
        for (index, item) in items.enumerated() {
            let text = index < items.count - 1 ? item + separator : item
            if index > 0, lineLength + 1 + text.utf8.count > 78 {
                header += "\r\n"
                lineLength = 0
            }
            header += " " + text
            lineLength += 1 + text.utf8.count
        }
        return header + "\r\n"
    }

    /// A file to embed in `bodyEntity(text:attachments:)`.
    struct Attachment {
        var name: String
        var type: String
        var data: Data
    }

    /// The MIME entity that gets signed: a bare text/plain part, or - with attachments -
    /// a multipart/mixed whose first part is that text (RFC 2046 §5.1.3). Everything
    /// is base64 encoded: considerably less custom code than a quoted-printable encoder,
    /// and just as MIME-compliant. Lines end in CRLF throughout, which is also the
    /// canonical form S/MIME signs, so the signature can't break in transit.
    static func bodyEntity(text: String, attachments: [Attachment]) -> Data {
        // Base64 hides line breaks from the CRLF conversion in transit, so they have to be
        // CRLF before encoding (RFC 2045 §6.8).
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        let textPart = Data((
            "Content-Type: text/plain; charset=utf-8\r\n"
                + "Content-Transfer-Encoding: base64\r\n\r\n"
                + base64Lines(Data(text.utf8))
        ).utf8)
        guard !attachments.isEmpty else { return textPart }

        let boundary = "barker-\(UUID().uuidString)"
        var entity = Data("Content-Type: multipart/mixed; boundary=\"\(boundary)\"\r\n\r\n".utf8)
        entity.append(Data("--\(boundary)\r\n".utf8))
        entity.append(textPart)
        for attachment in attachments {
            let name = headerSafe(attachment.name)
            var headers = "--\(boundary)\r\n"
            headers += "Content-Type: \(attachmentType(attachment.type)); name=\"\(encodedParameterValue(name))\"\r\n"
            headers += "Content-Disposition: attachment; \(filenameParameter(name))\r\n"
            headers += "Content-Transfer-Encoding: base64\r\n\r\n"
            entity.append(Data(headers.utf8))
            entity.append(Data(base64Lines(attachment.data).utf8))
        }
        entity.append(Data("--\(boundary)--\r\n".utf8))
        return entity
    }

    /// Mails (.eml) and other composite types must not be base64 encoded (RFC 2046 §5.2.1),
    /// recipients would show garbage or nothing. As plain files they arrive intact.
    private static func attachmentType(_ type: String) -> String {
        let type = headerSafe(type)
        let isComposite = ["message/", "multipart/"].contains(where: type.lowercased().hasPrefix)
        return isComposite ? "application/octet-stream" : type
    }

    private static func base64Lines(_ data: Data) -> String {
        let encoded = data.base64EncodedString(
            options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed]
        )
        return encoded.isEmpty ? "" : encoded + "\r\n"
    }

    /// A file name or media type goes into a header line - a line break in it would
    /// end that header and start one of the sender's choosing.
    private static func headerSafe(_ value: String) -> String {
        String(value.map { $0.isNewline || $0 == "\0" ? " " : $0 })
    }

    /// `filename` of Content-Disposition: a plain quoted string where that's enough,
    /// otherwise the RFC 2231 form, which is what that parameter is specified to use
    /// for non-ASCII names.
    private static func filenameParameter(_ name: String) -> String {
        if name.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 0x20 && $0 != "\"" && $0 != "\\" }) {
            return "filename=\"\(name)\""
        }
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$&+-.^_`|~"
        )
        return "filename*=UTF-8''\(name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name)"
    }

    /// `name` of Content-Type is older than RFC 2231 and read by some clients as the
    /// only name - those expect RFC 2047 encoded words inside the quotes instead.
    private static func encodedParameterValue(_ name: String) -> String {
        let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        guard !name.utf8.allSatisfy({ $0 < 0x80 }) else { return escaped }
        return encodedHeaderValue(name).replacingOccurrences(of: "\r\n", with: "")
    }

    private static func rfc5322Date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: date)
    }

    /// JMAP hands out message ids without their angle brackets (RFC 8621 §4.1.2.3), but
    /// In-Reply-To and References need them (RFC 5322 §3.6.4) - without, recipients'
    /// clients can't thread the reply. Anything that isn't a plausible id is dropped
    /// rather than written into the header.
    private static func messageIdList(_ ids: [String]?) -> [String]? {
        let bracketed = (ids ?? []).compactMap { raw -> String? in
            let id = headerSafe(raw)
                .trimmingCharacters(in: CharacterSet(charactersIn: "<> ").union(.whitespaces))
            guard !id.isEmpty, !id.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" }) else { return nil }
            return "<\(id)>"
        }
        return bracketed.isEmpty ? nil : bracketed
    }

    private static func encodeAddress(_ address: EmailAddress) -> String {
        guard let rawEmail = address.email else { return "" }
        // An address has no business containing whitespace or angle brackets; stripping
        // them keeps it from closing the `<…>` early and smuggling in a second address.
        let email = String(rawEmail.filter { !$0.isWhitespace && !$0.isNewline && $0 != "<" && $0 != ">" && $0 != "\0" })
        guard let name = address.name.map(headerSafe)?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            return email
        }
        return "\(displayName(name)) <\(email)>"
    }

    /// RFC 5322 specials that may not appear unquoted in a display name - a comma in
    /// "Doe, John" would otherwise split one recipient into two.
    private static let specials = CharacterSet(charactersIn: "()<>[]:;@\\,.\"")

    private static func displayName(_ name: String) -> String {
        guard name.utf8.allSatisfy({ $0 < 0x80 }) else { return encodedHeaderValue(name) }
        guard name.unicodeScalars.contains(where: specials.contains) else { return name }
        let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// RFC 2047 "B" encoding for header values with non-ASCII characters (e.g. umlauts in
    /// names/subject), or too long for one line - in chunks of up to 45 bytes, so that every
    /// encoded word stays under the 75-character limit (RFC 2047 §2), and never splitting a
    /// character, since each word is decoded on its own (§5). Multiple words are joined with
    /// folded whitespace, which RFC 2047 decoders ignore when reassembling.
    private static func encodedHeaderValue(_ value: String) -> String {
        if value.utf8.count <= 900, value.utf8.allSatisfy({ $0 < 0x80 }) { return value }
        var chunks = [Data()]
        for scalar in value.unicodeScalars {
            let bytes = Data(String(scalar).utf8)
            if chunks[chunks.count - 1].count + bytes.count > 45 { chunks.append(Data()) }
            chunks[chunks.count - 1].append(bytes)
        }
        return chunks.map { "=?UTF-8?B?\($0.base64EncodedString())?=" }.joined(separator: "\r\n ")
    }
}
