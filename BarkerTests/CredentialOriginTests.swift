import XCTest
@testable import Barker

/// An account's password stays with the server the user entered, plus the ones they
/// approved - wherever the session document or a redirect points.
final class CredentialOriginTests: XCTestCase {
    private var home: StubHTTPServer!
    private var other: StubHTTPServer!

    override func setUp() async throws {
        home = try StubHTTPServer()
        other = try StubHTTPServer()
        try await home.start()
        try await other.start()
    }

    override func tearDown() {
        home?.stop()
        other?.stop()
        super.tearDown()
    }

    // MARK: - Origins

    private func origin(_ string: String) -> CredentialOrigin? { CredentialOrigin(string) }

    func testOriginIsSchemeHostAndPort() throws {
        let base = try XCTUnwrap(origin("https://mail.example.com/.well-known/jmap"))
        for same in ["https://mail.example.com/jmap", "HTTPS://MAIL.example.com:443/", "https://user@mail.example.com"] {
            XCTAssertEqual(origin(same), base, same)
        }
        for different in [
            "https://mail.example.com:8443/jmap", "https://example.com", "https://api.mail.example.com",
            "https://mail.example.com.evil.example", "https://mail.example.com@evil.example",
        ] {
            XCTAssertNotEqual(try XCTUnwrap(origin(different), different), base, different)
        }
        let relative = try XCTUnwrap(URL(string: "/jmap", relativeTo: URL(string: "https://mail.example.com")))
        XCTAssertEqual(CredentialOrigin(relative), base)
    }

    func testOriginSurvivesBeingStored() throws {
        for (address, stored) in [
            ("https://API.example.com:443/jmap", "https://api.example.com"),
            ("https://api.example.com:8443/jmap", "https://api.example.com:8443"),
            ("http://[::1]:8099/jmap", "http://[::1]:8099"),
        ] {
            let parsed = try XCTUnwrap(origin(address), address)
            XCTAssertEqual(parsed.description, stored)
            XCTAssertEqual(origin(stored), parsed)
        }
    }

    func testStoredAccountBringsItsApprovals() throws {
        var account = StoredAccount(host: "mail.example.com", email: "a@example.com", password: "x")
        XCTAssertEqual(account.approvedCredentialOrigins, [])
        account.approvedOrigins = ["https://api.example.com", "http://api.example.com", ""]
        XCTAssertEqual(account.approvedCredentialOrigins, [try XCTUnwrap(origin("https://api.example.com"))])
        let decoded = try JSONDecoder().decode(StoredAccount.self, from: JSONEncoder().encode(account))
        XCTAssertEqual(decoded, account)
    }

    // MARK: - Session

    private func client(approving approved: Set<CredentialOrigin> = []) -> JMAPClient {
        JMAPClient(host: home.host, email: "a@example.com", password: "x", approvedOrigins: approved)
    }

    private func otherOrigin() throws -> CredentialOrigin { try XCTUnwrap(origin("http://\(other.host)")) }

    /// Serves a session whose API is at `api`, everything else at home.
    private static func session(home: String, api: String) -> StubHTTPServer.Response {
        .json([
            "apiUrl": "http://\(api)/jmap", "downloadUrl": "http://\(home)/download/{accountId}/{blobId}/{name}?type={type}",
            "uploadUrl": "http://\(home)/upload/{accountId}", "eventSourceUrl": "http://\(home)/events{?types,closeafter,ping}",
            "username": "a@example.com", "primaryAccounts": ["urn:ietf:params:jmap:mail": "a1"],
        ] as [String: Any])
    }

    private static let emptyResponse = StubHTTPServer.Response.json(["methodResponses": [Any]()])

    private func assertRefusesOther(_ request: () async throws -> Void, line: UInt = #line) async throws {
        do {
            try await request()
            XCTFail("went through", line: line)
        } catch JMAPError.unapprovedOrigins(let origins) {
            XCTAssertEqual(origins, [try otherOrigin()], line: line)
        }
    }

