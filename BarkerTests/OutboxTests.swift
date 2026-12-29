import XCTest
@testable import Barker

/// Replaying offline changes (audit F2, F3, F11): a change the server refuses for good
/// must neither hold up the queue behind it nor leave the cache showing a state the
/// server doesn't have. A network failure, on the other hand, must keep everything
/// queued, in order.
final class OutboxTests: XCTestCase {
    private var directory: URL!
    private var store: MailStore!
    private var sync: SyncEngine!
    private let accountId = "demo@barker.app|mock"

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutboxTests-\(UUID().uuidString)", isDirectory: true)
        store = MailStore(directory: directory)
        sync = SyncEngine(store: store)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// Creates mails on the server and puts them into the local cache, as a sync would.
    private func cachedMails(_ count: Int, client: JMAPClient, mailboxId: String) async throws -> [String] {
        var ids: [String] = []
        for _ in 0..<count {
            ids.append(try await MockJMAPServer.createEmail(client, mailboxId: mailboxId))
        }
        try await store.upsertEnvelopes(try await client.fetchEnvelopes(ids: ids), account: accountId)
        return ids
    }

    /// What `MessageListModel` does for "mark as read" while offline.
    private func markReadOffline(_ id: String) async throws {
        try await store.applyAndEnqueue(.setKeyword("$seen", value: true), ids: [id], account: accountId)
    }

    /// A sync still in flight when its account is removed must not refill the cache.
    func testRemovedAccountIsNotWrittenToUntilAddedAgain() async throws {
        let email = Email(id: "local", mailboxIds: ["inbox": true], keywords: [:])
        try await store.upsertEnvelopes([email], account: accountId)
        store.beginRemoval(account: accountId)
        try await store.finishRemoval(account: accountId)

        do {
            try await store.upsertEnvelopes([email], account: accountId)
            XCTFail("late envelopes were stored")
        } catch is CancellationError {}
        do {
            try await store.setState("s1", account: accountId, key: "Email")
            XCTFail("late sync state was stored")
        } catch is CancellationError {}
        let late = try await store.envelope(account: accountId, id: email.id)
        XCTAssertNil(late)

        try await store.upsertEnvelopes([email], account: "other@barker.app|mock")
        try await store.readmit(account: accountId)
        try await store.upsertEnvelopes([email], account: accountId)
        let readded = try await store.envelope(account: accountId, id: email.id)
        XCTAssertNotNil(readded)
    }

    func testLocalChangeCommitsWithItsOutboxOperation() async throws {
        let email = Email(id: "local", mailboxIds: ["inbox": true], keywords: [:])
        try await store.upsertEnvelopes([email], account: accountId)

        try await store.applyAndEnqueue(.setKeyword("$seen", value: true), ids: [], account: accountId)
        let emptyCount = try await store.pendingOperationCount()
        let unchanged = try await store.envelope(account: accountId, id: email.id)
        XCTAssertEqual(emptyCount, 0)
        XCTAssertEqual(unchanged?.isUnread, true)

        try await markReadOffline(email.id)
        let updated = try await store.envelope(account: accountId, id: email.id)
        let pending = try await store.pendingOperations(account: accountId)
        let operation = try XCTUnwrap(pending.first)
        XCTAssertEqual(updated?.isUnread, false)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(operation.kind, .setKeyword)
        XCTAssertEqual(operation.emailIds, [email.id])
        XCTAssertEqual(operation.payload["keyword"] as? String, "$seen")
        XCTAssertEqual(operation.payload["value"] as? Bool, true)
    }

