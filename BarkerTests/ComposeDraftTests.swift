import XCTest
@testable import Barker

/// A mail being written outlives the app, without coming back once it has been sent, saved
/// or thrown away. A second `MailStore` on the same directory, or an `OutgoingSend` made
/// from the saved record, stands in for the next launch.
@MainActor
final class ComposeDraftTests: XCTestCase {
    private var directory: URL!
    private var store: MailStore!
    private let origin = "origin@barker.app|mock"
    private let other = "other@barker.app|mock"
    private let identity = Identity(id: "i1", name: "Demo Nutzer", email: MockJMAPServer.user)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ComposeDraftTests-\(UUID().uuidString)", isDirectory: true)
        store = MailStore(directory: directory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func file(_ name: String, _ content: String) -> JMAPClient.OutgoingAttachment {
        .init(name: name, type: "text/plain", size: content.utf8.count, content: .data(Data(content.utf8)))
    }

    private func draft(
        account: String, sender: String? = nil, mode: ComposeMode = .new(), subject: String = "Betreff",
        text: String = "Hallo", attachments: [JMAPClient.OutgoingAttachment] = [],
        sending: OutgoingSend.Record = .init()
    ) -> ComposeDraft {
        ComposeDraft(
            id: UUID(), accountId: account, senderAccountId: sender ?? account, identityOptionId: nil, mode: mode,
            to: "anna@example.com", cc: "", bcc: "", subject: subject, newText: text, quotedBlock: "",
            showCcBcc: false,
            attachments: attachments.map { attachment in
                var blobId: String?
                if case .blob(let id) = attachment.content { blobId = id }
                return .init(
                    id: attachment.id, name: attachment.name, type: attachment.type,
                    size: attachment.size, blobId: blobId
                )
            },
            originalTo: "", originalCc: "", originalSubject: "", originalNewText: "",
            originalAttachmentIds: [], sending: sending
        )
    }

    private func savedIds(in store: MailStore) async throws -> [UUID] {
        try await store.composeDrafts(accounts: [origin, other]).map(\.id)
    }

    private func attachmentRows() throws -> Int? {
        try SQLDatabase(path: directory.appendingPathComponent("mail.sqlite").path)
            .scalar("SELECT COUNT(*) FROM compose_attachment;")
    }

    // MARK: - On the device

    func testContentOutlivesTheApp() async throws {
        let original = Email(
            id: "m1", subject: "Frage", messageId: ["a@example.com"], references: ["b@example.com"],
            bodyValues: ["1": .init(value: "lang")]
        )
        let attachments = [
            file("a.txt", "eins"),
            .init(name: "b.pdf", type: "application/pdf", size: 9, content: .blob(id: "blob")),
        ]
        let saved = draft(
            account: origin, mode: ComposeMode.reply(original, all: true).withoutBody, attachments: attachments
        )
        try await store.saveComposeDraft(saved, attachments: attachments)

        let next = MailStore(directory: directory)
        let all = try await next.composeDrafts(accounts: [origin])
        let restored = try XCTUnwrap(all.first)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(restored.draft, saved)
        guard case .reply(let email, true) = restored.draft.mode else { return XCTFail("Reply expected") }
        XCTAssertEqual(email.messageId, ["a@example.com"])
        XCTAssertEqual(email.references, ["b@example.com"])
        XCTAssertNil(email.bodyValues)
        XCTAssertEqual(restored.attachments.map(\.id), attachments.map(\.id))
        guard case .data(let data) = restored.attachments[0].content,
              case .blob(let blobId) = restored.attachments[1].content else { return XCTFail("Wrong contents") }
        XCTAssertEqual(data, Data("eins".utf8))
        XCTAssertEqual(blobId, "blob")
    }

    func testSavingAgainReplacesTheContent() async throws {
        let (first, second) = (file("a.txt", "eins"), file("b.txt", "zwei"))
        var content = draft(account: origin, attachments: [first])
        try await store.saveComposeDraft(content, attachments: [first])
        let replacement = draft(account: origin, text: "Neu", attachments: [second])
        content.newText = replacement.newText
        content.attachments = replacement.attachments
        try await store.saveComposeDraft(content, attachments: [second])

        let all = try await store.composeDrafts(accounts: [origin])
        XCTAssertEqual(all.map(\.draft), [content])
        XCTAssertEqual(all.first?.attachments.map(\.name), ["b.txt"])
        XCTAssertEqual(try attachmentRows(), 1)
    }

    func testEmptyingTheCacheKeepsTheContent() async throws {
        let content = draft(account: origin)
        try await store.saveComposeDraft(content, attachments: [])
        try await store.clearContentCache()
        try await store.enforceBudget(bodyBytes: 0, blobBytes: 0)
        let ids = try await savedIds(in: store)
        XCTAssertEqual(ids, [content.id])
    }

    func testOnlyConfiguredAccountsAreOffered() async throws {
        try await store.saveComposeDraft(draft(account: other), attachments: [])
        let offered = try await store.composeDrafts(accounts: [origin])
        XCTAssertTrue(offered.isEmpty)
    }

    /// Both the account a mail was started in and the one it was to be sent from count.
    func testRemovingAnAccountDeletesItsContent() async throws {
        let attachment = file("a.txt", "geheim")
        let started = draft(account: origin, sender: other, attachments: [attachment])
        let sentFrom = draft(account: other, sender: origin, attachments: [attachment])
        let kept = draft(account: other, attachments: [attachment])
        for content in [started, sentFrom, kept] {
            try await store.saveComposeDraft(content, attachments: [attachment])
        }
        store.beginRemoval(account: origin)
        // A window that is still open must not write its content back.
        for content in [started, sentFrom] {
            do {
                try await store.saveComposeDraft(content, attachments: [attachment])
                XCTFail("Expected the write to be refused")
            } catch is CancellationError {}
        }
        try await store.finishRemoval(account: origin)

        let ids = try await savedIds(in: MailStore(directory: directory))
        XCTAssertEqual(ids, [kept.id])
        XCTAssertEqual(try attachmentRows(), 1)
    }

    // MARK: - Autosave

    func testFinishedMailIsNotSavedAgain() async throws {
        let content = draft(account: origin)
        let autosave = ComposeAutosave(store: store)
        // One write under way, one still waiting for a pause in typing.
        autosave.save(content, attachments: [])
        autosave.schedule { autosave.save(content, attachments: []) }
        await autosave.finish(id: content.id)
        XCTAssertNil(autosave.save(content, attachments: []))
        autosave.schedule { autosave.save(content, attachments: []) }
        try await Task.sleep(for: .milliseconds(700))
        let ids = try await savedIds(in: store)
        XCTAssertEqual(ids, [])
    }

    func testTypingIsSavedAfterAPause() async throws {
        let content = draft(account: origin)
        let autosave = ComposeAutosave(store: store)
        autosave.schedule { autosave.save(content, attachments: []) }
        for _ in 0..<50 {
            if try await !savedIds(in: store).isEmpty { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Not saved")
    }

    // MARK: - The app ends while sending or saving

    private struct Server {
        let client: JMAPClient
        let drafts: String
        let sent: String
    }

    private func makeServer() async throws -> Server {
        let client = try await MockJMAPServer.connectedClient()
        addTeardownBlock { try await client.call([["Debug/faults", ["thenUnreachable": false], "0"]]) }
        let boxes = try await client.fetchMailboxes()
        return Server(
            client: client,
            drafts: try XCTUnwrap(boxes.first { $0.role == "drafts" }?.id),
            sent: try XCTUnwrap(boxes.first { $0.role == "sent" }?.id)
        )
    }

    private func count(_ server: Server, in mailbox: String, _ subject: String) async throws -> Int {
        try await server.client.queryEmails(mailboxId: mailbox, search: nil, position: 0, limit: 500)
            .emails.filter { $0.subject == subject }.count
    }

    private func mail(_ draft: ComposeDraft) -> JMAPClient.OutgoingMail {
        .init(to: AddressInput.parse(draft.to), subject: draft.subject, body: draft.newText)
    }

    private func content(_ draft: ComposeDraft) -> OutgoingSend.Content {
        .init(mail: mail(draft), accountId: draft.senderAccountId, identity: identity, isSigned: false)
    }

    private func send(
        _ draft: ComposeDraft, with outgoing: OutgoingSend, _ server: Server, persist: () async -> Void = {}
    ) async throws {
        try await outgoing.send(
            content(draft), through: server.client, draftsMailboxId: server.drafts, sentMailboxId: server.sent,
            persist: persist
        ) { messageId in
            try await server.client.saveDraft(
                self.mail(draft), identity: self.identity, draftsMailboxId: server.drafts, messageId: messageId
            )
        }
    }

    private func saveDraft(
        _ draft: ComposeDraft, with outgoing: OutgoingSend, _ server: Server, persist: () async -> Void = {}
    ) async throws {
        try await outgoing.saveDraft(
            content(draft), through: server.client, draftsMailboxId: server.drafts, persist: persist
        ) { messageId in
            try await server.client.saveDraft(
                self.mail(draft), identity: self.identity, draftsMailboxId: server.drafts, messageId: messageId
            )
        }
    }

    /// Launches with `draft` on the device and returns what is opened again.
    private func relaunch(_ draft: ComposeDraft, _ server: Server) async throws -> [RestoredCompose] {
        try await store.saveComposeDraft(draft, attachments: [])
        let app = AppState()
        app.accounts = [AppState.AccountSession(
            id: origin, stored: StoredAccount(host: "127.0.0.1", email: "a@example.com", password: "x"),
            client: server.client
        )]
        await app.loadRestorableDrafts(from: MailStore(directory: directory))
        return app.restorableDrafts
    }

    func testMailSentJustBeforeTheAppEndedDoesNotComeBack() async throws {
        let server = try await makeServer()
        var draft = draft(account: origin, subject: "Gesendet \(UUID().uuidString)")
        let outgoing = OutgoingSend()
        // What was on disk when the submission went out is all the next launch knows.
        try await send(draft, with: outgoing, server) { draft.sending = outgoing.record }
        XCTAssertEqual(draft.sending.submission?.mayBeSubmitted, true)

        let opened = try await relaunch(draft, server)
        XCTAssertTrue(opened.isEmpty)
        let ids = try await savedIds(in: store)
        XCTAssertEqual(ids, [])
        let sent = try await count(server, in: server.sent, draft.subject)
        XCTAssertEqual(sent, 1)
    }

    func testChangesMadeAfterTheMailWentOutComeBack() async throws {
        let server = try await makeServer()
        var draft = draft(account: origin, subject: "Geändert \(UUID().uuidString)")
        let outgoing = OutgoingSend()
        try await send(draft, with: outgoing, server) { draft.sending = outgoing.record }
        draft.newText = "Neu"

        let opened = try await relaunch(draft, server)
        let restored = try XCTUnwrap(opened.first)
        // Sending says first that the earlier version is out.
        do {
            try await send(
                restored.draft,
                with: OutgoingSend(record: restored.draft.sending, clients: [origin: server.client]), server
            )
            XCTFail("The user has to hear that the first version went out")
        } catch OutgoingSend.Failure.earlierVersionSent {}
        let sent = try await count(server, in: server.sent, draft.subject)
        XCTAssertEqual(sent, 1)
    }

    func testSendingAfterARelaunchUsesTheCopyAlreadyStored() async throws {
        let server = try await makeServer()
        var draft = draft(account: origin, subject: "Unterbrochen \(UUID().uuidString)")
        let outgoing = OutgoingSend()
        // Stored on the server, but the answer never arrives and the app ends.
        try await MockJMAPServer.failNext(server.client, method: "Email/set", match: draft.subject, applied: true)
        do {
            try await send(draft, with: outgoing, server) { draft.sending = outgoing.record }
            XCTFail("The answer was lost")
        } catch is JMAPError {}
        let stored = try await count(server, in: server.drafts, draft.subject)
        XCTAssertEqual(stored, 1)

        let opened = try await relaunch(draft, server)
        let restored = try XCTUnwrap(opened.first)
        try await send(
            restored.draft, with: OutgoingSend(record: restored.draft.sending, clients: [origin: server.client]), server
        )
        let drafts = try await count(server, in: server.drafts, draft.subject)
        let sent = try await count(server, in: server.sent, draft.subject)
        XCTAssertEqual(drafts, 0)
        XCTAssertEqual(sent, 1)
    }

    func testDraftSavedJustBeforeTheAppEndedDoesNotComeBack() async throws {
        let server = try await makeServer()
        var draft = draft(account: origin, subject: "Gesichert \(UUID().uuidString)")
        let outgoing = OutgoingSend()
        try await saveDraft(draft, with: outgoing, server) { draft.sending = outgoing.record }
        XCTAssertNotNil(draft.sending.draft)
        XCTAssertNil(draft.sending.draft?.emailId)

        let opened = try await relaunch(draft, server)
        XCTAssertTrue(opened.isEmpty)
        let drafts = try await count(server, in: server.drafts, draft.subject)
        XCTAssertEqual(drafts, 1)
    }

    func testSavingAgainAfterALostAnswerLeavesOneDraft() async throws {
        let server = try await makeServer()
        var draft = draft(account: origin, subject: "Zweimal \(UUID().uuidString)")
        let outgoing = OutgoingSend()
        for text in ["Hallo", "Neu"] {
            draft.newText = text
            try await MockJMAPServer.failNext(server.client, method: "Email/set", match: draft.subject, applied: true)
            do {
                try await saveDraft(draft, with: outgoing, server)
                XCTFail("The answer was lost")
            } catch is JMAPError {}
        }
        try await saveDraft(draft, with: outgoing, server)
        var drafts = try await count(server, in: server.drafts, draft.subject)
        XCTAssertEqual(drafts, 1)

        // Sent after all, the saved draft must not stay behind.
        try await send(draft, with: outgoing, server)
        drafts = try await count(server, in: server.drafts, draft.subject)
        let sent = try await count(server, in: server.sent, draft.subject)
        XCTAssertEqual(drafts, 0)
        XCTAssertEqual(sent, 1)
    }

    func testUnsentMailComesBackOnceAndNotOverAnOpenWindow() async throws {
        let server = try await makeServer()
        let draft = draft(account: origin)
        try await store.saveComposeDraft(draft, attachments: [])
        let app = AppState()
        app.accounts = [AppState.AccountSession(
            id: origin, stored: StoredAccount(host: "127.0.0.1", email: "a@example.com", password: "x"),
            client: server.client
        )]
        await app.loadRestorableDrafts(from: store)
        app.openComposers = [UUID()]
        XCTAssertNil(app.takeRestorableDraft())
        app.openComposers = []
        XCTAssertEqual(app.takeRestorableDraft()?.id, draft.id)
        XCTAssertNil(app.takeRestorableDraft())
    }
}
