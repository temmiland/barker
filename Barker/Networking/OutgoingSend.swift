import Foundation

/// Sends one composed mail at most once, across failed attempts and retries - also ones
/// after the app has been ended in between (see `Record`).
///
/// The mail is first stored on the server as a draft and then submitted by its id. When
/// the answer to the submission gets lost, the mail may or may not be on its way, so
/// nothing is submitted again before the server has said what became of the first
/// attempt. A retry reuses the stored mail instead of creating a second one.
@MainActor
final class OutgoingSend {
    enum Failure: LocalizedError {
        /// The mail may have been sent, and the server can't be asked right now.
        case statusUnknown
        /// An earlier attempt did go out, but the mail was changed since.
        case earlierVersionSent

        var errorDescription: String? {
            switch self {
            case .statusUnknown:
                return String(localized: "Es ist unklar, ob die E-Mail verschickt wurde. Beim nächsten Senden fragt Barker zuerst den Server, damit sie nicht doppelt ankommt. Du kannst auch im Postfach „Gesendet“ nachsehen.")
            case .earlierVersionSent:
                return String(localized: "Die E-Mail wurde beim vorigen Versuch schon verschickt, ohne deine letzten Änderungen. Wenn du noch einmal sendest, geht die geänderte Fassung als weitere E-Mail raus.")
            }
        }
    }

    /// What the user is sending - tells a retry of the same mail from a changed one.
    struct Content: Codable, Equatable {
        let accountId: String
        let identity: Identity
        let to: [EmailAddress]
        let cc: [EmailAddress]
        let bcc: [EmailAddress]
        let subject: String
        let body: String
        let attachmentIds: [UUID]
        let isSigned: Bool

        init(mail: JMAPClient.OutgoingMail, accountId: String, identity: Identity, isSigned: Bool) {
            self.accountId = accountId
            self.identity = identity
            to = mail.to
            cc = mail.cc
            bcc = mail.bcc
            subject = mail.subject
            body = mail.body
            attachmentIds = mail.attachments.map(\.id)
            self.isSigned = isSigned
        }

        /// Signed mail names its recipients explicitly, see `submissionEnvelope`.
        var envelope: [String: Any]? {
            guard isSigned else { return nil }
            return JMAPClient.submissionEnvelope(
                identity: identity,
                mail: JMAPClient.OutgoingMail(to: to, cc: cc, bcc: bcc, subject: subject, body: body)
            )
        }
    }

    /// A copy of the mail on the server that this window has put there, or tried to.
    struct Copy: Codable, Equatable {
        /// The account it lies in (`AccountSession.id`).
        var accountId: String
        var draftsMailboxId: String
        /// Chosen before the server is asked to store the copy. If the answer gets lost,
        /// the copy is found by it, instead of a second one being created.
        var messageId: String
        /// Nil until the server has confirmed the copy.
        var emailId: String?
        var content: Content
    }

    /// The copy that is submitted, until its submission is confirmed.
    struct Submission: Codable, Equatable {
        var copy: Copy
        var sentMailboxId: String
        /// A submission went out and its outcome isn't known.
        var mayBeSubmitted = false
    }

    /// What has to outlive the app: without it, a mail composed before the app ended could
    /// be sent or saved a second time. `persist` is called whenever it changes, before the
    /// request it is about goes out.
    struct Record: Codable, Equatable {
        var submission: Submission?
        /// The draft the user asked to save.
        var draft: Copy?

        var isEmpty: Bool { submission == nil && draft == nil }
    }

    typealias Persist = () async -> Void

    private static let maxAttempts = 3

    private(set) var record: Record
    /// The accounts the copies lie in. Kept from their first use, since an account can be
    /// removed while its copy is still being taken care of.
    private var clients: [String: JMAPClient]

    init(record: Record = Record(), clients: [String: JMAPClient] = [:]) {
        self.record = record
        self.clients = clients
    }

    // MARK: - Sending

