import XCTest
@testable import Barker

final class PushRelaySettingsTests: XCTestCase {
    func testUsesNormalizedBaseURLAndRegistrationToken() throws {
        let settings = try PushRelaySettings(address: "  https://relay.example.com:8443/barker/// ", token: " test-token ")
        let request = try XCTUnwrap(PushRelayService(settings: settings).request("subscribe"))

        XCTAssertEqual(request.url?.absoluteString, "https://relay.example.com:8443/barker/subscribe")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        XCTAssertEqual(request.httpMethod, "POST")
    }

    func testRejectsInsecureOrAmbiguousRelayURLs() {
        for address in [
            "relay.example.com", "http://relay.example.com", "https:///barker",
            "https://user@relay.example.com", "https://relay.example.com?key=value",
            "https://relay.example.com#barker",
        ] {
            XCTAssertThrowsError(try PushRelaySettings(address: address, token: "test-token"), address)
        }
        XCTAssertThrowsError(try PushRelaySettings(address: "https://relay.example.com", token: ""))
        XCTAssertThrowsError(try PushRelaySettings(address: "https://relay.example.com", token: "bad\ntoken"))
    }

    func testBlankAddressDisablesPushAndPersistsThatChoice() throws {
        let settings = try PushRelaySettings(address: " ", token: "old-token")
        let saved = try JSONEncoder().encode(settings)
        let restored = try JSONDecoder().decode(PushRelaySettings.self, from: saved)
        XCTAssertEqual(restored, .disabled)
        XCTAssertNil(PushRelayService(settings: restored).request("subscribe"))
    }
}
