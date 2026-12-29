import Foundation

// MARK: - Session (RFC 8620 §2)

struct JMAPSession: Codable {
    var apiUrl: String
    var downloadUrl: String
    var uploadUrl: String?
    var eventSourceUrl: String?
    var username: String?
    var accounts: [String: JMAPAccount]?
    var primaryAccounts: [String: String]?
    var capabilities: JMAPSessionCapabilities?
}

/// Only the session-wide limit Compose checks attachments against (#104); everything
/// else in the capability objects is ignored.
struct JMAPSessionCapabilities: Codable {
    struct Core: Codable {
        /// Largest single upload the server accepts, in octets (RFC 8620 §2).
        var maxSizeUpload: Int?
    }

    var core: Core?

    private enum CodingKeys: String, CodingKey {
        case core = "urn:ietf:params:jmap:core"
    }
}

// MARK: - Push (RFC 8620 §7)

/// Server push message on the EventSource stream (RFC 8620 §7.1).
struct JMAPStateChange: Codable {
    var changed: [String: [String: String]]
}

/// RFC 8620 §7.2 - unlike all other JMAP objects, NOT accountId-scoped, but tied
/// to the session (credentials) instead: a subscription covers all accounts reachable
/// within this session.
struct PushSubscription: Codable, Identifiable {
    var id: String
    var deviceClientId: String?
    var url: String?
    var expires: Date?
    var types: [String]?
}

struct JMAPAccount: Codable {
    var name: String?
    var isPersonal: Bool?
    /// Which capabilities this account supports (RFC 8620 §2). Mostly only the keys are
    /// of interest here - of the server-specific limit objects, `JMAPCapabilityLimits`
    /// keeps just the attachment limit Compose needs.
    var accountCapabilities: [String: JMAPCapabilityLimits]?

    /// Whether the account supports mail at all. If a server doesn't include the
    /// capabilities at all, the account is not excluded (nil = unknown, not "can't do mail").
    var supportsMail: Bool {
        accountCapabilities.map { $0.keys.contains("urn:ietf:params:jmap:mail") } ?? true
    }
}

/// The value of an `accountCapabilities` entry - see JMAPAccount.
struct JMAPCapabilityLimits: Codable {
    /// Of the mail capability (RFC 8621 §1.3.1): the most all attachments of one
    /// message may add up to, in octets. Nil for every other capability.
    var maxSizeAttachmentsPerEmail: Int?
}

// MARK: - Mailbox (RFC 8621 §2)

struct Mailbox: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var parentId: String?
    var role: String?
    var sortOrder: Int?
    var totalEmails: Int?
    var unreadEmails: Int?
    var isSubscribed: Bool?
    var myRights: MailboxRights?

    var canRename: Bool { role == nil && myRights?.mayRename != false }
    var canDelete: Bool { role == nil && myRights?.mayDelete != false }
}

extension Mailbox {
    /// Excludes the mailbox itself and every descendant, including malformed cycles.
    static func parentChoices(_ boxes: [Mailbox], excluding mailboxId: String) -> [Mailbox] {
        var excluded: Set<String> = [mailboxId]
        var previousCount = 0
        while previousCount != excluded.count {
            previousCount = excluded.count
            for box in boxes where box.parentId.map(excluded.contains) == true { excluded.insert(box.id) }
        }
        return boxes.filter { !excluded.contains($0.id) && $0.myRights?.mayCreateChild != false }
    }
}

struct MailboxRights: Codable, Hashable {
    var mayRename: Bool?
    var mayDelete: Bool?
    var mayCreateChild: Bool?
}

// MARK: - Email (RFC 8621 §4)

struct EmailAddress: Codable, Hashable {
    var name: String?
    var email: String?

    var displayName: String {
        if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            return n
        }
        return email ?? String(localized: "Unbekannt")
    }
}

enum MailSearchField: String {
    case text
    case sender = "from"
    case subject
    case attachmentName
}

struct EmailBodyValue: Codable, Hashable {
    var value: String
    var isTruncated: Bool?
}

struct EmailBodyPart: Codable, Hashable, Identifiable {
    var partId: String?
    var blobId: String?
    var size: Int?
    var name: String?
    var type: String?
    var disposition: String?
    var cid: String?
    var contentTypeHeader: String?

