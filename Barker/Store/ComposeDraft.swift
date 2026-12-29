import Foundation
import os

/// What is in a compose window, saved on the device while it is being written, so that the
/// text outlives the app (see `ComposeAutosave`). Not to be confused with a draft in the
/// drafts mailbox: this one exists only here and only until the mail is sent, saved or
/// thrown away.
struct ComposeDraft: Codable, Identifiable, Equatable {
    struct Attachment: Codable, Equatable {
        var id: UUID
        var name: String
        var type: String
        var size: Int
        /// Set for one that is on the server already (forwarded mail). The bytes of the
        /// others are stored next to the draft.
        var blobId: String?
    }

    var id: UUID
    /// The account the window was opened in. A forwarded mail's attachments lie there.
    var accountId: String
    /// The account of the selected sender.
    var senderAccountId: String
    var identityOptionId: String?
    var mode: ComposeMode
    var to: String
    var cc: String
    var bcc: String
    var subject: String
    var newText: String
    var quotedBlock: String
    var showCcBcc: Bool
    var attachments: [Attachment]
    /// The fields as they were prefilled, see `ComposeView.hasChanges`.
    var originalTo: String
    var originalCc: String
    var originalSubject: String
    var originalNewText: String
    var originalAttachmentIds: [UUID]
    var sending: OutgoingSend.Record

    /// Whether `content`, which was sent or saved earlier, is still what is in the window.
    func matches(_ content: OutgoingSend.Content) -> Bool {
        content.accountId == senderAccountId
            // Nil as long as the account's identities aren't loaded.
            && identityOptionId.map { $0 == Self.optionId(accountId: content.accountId, identity: content.identity) } ?? true
            && content.to == AddressInput.parse(to) && content.cc == AddressInput.parse(cc)
            && content.bcc == AddressInput.parse(bcc) && content.subject == subject
            && content.body == Self.body(newText: newText, quotedBlock: quotedBlock)
            && content.attachmentIds == attachments.map(\.id)
    }

    /// Names a sender. JMAP identity IDs are only unique per account (RFC 8621 does not
    /// require global uniqueness) – Stalwart, for example, assigns "b" in both account A
    /// and account B. Without the accountId here, SwiftUI's ForEach/Picker would confuse
    /// colliding IDs and display entries duplicated/incorrectly.
    static func optionId(accountId: String, identity: Identity) -> String { "\(accountId)|\(identity.id)" }

    /// The body that is saved or sent: the text plus, if there is one, the quote.
    static func body(newText: String, quotedBlock: String) -> String {
        quotedBlock.isEmpty ? newText : newText + "\n\n" + quotedBlock
    }
}

/// A saved compose window together with the bytes of its attachments.
struct RestoredCompose: Identifiable {
    var draft: ComposeDraft
    var attachments: [JMAPClient.OutgoingAttachment]
    var id: UUID { draft.id }
}

extension ComposeMode {
    /// Without the original's body, which the window has already turned into `quotedBlock`
    /// and attachments. Otherwise every save while typing would write all of it again.
    var withoutBody: ComposeMode {
        func strip(_ email: Email) -> Email {
            var email = email
            email.bodyValues = nil
            email.textBody = nil
            email.htmlBody = nil
            email.attachments = nil
            return email
        }
        switch self {
        case .new: return self
        case .reply(let email, let all): return .reply(strip(email), all: all)
        case .forward(let email): return .forward(strip(email))
        }
    }
}

/// Saves one compose window's content, in order and only as long as there is something left
/// to save: once the mail is sent, saved or thrown away, nothing that is still under way may
/// bring it back.
@MainActor
final class ComposeAutosave {
    /// Short enough that little is lost, long enough not to write at every keystroke.
    private static let delay: Duration = .milliseconds(500)

    private let store: MailStore
    private var scheduled: Task<Void, Never>?
    private var lastWrite: Task<Void, Never>?
    private var isFinished = false

    init(store: MailStore = .shared) {
        self.store = store
    }

    /// Runs `save` once the user pauses. It is expected to call `save(_:attachments:)`.
    func schedule(_ save: @escaping @MainActor () -> Void) {
        guard !isFinished else { return }
        scheduled?.cancel()
        scheduled = Task {
            try? await Task.sleep(for: Self.delay)
            guard !Task.isCancelled else { return }
            save()
        }
    }

    /// The returned task ends when the content is on disk, or couldn't be written.
    @discardableResult
    func save(_ draft: ComposeDraft, attachments: [JMAPClient.OutgoingAttachment]) -> Task<Void, Never>? {
        guard !isFinished else { return nil }
        return write { store in try await store.saveComposeDraft(draft, attachments: attachments) }
    }

    /// Nothing worth keeping at the moment, for example because all changes were undone.
    func clear(id: UUID) {
        guard !isFinished else { return }
        write { store in try await store.deleteComposeDraft(id: id) }
    }

    /// The mail is sent, saved or thrown away. Returns once the saved content is gone.
    func finish(id: UUID) async {
        isFinished = true
        await write { store in try await store.deleteComposeDraft(id: id) }.value
    }

    @discardableResult
    private func write(_ operation: @escaping (MailStore) async throws -> Void) -> Task<Void, Never> {
        scheduled?.cancel()
        let previous = lastWrite
        let task = Task { [store] in
            await previous?.value
            do {
                try await operation(store)
            } catch is CancellationError {
                // The account has been removed, and its content is not to be kept.
            } catch {
                Logger.sync.error("Entwurf konnte nicht auf dem Gerät gesichert werden: \(String(describing: error), privacy: .private)")
            }
        }
        lastWrite = task
        return task
    }
}
