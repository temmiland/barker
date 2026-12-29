import XCTest
@testable import Barker

/// Real bundle lookups against the string catalog as compiled into the app - catches
/// what the Python catalog checks can't: that the build actually ships both languages
/// with working interpolation and plural rules.
final class LocalizationTests: XCTestCase {
    private func bundle(_ language: String) throws -> Bundle {
        let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), "\(language).lproj missing")
        return try XCTUnwrap(Bundle(path: path))
    }

    func testGermanAndEnglishLookupInterpolationAndPlurals() throws {
        for (language, inbox, one, many, forwarded) in [
            ("de", "Eingang", "1 Änderung wird gesendet", "3 Änderungen werden gesendet", "Von: Alex\n"),
            ("en", "Inbox", "Sending 1 change", "Sending 3 changes", "From: Alex\n"),
        ] {
            let bundle = try bundle(language)
            XCTAssertEqual(String(localized: "Eingang", bundle: bundle), inbox, language)
            XCTAssertEqual(String(localized: "\(1) Änderungen werden gesendet", bundle: bundle), one, language)
            XCTAssertEqual(String(localized: "\(3) Änderungen werden gesendet", bundle: bundle), many, language)
            XCTAssertEqual(String(localized: "Von: \("Alex")\n", bundle: bundle), forwarded, language)
        }
    }
}
