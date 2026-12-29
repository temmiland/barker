import XCTest
@testable import Barker

/// The list model against the test cache, offline unless a test says otherwise.
@MainActor
final class MessageListModelTests: XCTestCase {
    private let inbox = Mailbox(id: "inbox", name: "Inbox", role: "inbox")
    private let archive = Mailbox(id: "archive", name: "Archive", role: "archive")
    private let trash = Mailbox(id: "trash", name: "Trash", role: "trash")
    private var app: AppState!
    private var server: StallingServer?
    /// Unique per test: the cache is shared by the whole run.
    private var accountId = ""

    override func setUp() async throws {
        accountId = "account-\(UUID().uuidString)"
        app = makeApp(host: "127.0.0.1:9")
    }

    override func tearDown() async throws {
        server?.stop()
    }

    private func makeApp(host: String) -> AppState {
        let app = AppState()
        app.isOnline = false
        app.accounts = [AppState.AccountSession(
            id: accountId,
            stored: StoredAccount(host: host, email: "me@example.com", password: "x"),
            client: JMAPClient(host: host, email: "me@example.com", password: "x"),
            mailboxes: [inbox, archive, trash]
        )]
        return app
    }

    private func mail(_ id: String, in mailboxIds: [String], age: TimeInterval = 0, seen: Bool = false) -> Email {
        var email = Email(id: id, mailboxIds: Dictionary(uniqueKeysWithValues: mailboxIds.map { ($0, true) }), keywords: seen ? ["$seen": true] : [:])
        email.subject = "Rechnung \(id)"
        email.receivedAt = Date(timeIntervalSince1970: 1_700_000_000 - age)
        return email
    }

    private func store(_ emails: [Email]) async throws {
        try await MailStore.shared.upsertEnvelopes(emails, account: accountId)
    }

    private func search(from mailbox: Mailbox) async -> MessageListModel {
        let model = MessageListModel(app: app, accountId: accountId, mailbox: mailbox)
        model.searchText = "Rechnung"
        await model.submitSearch()
        return model
    }

    private func item(_ id: String, in model: MessageListModel) throws -> MailItem {
        try XCTUnwrap(model.displayed.first { $0.email.id == id })
    }

    func testSearchFromTheTrashDoesNotDestroyMailOfOtherMailboxes() async throws {
        try await store([mail("a", in: ["archive"]), mail("t", in: ["trash"]), mail("both", in: ["archive", "trash"])])
        let model = await search(from: trash)
        XCTAssertFalse(model.deletesPermanently(try item("a", in: model)))
        XCTAssertFalse(model.deletesPermanently(try item("both", in: model)))
        XCTAssertTrue(model.deletesPermanently(try item("t", in: model)))

        await model.delete(try item("a", in: model))
        let deleted = try await MailStore.shared.envelope(account: accountId, id: "a")
        XCTAssertEqual(deleted?.mailboxIds, ["trash": true])
        XCTAssertFalse(model.displayed.contains { $0.email.id == "a" })
    }

    func testMoveExcludesOnlyWhereTheWholeSelectionAlreadyIs() async throws {
        try await store([mail("a", in: ["archive"]), mail("i", in: ["inbox"])])
        let model = await search(from: inbox)
        model.selectedIds = [try item("a", in: model).id]
        XCTAssertEqual(model.moveExclusions, [accountId: ["archive"]])
        model.selectAll()
        XCTAssertEqual(model.moveExclusions, [accountId: []])
    }

    func testSearchResultsFollowChanges() async throws {
        try await store([mail("a", in: ["archive"])])
        let model = await search(from: inbox)
        await model.toggleFlag(try item("a", in: model))
        XCTAssertTrue(try item("a", in: model).email.isFlagged)
        await model.toggleFlag(try item("a", in: model))
        XCTAssertFalse(try item("a", in: model).email.isFlagged)
    }

    func testUndoAndANewSelectionDoNotWaitForTheServer() async throws {
        let server = try StallingServer()
        self.server = server
        app = makeApp(host: try await server.start())
        try await store([mail("a", in: ["inbox"]), mail("b", in: ["inbox"], age: 1)])
        let model = MessageListModel(app: app, accountId: accountId, mailbox: inbox)
        await model.initialLoad(sync: false)

        app.isOnline = true
        let first = try item("a", in: model).id, second = try item("b", in: model).id
        model.selectedIds = [first]
        let deletion = Task { await model.batchDelete() }
        await server.waitForConnection()
        XCTAssertEqual(app.undoableAction?.keys, [first])
        model.selectedIds = [second]
        app.isOnline = false
        server.dropAll()
        await deletion.value
        XCTAssertEqual(model.selectedIds, [second])

        app.removeAccount(id: accountId)
        XCTAssertNil(app.undoableAction, "nothing left to undo it in")
    }

    func testStaleServerTotalDoesNotPromiseMoreMail() async throws {
        try await store([mail("a", in: ["inbox"])])
        try await MailStore.shared.setState("9", account: accountId, key: "total:inbox")
        var model = MessageListModel(app: app, accountId: accountId, mailbox: inbox)
        await model.initialLoad(sync: false)
        XCTAssertTrue(model.canLoadMore)

        try await MailStore.shared.setState("done", account: accountId, key: "backfill:inbox")
        model = MessageListModel(app: app, accountId: accountId, mailbox: inbox)
        await model.initialLoad(sync: false)
        XCTAssertFalse(model.canLoadMore)
    }

    func testFilterFindsMatchesBeyondTheLoadedPage() async throws {
        try await store((0..<120).map { mail("m\($0)", in: ["inbox"], age: Double($0), seen: $0 != 110) })
        let model = MessageListModel(app: app, accountId: accountId, mailbox: inbox)
        await model.initialLoad(sync: false)
        model.filterActive = true
        XCTAssertTrue(model.displayed.isEmpty)
        for _ in 0..<100 where model.displayed.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(model.displayed.map(\.email.id), ["m110"])
    }
}
