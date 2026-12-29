import Foundation

extension JMAPClient {
    /// Unknown until the client has connected - and not every server announces both
    /// limits. A missing limit simply isn't checked.
    var attachmentLimits: AttachmentLimits {
        let session = session
        let accountId = accountId
        return AttachmentLimits(
            maxUploadSize: session?.capabilities?.core?.maxSizeUpload,
            maxAttachmentsPerEmail: session?.accounts?[accountId]?
                .accountCapabilities?["urn:ietf:params:jmap:mail"]?.maxSizeAttachmentsPerEmail
        )
    }
}