    private enum CodingKeys: String, CodingKey {
        case partId, blobId, size, name, type, disposition, cid
        case contentTypeHeader = "header:Content-Type:asText"
    }

    var id: String { blobId ?? partId ?? name ?? "part" }

    var isPlainText: Bool { type?.lowercased() == "text/plain" }
    var isHTML: Bool { type?.lowercased() == "text/html" }
    var isInlineMedia: Bool {
        guard let type = type?.lowercased() else { return false }
        return ["image/", "audio/", "video/"].contains(where: type.hasPrefix)
    }

    var isFormatFlowed: Bool {
        isPlainText && contentTypeParameter(named: "format")?.lowercased() == "flowed"
    }

    var deletesFlowedSpace: Bool {
        isFormatFlowed && contentTypeParameter(named: "delsp")?.lowercased() == "yes"
    }

    private func contentTypeParameter(named name: String) -> String? {
        guard let contentTypeHeader else { return nil }
        for component in contentTypeHeader.split(separator: ";").dropFirst() {
            let pair = component.split(separator: "=", maxSplits: 1)
            guard pair.count == 2,
                  pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name.lowercased()
            else { continue }
            return pair[1]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        return nil
    }

    /// Detached S/MIME signature (RFC 1847 `multipart/signed`) - not shown as a
    /// normal attachment, but triggers signature verification instead (see Security/).
    var isSMIMESignaturePart: Bool {
        guard let type = type?.lowercased() else { return false }
        return type == "application/pkcs7-signature" || type == "application/x-pkcs7-signature"
    }
}

struct Email: Codable, Identifiable, Hashable {
    var id: String
    var blobId: String?
    var threadId: String?
    var mailboxIds: [String: Bool]?
    var keywords: [String: Bool]?
    var hasAttachment: Bool?
    var from: [EmailAddress]?
    var to: [EmailAddress]?
    var cc: [EmailAddress]?
    var bcc: [EmailAddress]?
    var replyTo: [EmailAddress]?
    var subject: String?
    var receivedAt: Date?
    var preview: String?
    var messageId: [String]?
    var inReplyTo: [String]?
    var references: [String]?
    var bodyValues: [String: EmailBodyValue]?
    var textBody: [EmailBodyPart]?
    var htmlBody: [EmailBodyPart]?
    var attachments: [EmailBodyPart]?
}

extension Email {
    /// Every part that isn't text. Images, audio and video sent inline between the text -
    /// iPhone photos, for example - are listed by the server in `textBody` and `htmlBody`
    /// only, not in `attachments` (RFC 8621 §4.1.4).
    var attachedParts: [EmailBodyPart] {
        var parts = attachments ?? []
        for part in (htmlBody ?? []) + (textBody ?? [])
        where part.isInlineMedia && !parts.contains(where: { $0.id == part.id }) {
            parts.append(part)
        }
        return parts
    }

    /// The attachments a user would call attachments: without the detached S/MIME
    /// signature (verified rather than shown) and without inline images the body
    /// already renders via their `cid:` reference. Shared by the attachment list in
    /// the detail view and the export of a whole selection (#84), so the two can't
    /// disagree about what counts.
    var visibleAttachments: [EmailBodyPart] {
        let parts = attachedParts
        // An inline part with a `cid` nothing refers to would otherwise be shown nowhere.
        let shownInBody = parts.contains { $0.disposition == "inline" && $0.cid != nil } ? referencedContentIds : []
        return parts.filter { part in
            if part.isSMIMESignaturePart { return false }
            guard part.disposition == "inline", let cid = part.cid else { return true }
            return !shownInBody.contains(cid.trimmingCharacters(in: CharacterSet(charactersIn: "<>")))
        }
    }

    /// The ids of all `cid:` references in the HTML body.
    private var referencedContentIds: Set<String> {
        guard let html = bestHTML else { return [] }
        return Set(html.components(separatedBy: "cid:").dropFirst().map { rest in
            String(rest.prefix { !$0.isWhitespace && !"\"'<>)&".contains($0) })
        })
    }

