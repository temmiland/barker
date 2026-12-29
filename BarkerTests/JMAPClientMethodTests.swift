import os
import XCTest
@testable import Barker

/// How `JMAPClient` deals with limits, partial failures and server-adjusted values.
final class JMAPClientMethodTests: XCTestCase {
    /// More mails than `maxObjectsInSet` in one selection: the server refuses such a call
    /// as a whole, and a mail it rejects must not keep the others from being changed.
    func testLargeSelectionIsSplitAndAppliedDespiteRejections() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let inbox = try await MockJMAPServer.inboxId(client)
        let emailId = try await MockJMAPServer.createEmail(client, mailboxId: inbox)
        let ids = (0..<600).map { "gone-\($0)" } + [emailId]

        for change in [
            { try await client.updateEmails(ids: ids, patch: ["keywords/$flagged": true]) },
            { try await client.destroyEmails(ids: ids) },
        ] as [() async throws -> Void] {
            do {
                try await change()
                XCTFail("600 mails don't exist")
            } catch let error as JMAPError {
                XCTAssertEqual(error.methodErrorType, "notFound")
            }
            let status = try await client.fetchEnvelopes(ids: [emailId]).first
            if let status { XCTAssertEqual(status.keywords?["$flagged"], true) }
        }
        let left = try await client.fetchEnvelopes(ids: [emailId])
        XCTAssertTrue(left.isEmpty)
    }

    /// The caller remembers the new state, so changes whose mailboxes didn't arrive would
    /// be lost for good.
    func testMailboxChangesFailWhenTheMailboxesAreMissing() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let before = try await client.fetchMailboxesWithState()
        let state = try XCTUnwrap(before.state)
        let box = try await client.createMailbox(name: "Test \(UUID().uuidString)", parentId: nil)
        addTeardownBlock { try await client.deleteMailbox(id: box.id) }

        try await MockJMAPServer.failNext(client, method: "Mailbox/get", match: "/created")
        do {
            _ = try await client.mailboxChanges(since: state)
            XCTFail("The created mailbox is missing")
        } catch let error as JMAPError {
            XCTAssertEqual(error.methodErrorType, "serverUnavailable")
        }
        let (_, upserted) = try await client.mailboxChanges(since: state)
        XCTAssertTrue(upserted.contains { $0.id == box.id })
    }

    /// The server may grant less time than asked for (RFC 8620 §7.2.2).
    func testRenewingASubscriptionReturnsWhatTheServerGranted() async throws {
        let server = try StubHTTPServer()
        try await server.start()
        defer { server.stop() }
        let host = server.host
        let updated = OSAllocatedUnfairLock<[String: String]?>(initialState: ["expires": "2030-01-02T00:00:00Z"])
        server.answer { request in
            guard request.path == "/jmap" else {
                return .json([
                    "apiUrl": "http://\(host)/jmap", "downloadUrl": "http://\(host)/d",
                    "username": "a", "primaryAccounts": ["urn:ietf:params:jmap:mail": "a1"],
                ] as [String: Any])
            }
            let change: Any = updated.withLock { $0 } ?? NSNull()
            return .json(["methodResponses": [["PushSubscription/set", ["updated": ["p1": change]], "0"] as [Any]]])
        }
        let client = JMAPClient(host: host, email: "a@example.com", password: "x")
        let asked = try XCTUnwrap(JMAPClient.date(from: "2030-01-08T00:00:00Z"))
        let shortened = try await client.renewPushSubscription(id: "p1", expires: asked)
        XCTAssertEqual(shortened, JMAPClient.date(from: "2030-01-02T00:00:00Z"))

        updated.withLock { $0 = nil }
        let unchanged = try await client.renewPushSubscription(id: "p1", expires: asked)
        XCTAssertEqual(unchanged, asked)
    }

    func testDatesWithFractionalSeconds() {
        XCTAssertEqual(JMAPClient.date(from: "1970-01-01T00:00:01Z"), Date(timeIntervalSince1970: 1))
        XCTAssertEqual(JMAPClient.date(from: "1970-01-01T00:00:01.500Z"), Date(timeIntervalSince1970: 1.5))
    }
}
