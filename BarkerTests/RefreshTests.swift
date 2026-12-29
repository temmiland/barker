import XCTest
@testable import Barker

/// Refreshes share one run - except for a caller that knows of a newer change.
@MainActor
final class RefreshTests: XCTestCase {
    func testARefreshForAChangeFollowsTheOneUnderWay() async throws {
        let server = try StallingServer()
        defer { server.stop() }
        let host = try await server.start()
        let app = AppState()
        app.accounts = [AppState.AccountSession(
            id: "refresh-\(UUID().uuidString)",
            stored: StoredAccount(host: host, email: "me@example.com", password: "x"),
            client: JMAPClient(host: host, email: "me@example.com", password: "x")
        )]

        let running = Task { await app.refreshMailboxes() }
        await server.waitForConnection()
        let joining = Task { await app.refreshMailboxes(); return app.lastRefresh }
        let following = (0..<2).map { _ in
            Task { await app.refreshMailboxes(includingLatestChanges: true); return app.lastRefresh }
        }
        // All of them are waiting by the time the first run can finish.
        try await Task.sleep(nanoseconds: 200_000_000)
        server.dropAll()
        await running.value

        let joinedAt = await joining.value
        let joined = try XCTUnwrap(joinedAt)
        let followed = await following[0].value
        let alsoFollowed = await following[1].value
        XCTAssertGreaterThan(try XCTUnwrap(followed), joined)
        XCTAssertEqual(followed, alsoFollowed, "one run for everybody who waited")
    }
}
