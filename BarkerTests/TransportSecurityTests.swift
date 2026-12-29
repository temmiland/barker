import XCTest
@testable import Barker

/// Where credentials may travel in the clear (audit S8).
final class TransportSecurityTests: XCTestCase {
    func testPlainHTTPOnlyForThisMachine() {
        for local in ["localhost", "localhost:8099", "LOCALHOST", "127.0.0.1", "127.0.0.1:8099", "127.9.8.7", "[::1]", "[::1]:8099"] {
            XCTAssertTrue(JMAPClient.usesPlainHTTP(host: local), local)
        }
        for remote in [
            "mail.example.com", "localhost.example.com", "127.0.0.1.example.com", "127.evil.example",
            "127.0.0", "128.0.0.1", "localhostx", "[::2]", "",
        ] {
            XCTAssertFalse(JMAPClient.usesPlainHTTP(host: remote), remote)
        }
    }

    /// Which addresses can be approved for the password at all.
    func testCredentialsOnlyGoToSecureOrLocalAddresses() throws {
        for allowed in [
            "https://mail.example.com/jmap", "HTTPS://api.example.com/jmap", "http://127.0.0.1:8099/jmap",
            "http://localhost/jmap", "http://[::1]:8099/jmap",
        ] {
            XCTAssertNotNil(CredentialOrigin(try XCTUnwrap(URL(string: allowed))), allowed)
        }
        for refused in [
            "http://mail.example.com/jmap", "http://192.168.1.10/jmap", "http://mail.local/jmap",
            "http://localhost.example.com/jmap", "ftp://mail.example.com/jmap", "/jmap",
        ] {
            XCTAssertNil(CredentialOrigin(try XCTUnwrap(URL(string: refused))), refused)
        }
        let relative = try XCTUnwrap(URL(string: "/jmap", relativeTo: URL(string: "https://mail.example.com")))
        XCTAssertNotNil(CredentialOrigin(relative))
    }

    func testCredentialsFollowRedirectsOnlyToAllowedOrigins() throws {
        func redirected(_ target: String, anonymously: Bool = false) throws -> URLRequest? {
            var request = URLRequest(url: try XCTUnwrap(URL(string: target)))
            request.setValue("carried over", forHTTPHeaderField: "Authorization")
            return AuthRedirectDelegate(
                credentials: CredentialPolicy(
                    home: CredentialOrigin("https://mail.example.com"),
                    approved: [try XCTUnwrap(CredentialOrigin("https://api.example.com"))]
                ),
                authValue: "secret", followsElsewhereAnonymously: anonymously
            ).redirected(request)
        }
        for allowed in ["https://mail.example.com/jmap/session", "https://mail.example.com:443/", "https://api.example.com/"] {
            for anonymously in [false, true] {
                let request = try redirected(allowed, anonymously: anonymously)
                XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "secret", allowed)
            }
        }
        for refused in [
            "http://mail.example.com/jmap/session", "https://mail.example.com:8443/", "https://evil.example/",
            "http://api.example.com/",
        ] {
            XCTAssertNil(try redirected(refused), refused)
            let anonymous = try XCTUnwrap(try redirected(refused, anonymously: true), refused)
            XCTAssertNil(anonymous.value(forHTTPHeaderField: "Authorization"), refused)
        }
    }
}
