import UserNotifications
import XCTest
@testable import Barker

/// Which accounts a push or a delivered notification is about.
final class NotificationAccountTests: XCTestCase {
    private func account(_ email: String, host: String, accountId: String?, notifies: Bool? = nil) -> StoredAccount {
        StoredAccount(host: host, email: email, password: "x", notificationsEnabled: notifies, accountId: accountId)
    }

    /// As delivered before `NotificationTag.accountKey` existed.
    private func oldTag(accountId: String?) throws -> NotificationTag {
        var userInfo: [AnyHashable: Any] = ["emailId": "m1"]
        userInfo["accountId"] = accountId
        return try XCTUnwrap(NotificationTag(userInfo: userInfo))
    }

    func testTagSurvivesTheNotificationAndNamesOneOfTwoServersWithTheSameIds() throws {
        let a = account("me@example.com", host: "one.example", accountId: "a1")
        let b = account("me@example.com", host: "two.example", accountId: "a1")
        let content = UNMutableNotificationContent()
        content.userInfo["changedAccounts"] = ["a1"]
        NotificationTag(emailId: "m1", account: b).write(to: content)

        let tag = try XCTUnwrap(NotificationTag(userInfo: content.userInfo))
        XCTAssertEqual(tag, NotificationTag(emailId: "m1", account: b))
        XCTAssertFalse(tag.belongs(to: a))
        XCTAssertTrue(tag.belongs(to: b))
        XCTAssertEqual(JMAPClient.notificationAccounts(tag: tag, changedAccountIds: ["a1"], in: [a, b]), [b])
        // Removed since: no other account's mail in its place.
        XCTAssertEqual(JMAPClient.notificationAccounts(tag: tag, changedAccountIds: ["a1"], in: [a]), [])
    }

    func testTagWorksBeforeTheJMAPAccountIdIsKnown() throws {
        let unknown = account("a@one.example", host: "one.example", accountId: nil)
        let content = UNMutableNotificationContent()
        NotificationTag(emailId: "m1", account: unknown).write(to: content)
        XCTAssertTrue(try XCTUnwrap(NotificationTag(userInfo: content.userInfo)).belongs(to: unknown))
        // An old tag without an account matches nobody, not every account without an id.
        XCTAssertFalse(try oldTag(accountId: nil).belongs(to: unknown))
    }

    func testOldTagMatchesByJMAPAccountId() throws {
        let a = account("a@one.example", host: "one.example", accountId: "a1")
        let b = account("b@one.example", host: "one.example", accountId: "b7")
        let c = account("c@two.example", host: "two.example", accountId: "a1")
        // The push named b7, but the notification is about a mail of an "a1" account.
        XCTAssertEqual(
            JMAPClient.notificationAccounts(tag: try oldTag(accountId: "a1"), changedAccountIds: ["b7"], in: [a, b, c]),
            [a, c]
        )
    }

    func testOldTagWithoutAKnownAccountFallsBackToThePushCandidates() throws {
        let a = account("a@one.example", host: "one.example", accountId: "a1")
        let b = account("b@one.example", host: "one.example", accountId: "b7")
        XCTAssertEqual(
            JMAPClient.notificationAccounts(tag: try oldTag(accountId: nil), changedAccountIds: ["b7"], in: [a, b]), [b]
        )
        XCTAssertEqual(
            JMAPClient.notificationAccounts(tag: try oldTag(accountId: "gone"), changedAccountIds: ["a1"], in: [a, b]), [a]
        )
    }

    func testAccountsWithNotificationsOffAreNeverCandidates() {
        let off = account("a@one.example", host: "one.example", accountId: "a1", notifies: false)
        let on = account("b@one.example", host: "one.example", accountId: "b7")
        let sameId = account("c@two.example", host: "two.example", accountId: "a1", notifies: true)
        // Nor does another account step in for the one the push named.
        XCTAssertEqual(JMAPClient.candidateAccounts(from: [off, on], changedAccountIds: ["a1"]), [])
        XCTAssertEqual(JMAPClient.candidateAccounts(from: [off, on, sameId], changedAccountIds: ["a1"]), [sameId])
        XCTAssertEqual(JMAPClient.candidateAccounts(from: [off, on], changedAccountIds: nil), [on])
        XCTAssertEqual(JMAPClient.candidateAccounts(from: [off, on], changedAccountIds: ["unknown"]), [on])
    }
}
