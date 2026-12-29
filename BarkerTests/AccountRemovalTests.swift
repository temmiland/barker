import XCTest
@testable import Barker

/// Removing an account has to delete its local mails even if the app ends in between or the
/// deletion fails - and catching up on it must never hit the data of an account that has been
/// added again. A second `MailStore` on the same directory stands in for the next launch.
final class AccountRemovalTests: XCTestCase {
    private var directory: URL!
    private var store: MailStore!
    private let removed = "gone@barker.app|mock"
    private let kept = "kept@barker.app|mock"

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccountRemovalTests-\(UUID().uuidString)", isDirectory: true)
        store = MailStore(directory: directory)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func email(_ id: String) -> Email {
        Email(id: id, mailboxIds: ["inbox": true], keywords: [:])
    }

    /// One mail with body, one attachment, one sync state and one queued change.
    @discardableResult
    private func fill(_ account: String, in store: MailStore) async throws -> URL {
        try await store.upsertEnvelopes([email("mail")], account: account)
        try await store.storeBody(email("mail"), account: account)
        try await store.setState("s1", account: account, key: "Email")
        try await store.applyAndEnqueue(.setKeyword("$seen", value: true), ids: ["mail"], account: account)
        return try await store.storeBlob(
            Data("secret".utf8), account: account, blobId: "blob", name: "note.txt", type: "text/plain"
        )
    }

    private func assertEmpty(_ account: String, in store: MailStore, line: UInt = #line) async throws {
        let envelope = try await store.envelope(account: account, id: "mail")
        let hasBody = try await store.hasBody(account: account, id: "mail")
        let state = try await store.state(account: account, key: "Email")
        let operations = try await store.pendingOperations(account: account)
        let blob = try await store.blobURL(account: account, blobId: "blob")
        XCTAssertNil(envelope, line: line)
        XCTAssertFalse(hasBody, line: line)
        XCTAssertNil(state, line: line)
        XCTAssertTrue(operations.isEmpty, line: line)
        XCTAssertNil(blob, line: line)
    }

