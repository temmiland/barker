import XCTest
@testable import Barker

/// The bundled Python JMAP mock (`MockServer/`), for tests that need a real HTTP
/// round trip. `scripts/test.sh` starts it and passes its address as
/// `TEST_RUNNER_BARKER_MOCK_JMAP`, which reaches the test process as
/// `BARKER_MOCK_JMAP`. Without it these tests are skipped, never silently passed.
///
/// The mock keeps one global in-memory state for the whole run, so every test creates
/// the mail it works on instead of relying on fixtures another test may have changed.
enum MockJMAPServer {
    static let user = "demo@barker.app"
    static let password = "demo"

    static func host() throws -> String {
        guard let host = ProcessInfo.processInfo.environment["BARKER_MOCK_JMAP"], !host.isEmpty else {
            throw XCTSkip("Mock JMAP server not configured (run scripts/test.sh, or set TEST_RUNNER_BARKER_MOCK_JMAP=127.0.0.1:8099)")
        }
        return host
    }

    /// Once the mock is configured, a connection failure must fail the test.
    static func connectedClient() async throws -> JMAPClient {
        let client = JMAPClient(host: try host(), email: user, password: password)
        try await client.connect()
        return client
    }

    /// Creates a fresh mail in the given mailbox via `Email/set create` and returns its id.
    static func createEmail(
        _ client: JMAPClient, mailboxId: String, subject: String = "Test \(UUID().uuidString)",
        keywords: [String: Bool] = [:]
    ) async throws -> String {
        let accountId = try await client.connectedAccountId()
        let responses = try await client.call([
            ["Email/set", ["accountId": accountId, "create": ["t": [
                "mailboxIds": [mailboxId: true],
                "keywords": keywords,
                "from": [["name": "Test", "email": "test@example.com"]],
                "to": [["email": user]],
                "subject": subject,
                "bodyValues": ["b": ["value": "Body"]],
                "textBody": [["partId": "b", "type": "text/plain"]],
            ] as [String: Any]]] as [String: Any], "0"],
        ])
        let result = try client.response(responses, "Email/set")
        let created = try XCTUnwrap((result.args["created"] as? [String: Any])?["t"] as? [String: Any])
        return try XCTUnwrap(created["id"] as? String)
    }

    /// Makes the next `method` call whose arguments contain `match` answer with `respond`
    /// instead of its result. With `applied` the call still takes effect on the server.
    static func failNext(
        _ client: JMAPClient, method: String, match: String, applied: Bool = false,
        respond: [Any] = ["error", ["type": "serverUnavailable"]]
    ) async throws {
        let fault: [String: Any] = ["method": method, "match": match, "applied": applied, "respond": respond]
        _ = try client.response(try await client.call([["Debug/fault", fault, "0"]]), "Debug/fault")
    }

    static func inboxId(_ client: JMAPClient) async throws -> String {
        let boxes = try await client.fetchMailboxes()
        return try XCTUnwrap(boxes.first { $0.role == "inbox" }?.id)
    }
}

/// Proves the integration setup itself: session discovery, the accountId from
/// `primaryAccounts`, and a mailbox round trip against the mock.
final class MockJMAPServerSmokeTests: XCTestCase {
    func testConnectsAndListsMailboxes() async throws {
        let client = try await MockJMAPServer.connectedClient()
        XCTAssertEqual(client.accountId, "a1")
        let boxes = try await client.fetchMailboxes()
        XCTAssertTrue(boxes.contains { $0.role == "inbox" })
    }
}
