import XCTest
@testable import Barker

/// A mail server that swallows requests must not use up the notification extension's time.
final class PushTimeoutTests: XCTestCase {
    func testUnresponsiveAccountDoesNotHoldUpThePush() async throws {
        let server = try StallingServer()
        defer { server.stop() }
        let stalled = StoredAccount(host: try await server.start(), email: "a@example.com", password: "x")

        let start = Date()
        let work = await JMAPClient.processPush(
            badgeAccounts: [stalled], candidates: [stalled],
            badgeTimeout: .milliseconds(200), candidateTimeout: .milliseconds(400)
        )
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        // Not 0: that would clear a badge nobody has checked.
        XCTAssertNil(work.badge)
        XCTAssertTrue(work.checks.isEmpty)
        let unread = await JMAPClient.totalInboxUnread(accounts: [stalled], timeout: .milliseconds(200))
        XCTAssertNil(unread)
    }

    func testBadgeIsZeroWithoutNotifyingAccounts() async {
        let work = await JMAPClient.processPush(badgeAccounts: [], candidates: [])
        XCTAssertEqual(work.badge, 0)
        let unread = await JMAPClient.totalInboxUnread(accounts: [])
        XCTAssertEqual(unread, 0)
    }
}