    /// Assemble only the actual text/plain representation. RFC 8621 permits the same
    /// text/plain part to appear in both textBody and htmlBody when no alternative exists.
    var bestText: String? {
        guard let parts = textBody, let values = bodyValues else { return nil }
        let joined = parts.compactMap { part -> String? in
            guard part.isPlainText, let partId = part.partId, let value = values[partId]?.value else {
                return nil
            }
            return part.isFormatFlowed
                ? Self.decodeFlowedText(value, deleteSpace: part.deletesFlowedSpace)
                : value
        }.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }

    /// Assemble the HTML-preferred representation while respecting each part's MIME type.
    /// Plain-text headers or footers in a mixed body are escaped and keep their line breaks.
    /// A plain-only htmlBody intentionally returns nil so the native plaintext renderer wins.
    var bestHTML: String? {
        guard let parts = htmlBody, let values = bodyValues, parts.contains(where: \.isHTML) else { return nil }
        let joined = parts.compactMap { part -> String? in
            guard let partId = part.partId, let value = values[partId]?.value else { return nil }
            if part.isHTML { return value }
            guard part.isPlainText else { return nil }
            let text = part.isFormatFlowed
                ? Self.decodeFlowedText(value, deleteSpace: part.deletesFlowedSpace)
                : value
            return "<div style=\"white-space:pre-wrap;\">\(Self.escapeHTML(text))</div>"
        }.joined()
        return joined.isEmpty ? nil : joined
    }

    /// Purely for display in the notification preview (NotificationContentExtension):
    /// real HTML body if present, otherwise a plaintext body escaped and wrapped in
    /// simple HTML, otherwise the short `preview` text.
    var renderableHTML: String {
        let style = "font-family:-apple-system,sans-serif;padding:12px;word-wrap:break-word;"
        if let html = bestHTML { return html }
        if let text = bestText {
            return "<html><body style=\"\(style)white-space:pre-wrap;\">\(Self.escapeHTML(text))</body></html>"
        }
        return "<html><body style=\"\(style)color:#888;\">\(Self.escapeHTML(preview ?? String(localized: "Keine Vorschau verfügbar.")))</body></html>"
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    /// Decode RFC 3676 soft line breaks while retaining canonical quote markers for
    /// QuoteFormattedText. Body values already use LF line endings per RFC 8621.
    private static func decodeFlowedText(_ text: String, deleteSpace: Bool) -> String {
        struct Line {
            let depth: Int
            let content: String
            let isFlowed: Bool
        }

        func parse(_ rawLine: String) -> Line {
            var rest = Substring(rawLine)
            var depth = 0
            while rest.first == ">" {
                depth += 1
                rest = rest.dropFirst()
            }
            if rest.first == " " { rest = rest.dropFirst() }

            let isSignatureSeparator = depth == 0 && rest == "-- "
            let isFlowed = !isSignatureSeparator && rest.last == " "
            if isFlowed && deleteSpace { rest = rest.dropLast() }
            return Line(depth: depth, content: String(rest), isFlowed: isFlowed)
        }

        func render(depth: Int, content: String) -> String {
            guard depth > 0 else { return content }
            let markers = String(repeating: ">", count: depth)
            return content.isEmpty ? markers : "\(markers) \(content)"
        }

        var result: [String] = []
        var current: (depth: Int, content: String)?
        var previousWasFlowed = false

        for line in text.components(separatedBy: "\n").map(parse) {
            if var paragraph = current, previousWasFlowed && paragraph.depth == line.depth {
                paragraph.content += line.content
                current = paragraph
            } else {
                if let paragraph = current {
                    result.append(render(depth: paragraph.depth, content: paragraph.content))
                }
                current = (line.depth, line.content)
            }

            previousWasFlowed = line.isFlowed
            if !line.isFlowed, let paragraph = current {
                result.append(render(depth: paragraph.depth, content: paragraph.content))
                current = nil
            }
        }
        if let paragraph = current {
            result.append(render(depth: paragraph.depth, content: paragraph.content))
        }
        return result.joined(separator: "\n")
    }
}

// MARK: - Identity (RFC 8621 §6)

struct Identity: Codable, Identifiable, Hashable {
    var id: String
    var name: String?
    var email: String
}
