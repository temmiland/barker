import XCTest
@testable import Barker

/// A link tapped in the notification preview leaves it, and nothing is loaded inside it.
final class PreviewLinkTests: XCTestCase {
    private func url(_ string: String) throws -> URL { try XCTUnwrap(URL(string: string)) }

    func testTappedLinksOpenOutsideThePreview() throws {
        for link in ["https://example.com/a?b=c", "HTTP://example.com", "mailto:a@example.com", "tel:+491234"] {
            let link = try url(link)
            XCTAssertEqual(PreviewNavigation.decide(url: link, navigationType: .linkActivated), .openExternally(link))
        }
    }

    func testNothingElseLeadsAwayFromTheMail() throws {
        let web = try url("https://example.com")
        XCTAssertEqual(PreviewNavigation.decide(url: web, navigationType: .other), .cancel)
        XCTAssertEqual(PreviewNavigation.decide(url: web, navigationType: .formSubmitted), .cancel)
        XCTAssertEqual(PreviewNavigation.decide(url: web, navigationType: .reload), .cancel)
        XCTAssertEqual(PreviewNavigation.decide(url: nil, navigationType: .linkActivated), .cancel)
        for link in ["shortcuts://run-shortcut?name=x", "file:///etc/hosts", "javascript:alert(1)", "data:text/html,x", "a/b"] {
            XCTAssertEqual(PreviewNavigation.decide(url: try url(link), navigationType: .linkActivated), .cancel, link)
        }
    }

    func testTheMailItselfIsShown() throws {
        XCTAssertEqual(PreviewNavigation.decide(url: try url("about:blank"), navigationType: .other), .allow)
        XCTAssertEqual(PreviewNavigation.decide(url: try url("about:blank#top"), navigationType: .linkActivated), .allow)
    }

    func testLinkIsHandedToTheAppOnce() throws {
        let shared = "TEAM.shared"
        let keychain = FakeKeychain(groups: [shared, "TEAM.app"])
        let store = KeychainStore(accessGroup: shared, privateAccessGroup: "TEAM.app", api: keychain.api)
        let link = try url("https://example.com")
        let now = Date()
        func save(tappedAt: Date) {
            store.savePreviewLink(PreviewLink(url: link, notificationId: "n1", tappedAt: tappedAt))
        }

        save(tappedAt: now)
        XCTAssertEqual(store.takePreviewLink(notificationId: "n1", now: now), link)
        XCTAssertNil(store.takePreviewLink(notificationId: "n1", now: now))

        // Left behind by an earlier tap, or by one in another notification.
        save(tappedAt: now.addingTimeInterval(-61))
        XCTAssertNil(store.takePreviewLink(notificationId: "n1", now: now))
        save(tappedAt: now)
        XCTAssertNil(store.takePreviewLink(notificationId: "n2", now: now))
        XCTAssertTrue(keychain.items.isEmpty)
    }
}