    /// Returns once the server has accepted the mail. `store` puts it on the server as a
    /// draft with the given Message-ID and returns its id; it only runs if no earlier
    /// attempt has done so.
    func send(
        _ content: Content, through client: JMAPClient, draftsMailboxId: String, sentMailboxId: String,
        persist: Persist = {}, store: (_ messageId: String) async throws -> String
    ) async throws {
        clients[content.accountId] = client
        if try await locateSubmission() != nil, let earlier = record.submission {
            let status = try await lookUp(earlier)
            if earlier.mayBeSubmitted, status.isSubmitted {
                await finish(earlier, status)
                guard earlier.copy.content == content else {
                    await persist()
                    throw Failure.earlierVersionSent
                }
                return
            }
            if !status.emailExists {
                // Without the mail there is nothing left that could prove it wasn't sent.
                guard !earlier.mayBeSubmitted else { throw Failure.statusUnknown }
                record.submission = nil
            } else if earlier.copy.content != content {
                try await remove(earlier.copy)
                record.submission = nil
            }
        }
        // A draft saved by an attempt whose answer got lost would stay behind next to the
        // sent mail.
        try await removeSavedDraft()
        if record.submission == nil {
            var copy = Copy(
                accountId: content.accountId, draftsMailboxId: draftsMailboxId,
                messageId: client.newMessageId(), content: content
            )
            record.submission = Submission(copy: copy, sentMailboxId: sentMailboxId)
            await persist()
            copy.emailId = try await store(copy.messageId)
            record.submission?.copy = copy
        }
        try await submitStored(persist: persist)
    }

    /// Whether an earlier attempt turns out to have sent this very mail - asked before
    /// saving it as a draft, which would otherwise invite sending it a second time.
    func wasAlreadySent(_ content: Content, persist: Persist = {}) async throws -> Bool {
        guard let earlier = record.submission, earlier.mayBeSubmitted,
              let status = try? await lookUp(earlier), status.isSubmitted else { return false }
        await finish(earlier, status)
        guard earlier.copy.content == content else {
            await persist()
            throw Failure.earlierVersionSent
        }
        return true
    }

    // MARK: - Saving as a draft

    /// Saves the mail in the drafts mailbox, once: a copy from an earlier attempt whose
    /// answer got lost is kept if it is the same mail, and replaced otherwise. `store` as in
    /// `send`.
    func saveDraft(
        _ content: Content, through client: JMAPClient, draftsMailboxId: String,
        persist: Persist = {}, store: (_ messageId: String) async throws -> String
    ) async throws {
        clients[content.accountId] = client
        let isSaved = try await locateDraft() != nil && record.draft?.content == content
        if !isSaved {
            try await removeSavedDraft()
            var copy = Copy(
                accountId: content.accountId, draftsMailboxId: draftsMailboxId,
                messageId: client.newMessageId(), content: content
            )
            record.draft = copy
            await persist()
            copy.emailId = try await store(copy.messageId)
            record.draft = copy
        }
        // The draft replaces the copy of a failed attempt to send.
        await discardUnsent()
    }

    // MARK: - Leftovers

    /// Removes the copy a failed attempt to send left in the drafts mailbox, best effort.
    /// Stays if it was sent after all or if that can't be found out.
    func discardUnsent() async {
        guard (try? await locateSubmission()) != nil, let earlier = record.submission,
              let status = try? await lookUp(earlier),
              !(earlier.mayBeSubmitted && status.isSubmitted) else { return }
        do {
            try await remove(earlier.copy)
            record.submission = nil
        } catch {}
    }

    /// Everything this window left on the server, for a mail the user throws away.
    func discardCopies() async {
        await discardUnsent()
        try? await removeSavedDraft()
    }

    /// What became of a mail whose window was open when the app ended.
    enum Outcome {
        /// On its way or in the drafts mailbox, exactly like this. Nothing left to do.
        case done
        /// Not sent or saved, as far as is known. `record` tells the next attempt the rest.
        case open
    }

    /// Asks the server about the attempts in `record`. `isCurrent` says whether the mail
    /// still has the content of an attempt - if not, the changes since then exist only here.
    func outcome(isCurrent: (Content) -> Bool) async -> Outcome {
        if let earlier = record.submission, earlier.mayBeSubmitted, isCurrent(earlier.copy.content),
           let status = try? await lookUp(earlier), status.isSubmitted {
            await finish(earlier, status)
            try? await removeSavedDraft()
            return .done
        }
        if let draft = record.draft, isCurrent(draft.content), (try? await locateDraft()) != nil {
            await discardUnsent()
            return .done
        }
        return .open
    }

    /// The id of the copy being submitted. Nil, and the record cleared, if there is none.
    private func locateSubmission() async throws -> String? {
        guard let copy = record.submission?.copy else { return nil }
        let emailId = try await locate(copy)
        if emailId == nil { record.submission = nil } else { record.submission?.copy.emailId = emailId }
        return emailId
    }

    private func locateDraft() async throws -> String? {
        guard let copy = record.draft else { return nil }
        let emailId = try await locate(copy)
        if emailId == nil { record.draft = nil } else { record.draft?.emailId = emailId }
        return emailId
    }

