import Foundation

extension JMAPClient.OutgoingAttachment {
    /// The account that holds a forwarded mail's attachments is gone.
    struct SourceAccountUnavailable: LocalizedError {
        var errorDescription: String? {
            String(localized: "Das Konto, aus dem die weitergeleiteten Anhänge stammen, ist nicht mehr eingerichtet. Entferne die Anhänge oder richte das Konto wieder ein.")
        }
    }

    /// Makes attachments usable from the sending account. Forwarded ones reference blobs of
    /// the account the original came from, and a blob id means nothing - or a different
    /// file - in any other account, so from there they travel as bytes. Without the source
    /// account they can't be fetched, and this throws instead of passing the id on.
    static func resolved(
        _ attachments: [Self], sourceAccountId: String, source: JMAPClient?, sendingAccountId: String
    ) async throws -> [Self] {
        guard sendingAccountId != sourceAccountId else { return attachments }
        var result: [Self] = []
        for var attachment in attachments {
            if case .blob(let id) = attachment.content {
                guard let source else { throw SourceAccountUnavailable() }
                attachment.content = .data(
                    try await source.downloadBlob(blobId: id, name: attachment.name, type: attachment.type)
                )
            }
            result.append(attachment)
        }
        return result
    }
}