    func testAPIOnAnotherPortNeedsApproval() async throws {
        let (homeHost, otherHost) = (home.host, other.host)
        home.answer { _ in Self.session(home: homeHost, api: otherHost) }
        other.answer { _ in Self.emptyResponse }
        let client = client()
        try await client.connect()
        XCTAssertEqual(client.unapprovedOrigins, [try otherOrigin()])
        try await assertRefusesOther { try await client.call([]) }
        XCTAssertEqual(other.requests.count, 0)

        client.setApprovedOrigins([try otherOrigin()])
        XCTAssertEqual(client.unapprovedOrigins, [])
        try await client.call([])
        XCTAssertEqual(other.requests.map { $0.authorization != nil }, [true])

        client.setApprovedOrigins([])
        try await assertRefusesOther { try await client.call([]) }
        XCTAssertEqual(other.requests.count, 1)
    }

    func testSingleServerNeedsNoApproval() async throws {
        let homeHost = home.host
        home.answer { $0.path == "/jmap" ? Self.emptyResponse : Self.session(home: homeHost, api: homeHost) }
        let client = client()
        try await client.connect()
        XCTAssertEqual(client.unapprovedOrigins, [])
        try await client.call([])
    }

    // MARK: - Redirects

    func testDiscoveryRedirectToAnotherPortNeedsApproval() async throws {
        let (homeHost, otherHost) = (home.host, other.host)
        home.answer { _ in .redirect(to: "http://\(otherHost)/session") }
        other.answer { _ in Self.session(home: homeHost, api: homeHost) }
        let refused = client()
        try await assertRefusesOther { try await refused.connect() }
        XCTAssertEqual(refused.unapprovedOrigins, [try otherOrigin()])
        XCTAssertEqual(other.requests.count, 0)

        let approved = client(approving: [try otherOrigin()])
        try await approved.connect()
        XCTAssertEqual(approved.accountId, "a1")
        XCTAssertEqual(other.requests.map { $0.authorization != nil }, [true])
    }

    func testDiscoveryRedirectOnTheSameServerKeepsTheLogin() async throws {
        let homeHost = home.host
        home.answer { request in
            request.path == "/session" ? Self.session(home: homeHost, api: homeHost) : .redirect(to: "/session")
        }
        try await client().connect()
        XCTAssertEqual(home.requests.map(\.path), ["/.well-known/jmap", "/session"])
        XCTAssertTrue(home.requests.allSatisfy { $0.authorization != nil })
    }

    /// A 307 repeats the POST, so following it would hand over the request's content.
    func testAPIRedirectIsNotFollowed() async throws {
        let (homeHost, otherHost) = (home.host, other.host)
        home.answer { request in
            request.path == "/jmap"
                ? .redirect(to: "http://\(otherHost)/jmap", status: 307) : Self.session(home: homeHost, api: homeHost)
        }
        let client = client()
        try await assertRefusesOther { try await client.call([]) }
        XCTAssertEqual(other.requests.count, 0)
    }

    /// Storage behind a pre-signed address works without approval, and without the password.
    func testDownloadRedirectIsFollowedWithoutLogin() async throws {
        let (homeHost, otherHost) = (home.host, other.host)
        home.answer { request in
            request.path.hasPrefix("/download/")
                ? .redirect(to: "http://\(otherHost)/blob") : Self.session(home: homeHost, api: homeHost)
        }
        other.answer { _ in .init(body: Data("blob".utf8)) }
        let client = client()
        let blob = try await client.downloadBlob(blobId: "b", name: "n", type: "text/plain")
        XCTAssertEqual(blob, Data("blob".utf8))
        XCTAssertEqual(other.requests.map { $0.authorization == nil }, [true])

        other.answer { _ in .init(status: 401) }
        try await assertRefusesOther {
            _ = try await client.downloadBlob(blobId: "b", name: "n", type: "text/plain")
        }
    }
}
