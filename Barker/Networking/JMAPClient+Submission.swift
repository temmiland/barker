import Foundation

/// The submission half of sending (RFC 8621 §7), for a mail that is already stored on the
/// server. Kept apart from storing it, so a lost answer can be looked up by the mail's id
/// instead of sending again blindly - see OutgoingSend.
extension JMAPClient {
    struct SubmissionStatus: Equatable {
        /// The server has accepted the mail for delivery.
        var isSubmitted: Bool
        var emailExists: Bool
        /// Still marked as a draft, so it hasn't been moved to the sent mailbox either.
        var needsFiling: Bool
        /// The account's EmailSubmission state from *before* the lookup. Passed to
        /// `submit` as `ifInState`, it makes the server refuse a submission if another one
        /// arrived since - including an earlier attempt that was still on its way.
        var state: String?
    }

    private static func sentPatch(_ sentMailboxId: String) -> [String: Any] {
        ["mailboxIds": [sentMailboxId: true], "keywords/$draft": NSNull()]
    }

    /// Whether the stored mail has been submitted. Servers may forget finished submissions
    /// (RFC 8621 §7), so a mail that is no longer a draft or lies in the sent mailbox
    /// counts as well: only a successful submission moves it there.
    func submissionStatus(emailId: String, sentMailboxId: String) async throws -> SubmissionStatus {
        let accountId = try await connectedAccountId()
        let responses = try await call(
            [
                ["EmailSubmission/get", ["accountId": accountId, "ids": [String]()] as [String: Any], "state"],
                ["EmailSubmission/query", ["accountId": accountId, "filter": ["emailIds": [emailId]]] as [String: Any], "query"],
                ["EmailSubmission/get", [
                    "accountId": accountId,
                    "#ids": ["resultOf": "query", "name": "EmailSubmission/query", "path": "/ids"],
                    "properties": ["id", "emailId", "undoStatus"],
                ] as [String: Any], "submissions"],
                ["Email/get", [
                    "accountId": accountId, "ids": [emailId], "properties": ["id", "mailboxIds", "keywords"],
                ] as [String: Any], "email"],
            ],
            using: Self.usingSubmission
        )
        func result(_ tag: String, _ name: String) throws -> MethodResponse {
            try response(responses.filter { $0.tag == tag }, name)
        }
        let state = try result("state", "EmailSubmission/get").args["state"] as? String
        let submissions = try result("submissions", "EmailSubmission/get").args["list"] as? [[String: Any]] ?? []
        let emails = try result("email", "Email/get").args["list"] as? [[String: Any]] ?? []

        let wasAccepted = submissions.contains {
            $0["emailId"] as? String == emailId && $0["undoStatus"] as? String != "canceled"
        }
        guard let email = emails.first(where: { $0["id"] as? String == emailId }) else {
            return SubmissionStatus(isSubmitted: wasAccepted, emailExists: false, needsFiling: false, state: state)
        }
        let isDraft = (email["keywords"] as? [String: Any])?["$draft"] != nil
        let isInSent = (email["mailboxIds"] as? [String: Any])?[sentMailboxId] != nil
        return SubmissionStatus(
            isSubmitted: wasAccepted || !isDraft || isInSent, emailExists: true,
            needsFiling: isDraft, state: state
        )
    }

    /// A Message-ID for a mail that is about to be stored, without the angle brackets, as in
    /// JMAP's `messageId`.
    nonisolated func newMessageId() -> String {
        // Without the port ("127.0.0.1:8099" -> "127.0.0.1") - a bare colon is not allowed
        // in the domain part of a Message-Id (RFC 5322 §3.6.4).
        let domain = host.split(separator: ":").first.map(String.init) ?? host
        return "\(UUID().uuidString.lowercased())@\(domain)"
    }

    /// The draft with this Message-ID, nil if there is none. Looks through the newest ones
    /// itself, because not every server can search for a header.
    func draftId(messageId: String, draftsMailboxId: String) async throws -> String? {
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Email/query", [
                "accountId": accountId, "filter": ["inMailbox": draftsMailboxId],
                "sort": [["property": "receivedAt", "isAscending": false] as [String: Any]], "limit": 100,
            ] as [String: Any], "query"],
            ["Email/get", [
                "accountId": accountId,
                "#ids": ["resultOf": "query", "name": "Email/query", "path": "/ids"],
                "properties": ["id", "messageId"],
            ] as [String: Any], "drafts"],
        ])
        let drafts = try response(responses.filter { $0.tag == "drafts" }, "Email/get").args["list"] as? [[String: Any]]
        return drafts?.first { draft in
            (draft["messageId"] as? [String] ?? []).contains {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) == messageId
            }
        }?["id"] as? String
    }

    /// Submits a stored mail; the server then files it in the sent mailbox. `envelope` nil
    /// lets the server derive the recipients from the mail's headers.
    func submit(
        emailId: String, identityId: String, envelope: [String: Any]?, sentMailboxId: String, ifInState: String?
    ) async throws {
        var submission: [String: Any] = ["emailId": emailId, "identityId": identityId]
        if let envelope { submission["envelope"] = envelope }
        var args: [String: Any] = [
            "accountId": try await connectedAccountId(),
            "create": ["sub": submission],
            "onSuccessUpdateEmail": ["#sub": Self.sentPatch(sentMailboxId)],
        ]
        if let ifInState { args["ifInState"] = ifInState }
        let responses = try await call([["EmailSubmission/set", args, "s"]], using: Self.usingSubmission)
        let result = try response(responses, "EmailSubmission/set")
        try throwIfRejected(result, key: "notCreated", id: "sub")
        guard (result.args["created"] as? [String: Any])?["sub"] != nil else {
            throw JMAPError.invalid(String(localized: "Der Versand wurde vom Server nicht bestätigt."))
        }
    }

    /// Catches up on what `onSuccessUpdateEmail` does, for a submission whose request
    /// broke off in between.
    func fileAsSent(emailId: String, sentMailboxId: String) async throws {
        try await updateEmail(id: emailId, patch: Self.sentPatch(sentMailboxId))
    }

    /// Stores and submits a mail in one go, for callers that never retry.
    @MainActor
    func send(
        _ mail: OutgoingMail, identity: Identity, draftsMailboxId: String, sentMailboxId: String,
        progress: UploadProgress? = nil
    ) async throws {
        let content = OutgoingSend.Content(mail: mail, accountId: email, identity: identity, isSigned: false)
        try await OutgoingSend().send(content, through: self, draftsMailboxId: draftsMailboxId, sentMailboxId: sentMailboxId) { messageId in
            try await self.saveDraft(
                mail, identity: identity, draftsMailboxId: draftsMailboxId, messageId: messageId, progress: progress
            )
        }
    }

    /// Like `send`, signed with `cert`.
    @MainActor
    func sendSigned(
        _ mail: OutgoingMail, identity: Identity, cert: SMIMECertRecord,
        draftsMailboxId: String, sentMailboxId: String, progress: UploadProgress? = nil
    ) async throws {
        let content = OutgoingSend.Content(mail: mail, accountId: email, identity: identity, isSigned: true)
        try await OutgoingSend().send(content, through: self, draftsMailboxId: draftsMailboxId, sentMailboxId: sentMailboxId) { messageId in
            try await self.importSigned(
                mail, identity: identity, cert: cert, draftsMailboxId: draftsMailboxId, messageId: messageId,
                progress: progress
            )
        }
    }
}
