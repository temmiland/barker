import Foundation

/// Signed send path (S/MIME, see SMIMEOutgoingSigner) - deliberately kept as a separate
/// file rather than inside JMAPClient.swift itself: the extensions
/// (NotificationServiceExtension, NotificationContentExtension) share JMAPClient.swift
/// but never send mail and shouldn't have to compile in the OpenSSL signing logic.
/// JMAP's structured `Email/set create` path (see `JMAPClient.saveDraft`) has no way to
/// inject a ready-made `multipart/signed` MIME structure - the server serializes
/// mails from the structured properties itself. For signed mails, the raw message is
/// therefore assembled by hand instead (RFC5322MessageBuilder), uploaded and imported
/// via `Email/import` (RFC 8621 §4.4). The unsigned path stays unchanged for all other
/// sends - v1 scope: text/plain bodies (Compose can't produce HTML anyway), plus
/// attachments in a multipart/mixed around them.
extension JMAPClient {
    /// Who the server sends to (RFC 8621 §7, `EmailSubmission.envelope`). Without it the
    /// server derives the recipients from the message's own To/Cc/Bcc header fields - and
    /// the signed raw message deliberately has no Bcc header, since every recipient gets
    /// those headers. Blind copies therefore only reach their recipients through this
    /// envelope. Addresses are deduplicated case-insensitively, first spelling wins.
    static func submissionEnvelope(identity: Identity, mail: OutgoingMail) -> [String: Any] {
        var seen = Set<String>()
        let recipients = (mail.to + mail.cc + mail.bcc)
            .compactMap { $0.email?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        return [
            "mailFrom": ["email": identity.email, "parameters": NSNull()] as [String: Any],
            "rcptTo": recipients.map { ["email": $0, "parameters": NSNull()] as [String: Any] },
        ]
    }

    /// Signs the message and stores it in the drafts mailbox, ready to be submitted by its
    /// returned id (see OutgoingSend). `messageId` as `newMessageId()` makes it.
    func importSigned(
        _ mail: OutgoingMail, identity: Identity, cert: SMIMECertRecord,
        draftsMailboxId: String, messageId: String, progress: UploadProgress? = nil
    ) async throws -> String {
        let attachments = try await attachmentData(for: mail.attachments).map {
            RFC5322MessageBuilder.Attachment(name: $0.attachment.name, type: $0.attachment.type, data: $0.data)
        }
        let signedBody = try SMIMEOutgoingSigner.signedBodyPart(
            entity: RFC5322MessageBuilder.bodyEntity(text: mail.body, attachments: attachments),
            p12Data: cert.p12Data, passphrase: cert.passphrase
        )
        let raw = RFC5322MessageBuilder.build(
            from: EmailAddress(name: identity.name, email: identity.email),
            to: mail.to, cc: mail.cc, subject: mail.subject,
            messageId: "<\(messageId)>", date: Date(),
            inReplyTo: mail.inReplyTo, references: mail.references,
            bodyPart: signedBody
        )
        let blobId = try await uploadBlob(raw, type: "message/rfc822") { sent in
            progress?(Double(sent) / Double(max(raw.count, 1)))
        }
        let accountId = try await connectedAccountId()

        let importArgs: [String: Any] = [
            "accountId": accountId,
            "emails": [
                "draft": [
                    "blobId": blobId,
                    "mailboxIds": [draftsMailboxId: true],
                    "keywords": ["$seen": true, "$draft": true],
                ],
            ],
        ]
        let responses = try await call([["Email/import", importArgs, "c"]])
        let result = try response(responses, "Email/import")
        try throwIfRejected(result, key: "notCreated", id: "draft")
        guard let created = (result.args["created"] as? [String: Any])?["draft"] as? [String: Any],
              let id = created["id"] as? String else {
            throw JMAPError.invalid(String(localized: "Entwurf wurde vom Server nicht bestätigt."))
        }
        return id
    }
}
