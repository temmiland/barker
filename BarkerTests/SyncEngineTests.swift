import os
import XCTest
@testable import Barker

/// Delta sync and the first complete read: what the server reports and what the user
/// changes in the meantime must neither get lost nor come back.
final class SyncEngineTests: XCTestCase {
    private var directory: URL!
    private var store: MailStore!
    private var sync: SyncEngine!
    private let accountId = "demo@barker.app|mock"

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncEngineTests-\(UUID().uuidString)", isDirectory: true)
        store = MailStore(directory: directory)
        sync = SyncEngine(store: store)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// A mailbox of its own with `count` mails, so other tests' mails don't matter.
    private func mailbox(with count: Int, _ client: JMAPClient) async throws -> (id: String, emailIds: [String]) {
        let id = try await client.createMailbox(name: "Sync \(UUID().uuidString)", parentId: nil).id
        let email: [String: Any] = [
            "mailboxIds": [id: true], "subject": "Test", "from": [["email": "test@example.com"]],
            "bodyValues": ["b": ["value": "Body"]], "textBody": [["partId": "b", "type": "text/plain"]],
        ]
        // All at once: one request per mail takes too long for this many.
        let create = Dictionary(uniqueKeysWithValues: (0..<count).map { ("m\($0)", email) })
        let jmapAccount = try await client.connectedAccountId()
        let responses = try await client.call([
            ["Email/set", ["accountId": jmapAccount, "create": create] as [String: Any], "0"],
        ])
        let result = try client.response(responses, "Email/set")
        let created = try XCTUnwrap(result.args["created"] as? [String: [String: Any]])
        return (id, try created.values.map { try XCTUnwrap($0["id"] as? String) })
    }

    private func cachedIds(_ mailboxId: String) async throws -> Set<String> {
        Set(try await store.envelopes(account: accountId, mailboxId: mailboxId, limit: 10_000).map(\.id))
    }

    private func serverIds(_ mailboxId: String, _ client: JMAPClient) async throws -> Set<String> {
        Set(try await client.queryEnvelopePage(mailboxId: mailboxId, position: 0, limit: 10_000).emails.map(\.id))
    }

    // MARK: - First read

    func testReadsAMailboxCompletely() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let box = try await mailbox(with: 130, client)

        await sync.loadMore(client: client, accountId: accountId, mailboxId: box.id)