    private func locate(_ copy: Copy) async throws -> String? {
        if let emailId = copy.emailId { return emailId }
        guard let client = clients[copy.accountId] else { return nil }
        do {
            return try await client.draftId(messageId: copy.messageId, draftsMailboxId: copy.draftsMailboxId)
        } catch let error as JMAPError where error.isPermanent {
            // The mailbox is gone or can't be searched.
            return nil
        }
    }

    private func removeSavedDraft() async throws {
        guard try await locateDraft() != nil, let draft = record.draft else { return }
        try await remove(draft)
        record.draft = nil
    }

    private func submitStored(persist: Persist) async throws {
        guard let current = record.submission, let client = clients[current.copy.accountId],
              let emailId = current.copy.emailId else { return }
        for attempt in 1...Self.maxAttempts {
            let before = try await lookUp(record.submission ?? current)
            let mayBeSubmitted = record.submission?.mayBeSubmitted ?? false
            if mayBeSubmitted {
                if before.isSubmitted {
                    await finish(current, before)
                    return
                }
                guard before.emailExists else { throw Failure.statusUnknown }
            }
            // A server whose state never holds still would refuse every attempt. If no
            // answer has been lost, the last one may go without the condition.
            let isUnconditional = attempt == Self.maxAttempts && !current.mayBeSubmitted
            record.submission?.mayBeSubmitted = true
            await persist()
            do {
                try await client.submit(
                    emailId: emailId, identityId: current.copy.content.identity.id,
                    envelope: current.copy.content.envelope, sentMailboxId: current.sentMailboxId,
                    ifInState: isUnconditional ? nil : before.state
                )
                record.submission = nil
                return
            } catch let error as JMAPError where error.methodErrorType == "stateMismatch" {
                // Another submission got in between: usually an unrelated one, but
                // possibly this very mail, if the system repeated the request on its own
                // after a dropped connection. The next round looks.
                if attempt == Self.maxAttempts { throw error }
            } catch let error as JMAPError where Self.isRefusal(error) {
                record.submission?.mayBeSubmitted = mayBeSubmitted
                throw error
            } catch {
                guard let after = try? await lookUp(record.submission ?? current) else { throw Failure.statusUnknown }
                guard after.isSubmitted else { throw error }
                await finish(current, after)
                return
            }
        }
    }

    /// The server's own word that it submitted nothing - unlike a lost connection, a 5xx
    /// or an unreadable answer. `serverPartialFail` leaves open what was done (RFC 8620
    /// §3.6.2).
    private static func isRefusal(_ error: JMAPError) -> Bool {
        guard let type = error.methodErrorType else { return false }
        return type != "serverPartialFail"
    }

    private func lookUp(_ submission: Submission) async throws -> JMAPClient.SubmissionStatus {
        guard let client = clients[submission.copy.accountId], let emailId = submission.copy.emailId else {
            // Its account has been removed since, so this can never be found out. Said once,
            // after that sending through another account is the user's decision.
            record.submission = nil
            if submission.mayBeSubmitted { throw Failure.statusUnknown }
            return JMAPClient.SubmissionStatus(isSubmitted: false, emailExists: false, needsFiling: false, state: nil)
        }
        do {
            return try await client.submissionStatus(emailId: emailId, sentMailboxId: submission.sentMailboxId)
        } catch let error as JMAPError where !submission.mayBeSubmitted && error.methodErrorType != nil {
            // The server can't look submissions up. Harmless as long as there was none.
            return JMAPClient.SubmissionStatus(isSubmitted: false, emailExists: true, needsFiling: false, state: nil)
        } catch {
            if submission.mayBeSubmitted { throw Failure.statusUnknown }
            throw error
        }
    }

    private func finish(_ submission: Submission, _ status: JMAPClient.SubmissionStatus) async {
        record.submission = nil
        if status.needsFiling, let emailId = submission.copy.emailId {
            try? await clients[submission.copy.accountId]?.fileAsSent(
                emailId: emailId, sentMailboxId: submission.sentMailboxId
            )
        }
    }

    /// Deletes a copy. A network error is passed on and keeps it, since a copy that still
    /// exists could still be submitted by a request on its way.
    private func remove(_ copy: Copy) async throws {
        guard let client = clients[copy.accountId], let emailId = copy.emailId else { return }
        do {
            try await client.destroyEmail(id: emailId)
        } catch let error as JMAPError where error.methodErrorType != nil {
            // Refused or already gone - nothing more to do about it.
        }
    }
}
