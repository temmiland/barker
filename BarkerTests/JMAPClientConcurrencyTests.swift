import XCTest
@testable import Barker

/// One `JMAPClient` per account is shared by everything that talks to that account at
/// once - the EventSource stream, the refresh task group, the open list, the reading
/// pane (audit F5). Its session state must hold up under concurrent first use. Run with
/// Thread Sanitizer (`scripts/test.sh --tsan`) to see races, not just wrong results.
final class JMAPClientConcurrencyTests: XCTestCase {
    func testConcurrentFirstCallsShareOneConsistentSession() async throws {
        let host = try MockJMAPServer.host()
        _ = try await MockJMAPServer.connectedClient() // skips when the mock is down
        let client = JMAPClient(host: host, email: MockJMAPServer.user, password: MockJMAPServer.password)

        let accountIds = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<20 {
                group.addTask {
                    if index.isMultiple(of: 2) {
                        _ = try await client.fetchMailboxes()
                        return client.accountId
                    }
                    return try await client.connectedAccountId()
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }

        XCTAssertEqual(accountIds.count, 20)
        XCTAssertEqual(Set(accountIds), ["a1"])
        XCTAssertEqual(client.accountId, "a1")
    }
}