    func testOutboxInsertFailureRollsBackMailboxChange() async throws {
        let email = Email(id: "local", mailboxIds: ["inbox": true])
        try await store.upsertEnvelopes([email], account: accountId)
        let database = try SQLDatabase(path: directory.appendingPathComponent("mail.sqlite").path)
        try database.executeScript("""
            CREATE TRIGGER reject_outbox_insert BEFORE INSERT ON outbox
            BEGIN
                SELECT RAISE(FAIL, 'test outbox failure');
            END;
            """)

        do {
            try await store.applyAndEnqueue(.move(toMailbox: "trash", toTrash: true), ids: [email.id], account: accountId)
            XCTFail("Expected the outbox insert to fail")
        } catch SQLError.step(let message, _) {
            XCTAssertEqual(message, "test outbox failure")
        }

        let pending = try await store.pendingOperationCount()
        let cached = try await store.envelope(account: accountId, id: email.id)
        let inbox = try await store.envelopes(account: accountId, mailboxId: "inbox", limit: 10)
        let trash = try await store.envelopes(account: accountId, mailboxId: "trash", limit: 10)
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(cached?.mailboxIds, ["inbox": true])
        XCTAssertEqual(inbox.map(\.id), [email.id])
        XCTAssertTrue(trash.isEmpty)
    }

    func testRefusedChangeNoLongerBlocksTheQueue() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let inbox = try await MockJMAPServer.inboxId(client)
        let ids = try await cachedMails(2, client: client, mailboxId: inbox)
        let (gone, kept) = (ids[0], ids[1])
        try await markReadOffline(gone)
        try await markReadOffline(kept)
        // Meanwhile another device deletes the first mail for good.
        try await client.destroyEmails(ids: [gone])

        await sync.flushOutbox(client: client, accountId: accountId)

