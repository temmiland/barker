import XCTest
@testable import Barker

/// Saving the account list while another device has changed it in iCloud Keychain.
final class AccountListMergeTests: XCTestCase {
    private func account(_ name: String, password: String = "old", sortOrder: Int? = nil) -> StoredAccount {
        StoredAccount(host: "mail.example", email: "\(name)@example.com", password: password, sortOrder: sortOrder)
    }

    func testKeepsAnAccountAddedElsewhere() throws {
        let a = account("a"), b = account("b"), new = account("new")
        // Changing a setting, adding another account here, and removing one here.
        XCTAssertEqual(AccountListMerge(memory: [a], base: [a], stored: [a, b])?.accounts, [a, b])
        XCTAssertEqual(AccountListMerge(memory: [a, new], base: [a], stored: [a, b])?.accounts, [a, new, b])
        XCTAssertEqual(AccountListMerge(memory: [], base: [a], stored: [a, b], removing: a.key)?.accounts, [b])
    }

    func testDoesNotBringBackAnAccountRemovedElsewhere() throws {
        let a = account("a"), b = account("b")
        let first = try XCTUnwrap(AccountListMerge(memory: [a, b], base: [a, b], stored: [a]))
        XCTAssertEqual(first.accounts, [a])
        // Still in memory at the next save.
        let second = try XCTUnwrap(AccountListMerge(memory: [a, b], base: first.base, stored: first.accounts))
        XCTAssertEqual(second.accounts, [a])
    }

    func testTakesOverOnlyWhatWasChangedElsewhere() throws {
        let base = account("a", sortOrder: 0)
        var memory = base
        memory.sortOrder = 1
        memory.pushSubscriptionId = "here"
        var stored = base
        stored.password = "new"
        stored.sortOrder = 5
        let merged = try XCTUnwrap(AccountListMerge(memory: [memory], base: [base], stored: [stored])?.accounts.first)
        XCTAssertEqual(merged.password, "new")
        XCTAssertEqual(merged.sortOrder, 1)
        XCTAssertEqual(merged.pushSubscriptionId, "here")
    }

    func testRefusesAnIncompleteList() {
        let a = account("a"), b = account("b")
        XCTAssertNil(AccountListMerge(memory: [a], base: [a, b], stored: [a, b]))
        // Nor does an unreadable Keychain count as "all accounts removed".
        XCTAssertEqual(AccountListMerge(memory: [a, b], base: [a, b], stored: [])?.accounts, [a, b])
    }
}
