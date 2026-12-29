import XCTest
@testable import Barker

final class MailPreferencesTests: XCTestCase {
    private var legacyName = ""
    private var sharedName = ""
    private var legacy: UserDefaults!
    private var shared: UserDefaults!

    override func setUp() {
        super.setUp()
        legacyName = "barker-tests-legacy-\(UUID())"
        sharedName = "barker-tests-shared-\(UUID())"
        legacy = UserDefaults(suiteName: legacyName)
        shared = UserDefaults(suiteName: sharedName)
    }

    override func tearDown() {
        legacy.removePersistentDomain(forName: legacyName)
        shared.removePersistentDomain(forName: sharedName)
        super.tearDown()
    }

    func testMigrationCopiesLegacyValuesOnce() {
        legacy.set("invertedWithExceptions", forKey: MailPreferences.colorModeKey)
        legacy.set("sender@example.com", forKey: MailPreferences.exceptionSendersKey)
        MailPreferences.migrate(from: legacy, to: shared)
        XCTAssertEqual(shared.string(forKey: MailPreferences.colorModeKey), "invertedWithExceptions")
        XCTAssertEqual(shared.string(forKey: MailPreferences.exceptionSendersKey), "sender@example.com")

        // Opening another reader after editing settings must not resurrect legacy values.
        shared.set("original", forKey: MailPreferences.colorModeKey)
        shared.set("", forKey: MailPreferences.exceptionSendersKey)
        MailPreferences.migrate(from: legacy, to: shared)
        XCTAssertEqual(shared.string(forKey: MailPreferences.colorModeKey), "original")
        XCTAssertEqual(shared.string(forKey: MailPreferences.exceptionSendersKey), "")
    }

    func testSenderExceptionsAreNormalized() {
        XCTAssertEqual(
            MailPreferences.senderExceptions(" Sender@Example.com \n\n sender@example.com\n B@example.com\n "),
            ["b@example.com", "sender@example.com"]
        )
        XCTAssertTrue(MailPreferences.senderExceptions("").isEmpty)
    }

    func testSignatureAndPreviewBounds() {
        XCTAssertEqual(MailPreferences.initialBody(signature: ""), "")
        XCTAssertEqual(MailPreferences.initialBody(signature: " \n "), "")
        XCTAssertEqual(MailPreferences.initialBody(signature: "Viele Grüße\nAlex"), "\n\nViele Grüße\nAlex")
        XCTAssertEqual(MailPreferences.previewLines(-1), 0)
        XCTAssertEqual(MailPreferences.previewLines(99), 5)
        XCTAssertEqual(MailPreferences.previewLines(2), 2)
    }
}