    /// Makes the attachment undeletable by write-protecting the directory it lies in.
    private func setDeletable(_ deletable: Bool, _ attachment: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: deletable ? 0o700 : 0o500],
            ofItemAtPath: attachment.deletingLastPathComponent().path
        )
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func testInterruptedRemovalIsFinishedAtTheNextLaunch() async throws {
        let attachment = try await fill(removed, in: store)
        let otherAttachment = try await fill(kept, in: store)
        // The app ends before the deletion got to run.
        store.beginRemoval(account: removed)

        let next = MailStore(directory: directory)
        XCTAssertEqual(next.pendingRemovals(), [removed])
        await next.finishPendingRemovals(configured: [kept])

        XCTAssertEqual(next.pendingRemovals(), [])
        try await assertEmpty(removed, in: next)
        XCTAssertFalse(exists(attachment))
        let other = try await next.envelope(account: kept, id: "mail")
        XCTAssertNotNil(other)
        XCTAssertTrue(exists(otherAttachment))
    }

    func testFailedDatabaseDeletionIsTriedAgain() async throws {
        try await fill(removed, in: store)
        let database = try SQLDatabase(path: directory.appendingPathComponent("mail.sqlite").path)
        try database.executeScript("""
            CREATE TRIGGER reject_delete BEFORE DELETE ON envelope
            BEGIN
                SELECT RAISE(FAIL, 'test delete failure');
            END;
            """)
        store.beginRemoval(account: removed)
        do {
            try await store.finishRemoval(account: removed)
            XCTFail("Expected the deletion to fail")
        } catch SQLError.step(_, _) {}
        XCTAssertEqual(store.pendingRemovals(), [removed])

        // While the old data can't be deleted, the account can't come back on top of it.
        do {
            try await store.readmit(account: removed)
            XCTFail("Expected the account to stay refused")
        } catch SQLError.step(_, _) {}
        do {
            try await store.upsertEnvelopes([email("new")], account: removed)
            XCTFail("Expected the write to be refused")
        } catch is CancellationError {}

        try database.executeScript("DROP TRIGGER reject_delete;")
        let next = MailStore(directory: directory)
        await next.finishPendingRemovals()
        XCTAssertEqual(next.pendingRemovals(), [])
        try await assertEmpty(removed, in: next)
    }

    func testAttachmentStaysListedUntilItsFileIsGone() async throws {
        let attachment = try await fill(removed, in: store)
        try setDeletable(false, attachment)
        defer { try? setDeletable(true, attachment) }
        store.beginRemoval(account: removed)
        do {
            try await store.finishRemoval(account: removed)
            XCTFail("Expected the attachment to be reported")
        } catch MailStore.RemovalError.attachmentsLeft {}

        // Everything else is gone, the attachment is still on record.
        let envelope = try await store.envelope(account: removed, id: "mail")
        XCTAssertNil(envelope)
        let usage = try await store.usage()
        XCTAssertEqual(usage.blobBytes, 6)
        XCTAssertTrue(exists(attachment))
        XCTAssertEqual(store.pendingRemovals(), [removed])

        try setDeletable(true, attachment)
        await store.finishPendingRemovals()
        XCTAssertFalse(exists(attachment))
        XCTAssertEqual(store.pendingRemovals(), [])
        try await assertEmpty(removed, in: store)
    }

    func testEmptyingTheCacheKeepsUndeletedAttachmentsListed() async throws {
        let attachment = try await fill(kept, in: store)
        try setDeletable(false, attachment)
        defer { try? setDeletable(true, attachment) }

        try await store.clearContentCache()
        try await store.enforceBudget(bodyBytes: 0, blobBytes: 0)
        let listed = try await store.usage()
        XCTAssertEqual(listed.blobBytes, 6)

        try setDeletable(true, attachment)
        try await store.enforceBudget(bodyBytes: 0, blobBytes: 0)
        let emptied = try await store.usage()
        XCTAssertEqual(emptied.blobBytes, 0)
        XCTAssertFalse(exists(attachment))
    }

    func testAccountAddedAgainKeepsItsNewData() async throws {
        let oldAttachment = try await fill(removed, in: store)
        store.beginRemoval(account: removed)

        // Next launch: the account is added again before the deletion was caught up on.
        let next = MailStore(directory: directory)
        do {
            try await next.upsertEnvelopes([email("new")], account: removed)
            XCTFail("Expected writes to be refused until the account is readmitted")
        } catch is CancellationError {}
        try await next.readmit(account: removed)
        try await assertEmpty(removed, in: next)
        XCTAssertFalse(exists(oldAttachment))
        try await next.upsertEnvelopes([email("new")], account: removed)

        // Neither a late attempt nor another launch touches the new data.
        try await next.finishRemoval(account: removed)
        await next.finishPendingRemovals()
        let later = MailStore(directory: directory)
        await later.finishPendingRemovals(configured: [removed])
        let new = try await later.envelope(account: removed, id: "new")
        XCTAssertNotNil(new)
    }

    /// Removed here, then added again on another device: iCloud brings it back.
    func testConfiguredAccountIsReadmittedAtLaunch() async throws {
        try await fill(removed, in: store)
        store.beginRemoval(account: removed)

        let next = MailStore(directory: directory)
        // Housekeeping can get there first. The account must be usable all the same.
        await next.finishPendingRemovals()
        await next.finishPendingRemovals(configured: [removed])
        try await assertEmpty(removed, in: next)
        try await next.upsertEnvelopes([email("new")], account: removed)
        let new = try await next.envelope(account: removed, id: "new")
        XCTAssertNotNil(new)
    }

    // MARK: - Removed on another device

    /// One launch, `day` days after the first, with these accounts in the synced list.
    private func launch(day: Double, configured: Set<String>) async throws -> MailStore {
        let next = MailStore(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000 + day * 24 * 60 * 60)
        try await next.markAbandonedAccounts(configured: configured, now: now)
        await next.finishPendingRemovals(configured: configured)
        return next
    }

    private func assertStillThere(_ account: String, in store: MailStore, line: UInt = #line) async throws {
        let envelope = try await store.envelope(account: account, id: "mail")
        let operations = try await store.pendingOperations(account: account)
        XCTAssertNotNil(envelope, line: line)
        XCTAssertEqual(operations.count, 1, line: line)
    }

    func testAccountRemovedElsewhereIsDeletedAfterALongAbsence() async throws {
        let attachment = try await fill(removed, in: store)
        try await fill(kept, in: store)
        for day in [0.0, 5, 13] {
            let next = try await launch(day: day, configured: [kept])
            try await assertStillThere(removed, in: next)
        }
        let last = try await launch(day: 14, configured: [kept])
        try await assertEmpty(removed, in: last)
        XCTAssertFalse(exists(attachment))
        XCTAssertEqual(last.pendingRemovals(), [])
        try await assertStillThere(kept, in: last)
    }

    /// An outdated list at a few launches far apart must not add up to a removal.
    func testAccountListedInBetweenIsKept() async throws {
        try await fill(removed, in: store)
        try await fill(kept, in: store)
        _ = try await launch(day: 0, configured: [kept])
        let second = try await launch(day: 30, configured: [kept])
        try await assertStillThere(removed, in: second)
        _ = try await launch(day: 31, configured: [kept, removed])
        for day in [60.0, 61, 62] {
            let next = try await launch(day: day, configured: [kept])
            try await assertStillThere(removed, in: next)
        }
    }

    func testEmptyAccountListRemovesNothing() async throws {
        try await fill(removed, in: store)
        for day in [0.0, 30, 60, 90] {
            let next = try await launch(day: day, configured: [])
            try await assertStillThere(removed, in: next)
        }
        // Nor do those launches count towards a later removal.
        for day in [120.0, 121] {
            let next = try await launch(day: day, configured: [kept])
            try await assertStillThere(removed, in: next)
        }
    }

    func testFilesWithoutARowAreDeleted() async throws {
        let attachment = try await fill(kept, in: store)
        let stray = directory.appendingPathComponent("Blobs/123-stray", isDirectory: true)
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: stray.appendingPathComponent("note.txt"))

        let allGone = try await store.removeUnlistedBlobs()
        XCTAssertTrue(allGone)
        XCTAssertFalse(exists(stray))
        XCTAssertTrue(exists(attachment))
    }

    /// The marker has to be on disk when `removeAccount` returns, not at some later point.
    @MainActor
    func testRemovingAnAccountMarksItBeforeReturning() {
        let id = "marker-\(UUID().uuidString)@barker.app|mock"
        let app = AppState()
        app.accounts = [
            AppState.AccountSession(
                id: id,
                stored: StoredAccount(host: "127.0.0.1:9", email: id, password: "x"),
                client: JMAPClient(host: "127.0.0.1:9", email: id, password: "x")
            ),
        ]
        app.removeAccount(id: id)
        XCTAssertTrue(MailStore.shared.pendingRemovals().contains(id))
    }
}
