import XCTest
@testable import Barker

/// Recipient fields and reply recipients in Compose (`AddressInput`).
final class AddressInputTests: XCTestCase {
    func testPlainAddressesAreSplitAtCommasAndSemicolons() {
        XCTAssertEqual(
            AddressInput.parse(" a@example.com, b@example.com;c@example.com , ").map(\.email),
            ["a@example.com", "b@example.com", "c@example.com"]
        )
        XCTAssertTrue(AddressInput.parse(" , ").isEmpty)
    }

    /// Used to go out with the whole entry as the address.
    func testPastedNamesAreSeparatedFromTheAddress() {
        XCTAssertEqual(
            AddressInput.parse(#"Anna <anna@example.com>, "Doe, \"JD\" John" <john@example.com>; <c@example.com>"#),
            [
                EmailAddress(name: "Anna", email: "anna@example.com"),
                EmailAddress(name: #"Doe, "JD" John"#, email: "john@example.com"),
                EmailAddress(name: nil, email: "c@example.com"),
            ]
        )
    }

    func testImplausibleEntriesAreRecognized() {
        func isPlausible(_ raw: String) -> Bool { AddressInput.parse(raw).allSatisfy(AddressInput.isPlausible) }
        XCTAssertTrue(isPlausible("a@example.com, Anna Schmidt <anna@example.com>"))
        for raw in ["anna", "@example.com", "anna@", "a b@example.com", "Doe, John <john@example.com>",
                    "a@example.com b@example.com", "Anna <anna@example.com", "Anna <>"] {
            XCTAssertFalse(isPlausible(raw), raw)
        }
    }

    func testLastDelimiterIgnoresQuotedCommas() {
        let raw = #"a@example.com, "Doe, J"#
        let index = AddressInput.lastDelimiter(in: raw)
        XCTAssertEqual(index.map { String(raw[raw.index(after: $0)...]) }, #" "Doe, J"#)
        XCTAssertNil(AddressInput.lastDelimiter(in: "anna"))
    }

    private func mail(
        from: String, replyTo: String? = nil, to: [String], cc: [String] = []
    ) -> Email {
        func list(_ addresses: [String]) -> [EmailAddress] { addresses.map { EmailAddress(name: nil, email: $0) } }
        var email = Email(id: "m")
        email.from = list([from])
        email.replyTo = replyTo.map { list([$0]) }
        email.to = list(to)
        email.cc = list(cc)
        return email
    }

    func testReplyPrefersReplyTo() {
        let original = mail(from: "a@example.com", replyTo: "list@example.com", to: ["me@example.com"])
        let recipients = AddressInput.replyRecipients(to: original, all: false, own: ["me@example.com"])
        XCTAssertEqual(recipients.to, ["list@example.com"])
        XCTAssertEqual(recipients.cc, [])
    }

    func testReplyAllLeavesOutOwnAddressesAndDuplicates() {
        let original = mail(
            from: "a@example.com", to: ["Me@example.com", "b@example.com", "A@example.com"],
            cc: ["alias@example.com", "B@example.com", "c@example.com"]
        )
        let recipients = AddressInput.replyRecipients(
            to: original, all: true, own: ["me@example.com", "alias@example.com"]
        )
        XCTAssertEqual(recipients.to, ["a@example.com"])
        XCTAssertEqual(recipients.cc, ["b@example.com", "c@example.com"])
    }

    func testReplyToSentMailGoesToItsRecipients() {
        let sent = mail(from: "me@example.com", to: ["a@example.com"], cc: ["b@example.com"])
        let single = AddressInput.replyRecipients(to: sent, all: false, own: ["me@example.com"])
        XCTAssertEqual(single.to, ["a@example.com"])
        let all = AddressInput.replyRecipients(to: sent, all: true, own: ["me@example.com"])
        XCTAssertEqual(all.to, ["a@example.com"])
        XCTAssertEqual(all.cc, ["b@example.com"])

        // A note to oneself has nobody else to go to.
        let note = mail(from: "me@example.com", to: ["me@example.com"])
        XCTAssertEqual(
            AddressInput.replyRecipients(to: note, all: false, own: ["me@example.com"]).to, ["me@example.com"]
        )
    }
}
