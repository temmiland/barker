import XCTest
@testable import Barker

/// Push bookkeeping in `AppState` awaits the mail server between reading and writing an
/// account (audit F4). Meanwhile the account list can change - removing an account runs
/// on the main actor while the request is still out - so the write afterwards must find
/// its account by id, never by a position taken before the request.
@MainActor
final class PushSubscriptionStateTests: XCTestCase {
    private var server: StallingServer!

    override func tearDown() {
        server?.stop()
        super.tearDown()
    }

    private func session(id: String, host: String, subscriptionId: String?) -> AppState.AccountSession {
        AppState.AccountSession(
            id: id,
            stored: StoredAccount(
                host: host, email: "\(id)@example.com", password: "x",
                pushSubscriptionId: subscriptionId, pushRelaySubscriptionId: nil
            ),
            client: JMAPClient(host: host, email: "\(id)@example.com", password: "x")
        )
    }

    func testDisablingNotificationsSurvivesRemovalOfItsAccountMidRequest() async throws {
        server = try StallingServer()
        let host = try await server.start()
        let app = AppState()
        app.accounts = [
            session(id: "first", host: host, subscriptionId: "sub-1"),
            session(id: "second", host: "127.0.0.1:9", subscriptionId: "sub-2"),
        ]

        let toggle = Task { await app.setNotifications(enabled: false, accountId: "first") }
        await server.waitForConnection()
        app.removeAccount(id: "first")
        server.dropAll()
        await toggle.value

        // The remaining account keeps its own subscription - nothing from "first" lands
        // on it, and nothing crashed reading past the end of the shrunk list.
        XCTAssertEqual(app.accounts.map(\.id), ["second"])
        XCTAssertEqual(app.accounts.first?.stored.pushSubscriptionId, "sub-2")
        XCTAssertEqual(app.accounts.first?.stored.notificationsEnabled, nil)
    }
}
