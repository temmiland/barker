import UIKit
import XCTest
@testable import Barker

/// Stands in for the push relay on `URLSession.shared`, for `relay.example.com` only.
private final class RelayStub: URLProtocol {
    /// Registrations by id, with the device token they were made for.
    static var registrations: [String: String] = [:]
    static var subscribeCount = 0
    /// Relays before `/status` answer it with 404.
    static var hasStatus = true

    static func reset() {
        registrations = [:]
        subscribeCount = 0
        hasStatus = true
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "relay.example.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Self.object(from: request.httpBodyStream)
        var status = 200
        var answer: [String: Any] = ["ok": true]
        switch url.pathComponents.dropFirst().first {
        case "subscribe":
            Self.subscribeCount += 1
            let id = "relay-\(Self.subscribeCount)"
            Self.registrations[id] = body["deviceToken"] as? String
            answer = ["subscriptionId": id, "url": "https://relay.example.com/wp/\(id)"]
        case "status" where Self.hasStatus:
            let id = body["subscriptionId"] as? String ?? ""
            answer = ["registered": Self.registrations[id] != nil && Self.registrations[id] == body["deviceToken"] as? String]
        case "unsubscribe":
            Self.registrations[url.lastPathComponent] = nil
        default:
            status = 404
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil),
              let data = try? JSONSerialization.data(withJSONObject: answer) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// URLSession hands a request's body to a URLProtocol as a stream.
    private static func object(from stream: InputStream?) -> [String: Any] {
        guard let stream else { return [:] }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}

/// Push must come back on its own once the relay no longer reaches this device, and the
/// mail server must not learn the device's own id.
@MainActor
final class PushRegistrationTests: XCTestCase {
    private var store: PushRegistrationStore!
    /// Unique per test: the mock keeps the subscriptions of the whole run.
    private var accountId = ""

    override func setUp() async throws {
        RelayStub.reset()
        URLProtocol.registerClass(RelayStub.self)
        store = .standard
        accountId = "account-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(RelayStub.self)
        try? FileManager.default.removeItem(at: store.directory)
    }

    private func makeApp(host: String, subscriptionId: String? = nil, relayId: String? = nil) throws -> AppState {
        let relay = try PushRelaySettings(address: "https://relay.example.com", token: "test-token")
        let app = AppState(pushRelay: relay, pushRegistrations: store)
        app.accounts = [AppState.AccountSession(
            id: accountId,
            stored: StoredAccount(
                host: host, email: MockJMAPServer.user, password: MockJMAPServer.password,
                pushSubscriptionId: subscriptionId, pushRelaySubscriptionId: relayId
            ),
            client: JMAPClient(host: host, email: MockJMAPServer.user, password: MockJMAPServer.password)
        )]
        return app
    }

    private func serverSubscriptions() async throws -> [String: String] {
        let list = try await MockJMAPServer.connectedClient().fetchPushSubscriptions()
        return Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0.deviceClientId ?? "") })
    }

    private func stored(_ app: AppState) throws -> StoredAccount {
        try XCTUnwrap(app.account(id: accountId)).stored
    }

    func testRegistersOnceUnderARandomIdPerAccount() async throws {
        let app = try makeApp(host: try MockJMAPServer.host())
        await app.registerPush(deviceToken: "aa")
        await app.registerPush(deviceToken: "aa")

        XCTAssertEqual(RelayStub.subscribeCount, 1)
        XCTAssertEqual(try stored(app).pushRelaySubscriptionId, "relay-1")
        let subscriptions = try await serverSubscriptions()
        let clientId = try XCTUnwrap(subscriptions[try XCTUnwrap(try stored(app).pushSubscriptionId)])
        XCTAssertNotNil(UUID(uuidString: clientId))
        XCTAssertNotEqual(clientId.uppercased(), UIDevice.current.identifierForVendor?.uuidString)
        XCTAssertEqual(try store.load()[accountId]?.deviceClientId, clientId)
    }

    func testNewDeviceTokenReplacesTheSubscription() async throws {
        let app = try makeApp(host: try MockJMAPServer.host())
        await app.registerPush(deviceToken: "aa")
        let old = try XCTUnwrap(try stored(app).pushSubscriptionId)
        let clientId = try store.load()[accountId]?.deviceClientId

        await app.registerPush(deviceToken: "bb")
        let new = try XCTUnwrap(try stored(app).pushSubscriptionId)
        XCTAssertNotEqual(new, old)
        XCTAssertEqual(RelayStub.registrations, ["relay-2": "bb"])
        let subscriptions = try await serverSubscriptions()
        XCTAssertNil(subscriptions[old])
        XCTAssertEqual(subscriptions[new], clientId)
    }

    func testRegistersAgainWhenTheRelayLostItsData() async throws {
        let app = try makeApp(host: try MockJMAPServer.host())
        await app.registerPush(deviceToken: "aa")
        RelayStub.registrations = [:]

        // A relay that can't say so is not a reason to drop a working registration.
        RelayStub.hasStatus = false
        await app.registerPush(deviceToken: "aa")
        XCTAssertEqual(try stored(app).pushRelaySubscriptionId, "relay-1")

        RelayStub.hasStatus = true
        await app.registerPush(deviceToken: "aa")
        XCTAssertEqual(try stored(app).pushRelaySubscriptionId, "relay-2")
        XCTAssertEqual(RelayStub.registrations, ["relay-2": "aa"])
    }

    func testReplacesOnlyThisDevicesEarlierSubscriptions() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let vendorId = try XCTUnwrap(UIDevice.current.identifierForVendor?.uuidString)
        let own = try await client.createPushSubscription(
            deviceClientId: "\(accountId)|\(vendorId)", url: "https://relay.example.com/wp/old"
        ).id
        let foreign = try await client.createPushSubscription(
            deviceClientId: "\(accountId)|OTHER-DEVICE", url: "https://relay.example.com/wp/other"
        ).id
        RelayStub.registrations = ["old": "aa", "other": "cc"]

        var app = try makeApp(host: try MockJMAPServer.host(), subscriptionId: own, relayId: "old")
        await app.registerPush(deviceToken: "aa")
        var subscriptions = try await serverSubscriptions()
        XCTAssertNil(subscriptions[own])
        XCTAssertNotNil(subscriptions[foreign])
        XCTAssertEqual(RelayStub.registrations, ["relay-1": "aa", "other": "cc"])

        // The same account restored from the other device's backup: its ids come along,
        // but they are still in use over there.
        try FileManager.default.removeItem(at: store.directory)
        app = try makeApp(host: try MockJMAPServer.host(), subscriptionId: foreign, relayId: "other")
        await app.registerPush(deviceToken: "aa")
        XCTAssertNotEqual(try stored(app).pushSubscriptionId, foreign)
        subscriptions = try await serverSubscriptions()
        XCTAssertNotNil(subscriptions[foreign])
        XCTAssertEqual(RelayStub.registrations["other"], "cc")
    }

    func testUnreachableMailServerKeepsTheOldSubscription() async throws {
        let app = try makeApp(host: "127.0.0.1:9", subscriptionId: "sub-1", relayId: "old")
        await app.registerPush(deviceToken: "aa")
        XCTAssertEqual(try stored(app).pushSubscriptionId, "sub-1")
        XCTAssertEqual(try stored(app).pushRelaySubscriptionId, "old")
        XCTAssertEqual(RelayStub.registrations, [:], "the unused new registration is released")
    }

    func testRenewalOnlyGivesUpASubscriptionTheServerRefuses() async throws {
        RelayStub.registrations = ["old": "aa"]
        var app = try makeApp(host: "127.0.0.1:9", subscriptionId: "sub-1", relayId: "old")
        await app.renewPushSubscriptionsIfNeeded().value
        XCTAssertEqual(try stored(app).pushSubscriptionId, "sub-1")
        XCTAssertEqual(RelayStub.registrations, ["old": "aa"])

        app = try makeApp(host: try MockJMAPServer.host(), subscriptionId: "unknown", relayId: "old")
        await app.renewPushSubscriptionsIfNeeded().value
        XCTAssertNil(try stored(app).pushSubscriptionId)
        XCTAssertEqual(RelayStub.registrations, [:])
    }

    func testRenewalReportsTheExpiryTheServerGrants() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let id = try await client.createPushSubscription(
            deviceClientId: accountId, url: "https://relay.example.com/wp/x"
        ).id
        let asked = Date(timeIntervalSince1970: 2_000_000_000)
        let unchanged = try await client.renewPushSubscription(id: id, expires: asked)
        XCTAssertEqual(unchanged, asked)
        try await MockJMAPServer.failNext(client, method: "PushSubscription/set", match: id, respond: [
            "PushSubscription/set", ["updated": [id: ["expires": "2030-01-01T00:00:00Z"]]],
        ])
        let shortened = try await client.renewPushSubscription(id: id, expires: asked)
        XCTAssertEqual(shortened, JMAPClient.iso8601.date(from: "2030-01-01T00:00:00Z"))
    }

    func testSwitchingNotificationsBackOnMeanwhileRegistersAgain() async throws {
        let app = try makeApp(host: try MockJMAPServer.host())
        await app.registerPush(deviceToken: "aa")
        let off = Task { await app.setNotifications(enabled: false, accountId: accountId) }
        let on = Task { await app.setNotifications(enabled: true, accountId: accountId) }
        await off.value
        await on.value
        let id = try XCTUnwrap(try stored(app).pushSubscriptionId)
        let subscriptions = try await serverSubscriptions()
        XCTAssertNotNil(subscriptions[id])
    }

    func testRemovingTheAccountForgetsItsDeviceId() throws {
        try store.save([accountId: PushRegistration(), "other": PushRegistration()])
        let app = try makeApp(host: "127.0.0.1:9")
        app.removeAccount(id: accountId)
        XCTAssertEqual(Array(try store.load().keys), ["other"])
    }

    func testStoreIsExcludedFromBackupsAndToleratesDamage() throws {
        XCTAssertEqual(try store.load(), [:])
        let saved = [accountId: PushRegistration(deviceToken: "aa", apnsEnvironment: "sandbox")]
        try store.save(saved)
        XCTAssertEqual(try store.load(), saved)
        XCTAssertEqual(try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try Data("damaged".utf8).write(to: store.directory.appendingPathComponent("registrations.json"))
        XCTAssertEqual(try store.load(), [:])
    }
}