        let cached = try await cachedIds(box.id)
        XCTAssertEqual(cached, Set(box.emailIds))
        let progress = try await store.state(account: accountId, key: MailStore.backfillKey(box.id))
        XCTAssertEqual(progress, "done")
        let total = try await store.state(account: accountId, key: "total:\(box.id)")
        XCTAssertNil(total, "the local count applies from now on")
    }

    /// Interrupted after the first page, and mails of that page are deleted before the next.
    private func assertNothingIsSkipped(deleting count: Int, line: UInt = #line) async throws {
        let client = try await MockJMAPServer.connectedClient()
        let box = try await mailbox(with: 200, client)
        let state = try await client.emailState()
        try await store.setState(state, account: accountId, key: "Email")
        let page = try await client.queryEnvelopePage(mailboxId: box.id, position: 0, limit: 100)
        let last = try XCTUnwrap(page.emails.last?.id)
        let stored = try await store.commitBackfillPage(
            page.emails, total: page.total, progress: "100 \(last)", account: accountId, mailboxId: box.id,
            ifEmailState: state, ifProgress: nil
        )
        XCTAssertTrue(stored, line: line)
        try await client.destroyEmails(ids: page.emails.prefix(count).map(\.id))

        await sync.loadMore(client: client, accountId: accountId, mailboxId: box.id)
        await sync.syncAccount(client: client, accountId: accountId)

        let (cached, server) = (try await cachedIds(box.id), try await serverIds(box.id, client))
        XCTAssertEqual(server.count, 200 - count, line: line)
        XCTAssertEqual(cached, server, line: line)
    }

    func testDeletionsDuringTheFirstReadSkipNothing() async throws {
        try await assertNothingIsSkipped(deleting: 20)
    }

    func testManyDeletionsDuringTheFirstReadSkipNothing() async throws {
        try await assertNothingIsSkipped(deleting: 80)
    }

    func testPageOvertakenByADeltaIsNotStored() async throws {
        let mail = Email(id: "m1", mailboxIds: ["box": true], keywords: [:])
        try await store.setState("s1", account: accountId, key: "Email")
        // The page was requested at s1; then a delta reports the mail as deleted.
        try await store.applyEmailChanges(upserted: [], removed: ["m1"], newState: "s2", account: accountId)

        let stored = try await store.commitBackfillPage(
            [mail], total: 1, progress: "done", account: accountId, mailboxId: "box",
            ifEmailState: "s1", ifProgress: nil
        )
        XCTAssertFalse(stored)
        let resynced = try await store.replaceEnvelopes(
            ids: ["m1"], with: [mail], account: accountId, ifEmailState: "s1"
        )
        XCTAssertFalse(resynced)
        let cached = try await store.envelope(account: accountId, id: "m1")
        XCTAssertNil(cached)
        let progress = try await store.state(account: accountId, key: MailStore.backfillKey("box"))
        XCTAssertNil(progress)
    }

    func testReadOvertakenByAResetStartsOver() async throws {
        let mail = Email(id: "m1", mailboxIds: ["box": true], keywords: [:])
        try await store.setState("s1", account: accountId, key: "Email")
        try await store.setState("50 m0", account: accountId, key: MailStore.backfillKey("box"))
        // Even if the state should come out the same: the first 50 mails are gone.
        let mailboxIds = try await store.resetEnvelopes(account: accountId, newState: "s1")
        XCTAssertEqual(mailboxIds, ["box"])

        let stored = try await store.commitBackfillPage(
            [mail], total: 51, progress: "done", account: accountId, mailboxId: "box",
            ifEmailState: "s1", ifProgress: "50 m0"
        )
        XCTAssertFalse(stored)
    }

    func testInitialStateDoesNotReplaceAnOlderOne() async throws {
        try await store.setInitialState("s1", account: accountId, key: "Email")
        try await store.setInitialState("s2", account: accountId, key: "Email")
        let state = try await store.state(account: accountId, key: "Email")
        XCTAssertEqual(state, "s1")
    }

    /// The server can't build a delta any more: lists that were complete offline are
    /// complete again afterwards, without having to be opened.
    func testUnusableStateReadsKnownMailboxesAgain() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let box = try await mailbox(with: 3, client)
        await sync.loadMore(client: client, accountId: accountId, mailboxId: box.id)
        try await store.setState("unknown", account: accountId, key: "Email")

        await sync.syncAccount(client: client, accountId: accountId)

        let key = MailStore.backfillKey(box.id)
        for _ in 0..<100 where try await store.state(account: accountId, key: key) != "done" {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let cached = try await cachedIds(box.id)
        XCTAssertEqual(cached, Set(box.emailIds))
    }

    /// The server may report mailbox changes in several steps (RFC 8620 §5.2).
    func testMailboxChangesAreReadToTheEnd() async throws {
        let server = try StubHTTPServer()
        try await server.start()
        defer { server.stop() }
        let host = server.host
        let calls = OSAllocatedUnfairLock(initialState: 0)
        server.answer { request in
            guard request.path == "/jmap" else {
                return .json([
                    "apiUrl": "http://\(host)/jmap", "downloadUrl": "http://\(host)/d",
                    "username": "a", "primaryAccounts": ["urn:ietf:params:jmap:mail": "a1"],
                ] as [String: Any])
            }
            let step = calls.withLock { $0 += 1; return $0 }
            guard step <= 2 else { return .json(["methodResponses": [Any]()]) }
            let changes: [String: Any] = [
                "oldState": "s\(step - 1)", "newState": "s\(step)", "hasMoreChanges": step == 1,
                "created": ["box\(step)"], "updated": [String](), "destroyed": [String](),
            ]
            let created: [String: Any] = ["list": [["id": "box\(step)", "name": "Box \(step)"]]]
            let updated: [String: Any] = ["list": [Any]()]
            return .json(["methodResponses": [
                ["Mailbox/changes", changes, "c"], ["Mailbox/get", created, "gc"], ["Mailbox/get", updated, "gu"],
            ] as [[Any]]])
        }
        let client = JMAPClient(host: host, email: "a@example.com", password: "x")
        try await store.setState("s0", account: accountId, key: "Mailbox")

        let boxes = await sync.syncAccount(client: client, accountId: accountId)

        XCTAssertEqual(Set((boxes ?? []).map(\.id)), ["box1", "box2"])
        let state = try await store.state(account: accountId, key: "Mailbox")
        XCTAssertEqual(state, "s2")
    }

    // MARK: - Changes not played back yet

    func testServerDataDoesNotUndoQueuedChanges() async throws {
        let ids = ["read", "moved", "destroyed"]
        let server = ids.map { Email(id: $0, mailboxIds: ["inbox": true], keywords: [:]) }
        try await store.upsertEnvelopes(server, account: accountId)
        try await store.applyAndEnqueue(.setKeyword("$seen", value: true), ids: ["read"], account: accountId)
        try await store.applyAndEnqueue(.move(toMailbox: "archive"), ids: ["moved"], account: accountId)
        try await store.applyAndEnqueue(.destroy, ids: ["destroyed"], account: accountId)

        // The server doesn't know about any of it yet.
        try await store.upsertEnvelopes(server, account: accountId)

        let read = try await store.envelope(account: accountId, id: "read")
        XCTAssertEqual(read?.isUnread, false)
        let inbox = try await cachedIds("inbox")
        XCTAssertEqual(inbox, ["read"])
        let archive = try await cachedIds("archive")
        XCTAssertEqual(archive, ["moved"])
        // Only for this account.
        try await store.upsertEnvelopes(server, account: "other")
        let other = try await store.envelopes(account: "other", mailboxId: "inbox", limit: 10)
        XCTAssertEqual(other.count, 3)
    }

    /// Moved on another device: the list it was in has to reload, too.
    func testMoveNotifiesTheMailboxTheMailLeft() async throws {
        try await store.upsertEnvelopes([Email(id: "m", mailboxIds: ["inbox": true])], account: accountId)
        let account = accountId
        let notified = expectation(forNotification: .mailStoreDidChange, object: nil) { note in
            guard let change = note.userInfo?["change"] as? MailStoreChange, change.accountId == account,
                  change.mailboxIds.contains("archive") else { return false }
            return change.affects(accountId: account, mailboxId: "inbox")
        }
        try await store.upsertEnvelopes([Email(id: "m", mailboxIds: ["archive": true])], account: accountId)
        await fulfillment(of: [notified], timeout: 5)
    }
}