        // The refused change is dropped instead of holding up the one behind it ...
        let pending = try await store.pendingOperationCount()
        XCTAssertEqual(pending, 0)
        let status = try await client.emailStatus(ids: [kept])
        XCTAssertEqual(status[kept]?.seen, true)
        // ... and the cache follows the server: the deleted mail is gone locally too.
        let local = try await store.envelope(account: accountId, id: gone)
        XCTAssertNil(local)
    }

    func testRefusedMoveIsUndoneInTheCache() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let inbox = try await MockJMAPServer.inboxId(client)
        let id = try await cachedMails(1, client: client, mailboxId: inbox)[0]
        // Moved offline into a folder another device has deleted in the meantime.
        try await store.applyAndEnqueue(.move(toMailbox: "deleted-folder"), ids: [id], account: accountId)

        await sync.flushOutbox(client: client, accountId: accountId)

        let pending = try await store.pendingOperationCount()
        XCTAssertEqual(pending, 0)
        let local = try await store.envelope(account: accountId, id: id)
        XCTAssertEqual(local?.mailboxIds, [inbox: true], "the cache must show where the mail really is")
        let listed = try await store.envelopes(account: accountId, mailboxId: inbox, limit: 500)
        XCTAssertTrue(listed.contains { $0.id == id })
    }

    func testFinishedCrossAccountMoveWhoseSourceIsAlreadyGoneCompletes() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let inbox = try await MockJMAPServer.inboxId(client)
        let source = try await cachedMails(1, client: client, mailboxId: inbox)[0]
        // The copy already landed in the target account (resume marker set); only
        // removing the source is left - and another device has already deleted it.
        try await store.enqueue(kind: .copyToAccount, emailIds: [source], payload: [
            "targetAccountId": "other", "targetMailboxId": "x", "blobId": "b",
            "importedEmailId": "copy-1",
        ], account: accountId)
        try await client.destroyEmails(ids: [source])

        await sync.flushOutbox(client: client, accountId: accountId)

        let pending = try await store.pendingOperationCount()
        XCTAssertEqual(pending, 0)
        let duplicates = try await store.duplicatePendingCount()
        XCTAssertEqual(duplicates, 0)
        let local = try await store.envelope(account: accountId, id: source)
        XCTAssertNil(local)
    }

    func testNetworkFailureKeepsEverythingQueuedInOrder() async throws {
        // Nothing listens on the discard port: every request fails at the transport.
        let offline = JMAPClient(host: "127.0.0.1:9", email: MockJMAPServer.user, password: MockJMAPServer.password)
        try await store.enqueue(kind: .setKeyword, emailIds: ["a"], payload: ["keyword": "$seen", "value": true], account: accountId)
        try await store.enqueue(kind: .setKeyword, emailIds: ["b"], payload: ["keyword": "$seen", "value": true], account: accountId)

        let flushed = await sync.flushOutbox(client: offline, accountId: accountId)

        XCTAssertEqual(flushed, 0)
        let operations = try await store.pendingOperations(account: accountId)
        XCTAssertEqual(operations.map(\.emailIds), [["a"], ["b"]])
        XCTAssertEqual(operations.first?.attempts, 1)
        XCTAssertEqual(operations.last?.attempts, 0, "the queue stops at the first transient failure")
    }

    func testTemporaryServerErrorKeepsEverythingQueuedInOrder() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let inbox = try await MockJMAPServer.inboxId(client)
        let ids = try await cachedMails(2, client: client, mailboxId: inbox)
        try await store.applyAndEnqueue(.destroy, ids: [ids[0]], account: accountId)
        try await markReadOffline(ids[1])
        try await MockJMAPServer.failNext(client, method: "Email/set", match: ids[0])

        let flushed = await sync.flushOutbox(client: client, accountId: accountId)

        XCTAssertEqual(flushed, 0)
        let operations = try await store.pendingOperations(account: accountId)
        XCTAssertEqual(operations.map(\.emailIds), [[ids[0]], [ids[1]]])

        // The server is back: both changes arrive.
        let retried = await sync.flushOutbox(client: client, accountId: accountId)
        XCTAssertEqual(retried, 2)
        let remaining = try await client.fetchEnvelopes(ids: ids)
        XCTAssertEqual(remaining.map(\.id), [ids[1]])
        XCTAssertEqual(remaining.first?.isUnread, false)
    }

    func testOneTemporarilyRejectedMailKeepsTheChangeQueued() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let inbox = try await MockJMAPServer.inboxId(client)
        let ids = try await cachedMails(3, client: client, mailboxId: inbox)
        try await store.applyAndEnqueue(.setKeyword("$seen", value: true), ids: ids, account: accountId)
        try await MockJMAPServer.failNext(client, method: "Email/set", match: ids[0], respond: [
            "Email/set", ["notUpdated": [
                ids[0]: ["type": "forbidden"], ids[1]: ["type": "rateLimit"], ids[2]: ["type": "forbidden"],
            ]],
        ])

        await sync.flushOutbox(client: client, accountId: accountId)
        let queued = try await store.pendingOperationCount()
        XCTAssertEqual(queued, 1)

        await sync.flushOutbox(client: client, accountId: accountId)
        let pending = try await store.pendingOperationCount()
        XCTAssertEqual(pending, 0)
        let status = try await client.emailStatus(ids: ids)
        XCTAssertTrue(ids.allSatisfy { status[$0]?.seen == true })
    }

    // MARK: - Moving to another account

    private struct CrossAccountMove {
        let client: JMAPClient
        let source: String
        let targetMailbox: String
    }

    /// Queues the move of a fresh mail. The mock has a single account, so the "other"
    /// account is the same one, told apart by a mailbox of its own.
    private func queuedCrossAccountMove() async throws -> CrossAccountMove {
        let client = try await MockJMAPServer.connectedClient()
        let inbox = try await MockJMAPServer.inboxId(client)
        let target = try await client.createMailbox(name: "Target \(UUID().uuidString)", parentId: nil).id
        let raw = Data("From: test@example.com\r\nSubject: Move \(UUID().uuidString)\r\n\r\nBody\r\n".utf8)
        let blobId = try await client.uploadBlob(raw, type: "message/rfc822")
        let jmapAccount = try await client.connectedAccountId()
        let email: [String: Any] = ["blobId": blobId, "mailboxIds": [inbox: true]]
        let responses = try await client.call([
            ["Email/import", ["accountId": jmapAccount, "emails": ["1": email]] as [String: Any], "0"],
        ])
        let result = try client.response(responses, "Email/import")
        let created = try XCTUnwrap((result.args["created"] as? [String: Any])?["1"] as? [String: Any])
        let source = try XCTUnwrap(created["id"] as? String)
        try await store.upsertEnvelopes(try await client.fetchEnvelopes(ids: [source]), account: accountId)
        try await store.enqueue(kind: .copyToAccount, emailIds: [source], payload: [
            "targetAccountId": "other", "targetMailboxId": target, "blobId": blobId,
        ], account: accountId)
        return CrossAccountMove(client: client, source: source, targetMailbox: target)
    }

    private func flush(_ move: CrossAccountMove) async {
        await sync.flushOutbox(client: move.client, accountId: accountId, clients: ["other": move.client])
    }

    /// Makes every attempt to save this marker in an outbox entry fail.
    private func rejectSaving(marker: String) throws {
        let database = try SQLDatabase(path: directory.appendingPathComponent("mail.sqlite").path)
        try database.executeScript("""
            CREATE TRIGGER reject_marker BEFORE UPDATE OF payload ON outbox
            WHEN NEW.payload LIKE '%\(marker)%'
            BEGIN
                SELECT RAISE(FAIL, 'test marker failure');
            END;
            """)
    }

    private func assertMovedOnce(_ move: CrossAccountMove, file: StaticString = #filePath, line: UInt = #line) async throws {
        let pending = try await store.pendingOperationCount()
        XCTAssertEqual(pending, 0, file: file, line: line)
        let copies = try await move.client.queryEnvelopePage(mailboxId: move.targetMailbox, position: 0, limit: 10)
        XCTAssertEqual(copies.emails.count, 1, "exactly one copy in the target", file: file, line: line)
        let source = try await move.client.fetchEnvelopes(ids: [move.source])
        XCTAssertTrue(source.isEmpty, "the source is removed", file: file, line: line)
    }

    func testCrossAccountMoveImportsOnceWhenTheCopysIdCannotBeSaved() async throws {
        let move = try await queuedCrossAccountMove()
        try rejectSaving(marker: "importedEmailId")
        try await MockJMAPServer.failNext(move.client, method: "Email/set", match: move.source)

        await flush(move)
        let pending = try await store.pendingOperationCount()
        XCTAssertEqual(pending, 1, "removing the source failed temporarily")

        await flush(move)
        try await assertMovedOnce(move)
    }

    func testCrossAccountMoveImportsOnceWhenTheImportsAnswerIsLost() async throws {
        let move = try await queuedCrossAccountMove()
        try await MockJMAPServer.failNext(move.client, method: "Email/import", match: move.targetMailbox, applied: true)

        await flush(move)
        let source = try await move.client.fetchEnvelopes(ids: [move.source])
        XCTAssertEqual(source.count, 1, "the source stays until the copy is confirmed")

        await flush(move)
        try await assertMovedOnce(move)
    }

    func testCrossAccountMoveDoesNotImportWhenItCannotBeRecorded() async throws {
        let move = try await queuedCrossAccountMove()
        try rejectSaving(marker: "importStarted")

        await flush(move)

        let pending = try await store.pendingOperationCount()
        XCTAssertEqual(pending, 1)
        let copies = try await move.client.queryEnvelopePage(mailboxId: move.targetMailbox, position: 0, limit: 10)
        XCTAssertTrue(copies.emails.isEmpty)
        let source = try await move.client.fetchEnvelopes(ids: [move.source])
        XCTAssertEqual(source.count, 1)
    }

    /// The mail to move was deleted on another device: downloading it answers 404, which
    /// must not hold up everything queued behind it.
    func testCrossAccountMoveOfADeletedMailDoesNotBlockTheQueue() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let inbox = try await MockJMAPServer.inboxId(client)
        let ids = try await cachedMails(2, client: client, mailboxId: inbox)
        try await store.enqueue(kind: .copyToAccount, emailIds: [ids[0]], payload: [
            "targetAccountId": "other", "targetMailboxId": inbox, "blobId": "gone-\(UUID().uuidString)",
        ], account: accountId)
        try await markReadOffline(ids[1])

        // As long as the mail exists, the 404 may be a passing fault.
        await sync.flushOutbox(client: client, accountId: accountId, clients: ["other": client])
        let waiting = try await store.pendingOperationCount()
        XCTAssertEqual(waiting, 2)

        try await client.destroyEmails(ids: [ids[0]])
        await sync.flushOutbox(client: client, accountId: accountId, clients: ["other": client])
        let pending = try await store.pendingOperationCount()
        XCTAssertEqual(pending, 0)
        let status = try await client.emailStatus(ids: [ids[1]])
        XCTAssertEqual(status[ids[1]]?.seen, true)
        let local = try await store.envelope(account: accountId, id: ids[0])
        XCTAssertNil(local)
    }

    /// Two actions in quick succession: the second one's flush finds the first still running.
    func testChangeQueuedDuringAFlushIsPlayedBackToo() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let inbox = try await MockJMAPServer.inboxId(client)
        let ids = try await cachedMails(12, client: client, mailboxId: inbox)
        for id in ids.dropLast() { try await markReadOffline(id) }

        let (sync, accountId) = (sync!, accountId)
        let first = Task { await sync.flushOutbox(client: client, accountId: accountId) }
        // Until the first flush has started playing back.
        while try await store.pendingOperationCount() == ids.count - 1 { await Task.yield() }
        try await markReadOffline(ids[ids.count - 1])
        await sync.flushOutbox(client: client, accountId: accountId)
        _ = await first.value

        let pending = try await store.pendingOperationCount()
        XCTAssertEqual(pending, 0)
    }

    /// More mails than one `Email/set` has to accept, one of them already deleted elsewhere.
    func testLargeChangeIsSentInPortions() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let inbox = try await MockJMAPServer.inboxId(client)
        let ids = try await cachedMails(2, client: client, mailboxId: inbox)
        let gone = (0..<SyncEngine.setChunkSize).map { "gone-\($0)" }
        try await store.applyAndEnqueue(
            .setKeyword("$seen", value: true), ids: [ids[0]] + gone + [ids[1]], account: accountId
        )
        await sync.flushOutbox(client: client, accountId: accountId)

        let status = try await client.emailStatus(ids: ids)
        XCTAssertEqual(status[ids[0]]?.seen, true)
        XCTAssertEqual(status[ids[1]]?.seen, true, "the refused portion must not hold up the next")
        let pending = try await store.pendingOperationCount()
        XCTAssertEqual(pending, 0)
    }

    func testConcurrencyLimitIsNotAMalformedRequest() {
        func exceeds(_ body: String, status: Int = 400) -> Bool {
            JMAPClient.exceedsConcurrencyLimit(status: status, body: Data(body.utf8))
        }
        XCTAssertTrue(exceeds(#"{"type":"urn:ietf:params:jmap:error:limit","limit":"maxConcurrentRequests"}"#))
        XCTAssertFalse(exceeds(#"{"type":"urn:ietf:params:jmap:error:limit","limit":"maxSizeRequest"}"#))
        XCTAssertFalse(exceeds(#"{"type":"urn:ietf:params:jmap:error:notRequest"}"#))
        XCTAssertFalse(exceeds("Bad Request"))
    }

    func testErrorClassification() {
        XCTAssertTrue(JMAPError.method(type: "notFound", description: nil).isPermanent)
        XCTAssertTrue(JMAPError.method(type: "serverFail", description: nil).isPermanent, "RFC 8620: expected to fail again")
        XCTAssertFalse(JMAPError.method(type: "serverUnavailable", description: nil).isPermanent)
        XCTAssertFalse(JMAPError.method(type: "rateLimit", description: nil).isPermanent)
        XCTAssertTrue(JMAPError.http(400).isPermanent)
        XCTAssertTrue(JMAPError.http(413).isPermanent)
        XCTAssertFalse(JMAPError.http(404).isPermanent, "may be the proxy, not the request")
        XCTAssertFalse(JMAPError.http(429).isPermanent)
        XCTAssertFalse(JMAPError.http(503).isPermanent)
        XCTAssertFalse(JMAPError.unauthorized.isPermanent)
        XCTAssertFalse(JMAPError.invalid("x").isPermanent)
    }
}
