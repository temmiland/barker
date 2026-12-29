import Foundation

/// The server's limits for attachments, checked before anything is uploaded (#104) -
/// otherwise an oversized file only surfaces as a bare HTTP error once sending has
/// already started.
struct AttachmentLimits: Equatable {
    /// The largest single upload (`maxSizeUpload`, RFC 8620 §2). Unsigned mail uploads
    /// each attachment on its own; signed mail uploads the whole raw message at once.
    var maxUploadSize: Int?
    /// What all attachments of one message may add up to
    /// (`maxSizeAttachmentsPerEmail`, RFC 8621 §1.3.1).
    var maxAttachmentsPerEmail: Int?

    struct Item {
        var name: String
        var size: Int
        /// False for a forwarded attachment that is referenced on the server as is.
        var needsUpload: Bool
    }

    enum Violation: Equatable {
        case fileTooLarge(name: String, limit: Int)
        case totalTooLarge(limit: Int)
        case signedMessageTooLarge(limit: Int)
    }

    func violation(for items: [Item], signed: Bool = false) -> Violation? {
        if let maxAttachmentsPerEmail, items.reduce(0, { $0 + $1.size }) > maxAttachmentsPerEmail {
            return .totalTooLarge(limit: maxAttachmentsPerEmail)
        }
        guard let maxUploadSize else { return nil }
        if signed {
            // Every attachment ends up base64 encoded inside the one signed upload:
            // 4/3 for the encoding, 78/76 for its line breaks, plus a margin for the
            // text, headers and signature.
            let encoded = items.reduce(0) { $0 + ($1.size * 4 / 3) * 78 / 76 } + 64 * 1024
            return encoded > maxUploadSize ? .signedMessageTooLarge(limit: maxUploadSize) : nil
        }
        if let item = items.first(where: { $0.needsUpload && $0.size > maxUploadSize }) {
            return .fileTooLarge(name: item.name, limit: maxUploadSize)
        }
        return nil
    }
}
