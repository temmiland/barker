import XCTest
@testable import Barker

final class KeychainAccessGroupTests: XCTestCase {
    func testUsesTheConfiguredTeamAccessGroup() {
        let group = "ABCDE12345.land.temmi.barker.shared"
        XCTAssertEqual(KeychainStore.accessGroup(fromInfoValue: group), group)
    }

    func testUnexpandedAccessGroupsUseTheDefaultKeychain() {
        for value in [nil, "", ".land.temmi.barker.shared", "$(DEVELOPMENT_TEAM).land.temmi.barker.shared"] {
            XCTAssertNil(KeychainStore.accessGroup(fromInfoValue: value), String(describing: value))
        }
    }

    /// Items written by earlier versions leave the shared group and lose the ability to
    /// move to another device, but keep their content. Against the real Keychain;
    /// `KeychainStoreTests` covers the steps in between without a signed build.
    func testCertificateIsPrivateAndRestrictedToThisDevice() throws {
        let store = KeychainStore(accessGroup: KeychainStore.sharedAccessGroup)
        let accountId = "test-\(UUID().uuidString)"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "land.temmi.barker.account",
            kSecAttrAccount as String: "smime-cert-\(accountId)",
        ]
        let record = SMIMECertRecord(p12Data: Data([1, 2, 3]), passphrase: "x")
        var old = query
        old[kSecValueData as String] = try JSONEncoder().encode(record)
        old[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(old as CFDictionary, nil)
        try XCTSkipIf(status == errSecMissingEntitlement, "Keychain needs a signed build")
        XCTAssertEqual(status, errSecSuccess)
        defer { store.deleteSMIMECert(accountId: accountId) }

        func attribute(_ name: CFString) throws -> String? {
            var attributes = query
            attributes[kSecReturnAttributes as String] = true
            var result: AnyObject?
            XCTAssertEqual(SecItemCopyMatching(attributes as CFDictionary, &result), errSecSuccess)
            return (result as? [String: Any])?[name as String] as? String
        }
        let privateGroup = try XCTUnwrap(KeychainStore.privateAccessGroup)
        XCTAssertEqual(try attribute(kSecAttrAccessGroup), KeychainStore.sharedAccessGroup)
        let expected = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String

        store.isolateSecrets(accountIds: [accountId])
        XCTAssertEqual(try attribute(kSecAttrAccessible), expected)
        XCTAssertEqual(try attribute(kSecAttrAccessGroup), privateGroup)
        XCTAssertEqual(store.loadSMIMECert(accountId: accountId), record)

        store.saveSMIMECert(record, accountId: accountId)
        XCTAssertEqual(try attribute(kSecAttrAccessible), expected)
        XCTAssertEqual(try attribute(kSecAttrAccessGroup), privateGroup)
    }
}
