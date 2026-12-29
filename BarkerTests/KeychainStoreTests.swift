import XCTest
@testable import Barker

/// What ends up in which Keychain item, checked against `FakeKeychain`.
final class KeychainStoreTests: XCTestCase {
    private let shared = "TEAM.shared"
    private let own = "TEAM.app"
    private var keychain: FakeKeychain!
    private var store: KeychainStore!

    override func setUp() {
        keychain = FakeKeychain(groups: [shared, own])
        store = KeychainStore(accessGroup: shared, privateAccessGroup: own, api: keychain.api)
    }

    private func account(_ name: String, password: String = "old", subscriptionId: String? = nil) -> StoredAccount {
        StoredAccount(
            host: "mail.example.com", email: "\(name)@example.com", password: password,
            pushSubscriptionId: subscriptionId, pushRelaySubscriptionId: subscriptionId.map { "relay-\($0)" },
            pushSubscriptionPendingSince: subscriptionId.map { _ in Date(timeIntervalSinceReferenceDate: 1000) }
        )
    }

    // MARK: - Push state written by the extension

    func testConfirmationKeepsARemovalAndANewPasswordFromTheMeantime() throws {
        let a = account("a", subscriptionId: "sub-a"), b = account("b")
        store.saveAccounts([a, b])
        // The extension has read both accounts and waits for the mail server. Meanwhile:
        var changed = a
        changed.password = "new"
        store.saveAccounts([changed])
        let writes = keychain.writes.count

        store.recordConfirmedPushSubscription("sub-a", replacing: "sub-a", for: a)
        store.recordPushEmailState("s1", for: b)

        let accounts = store.loadAccounts()
        XCTAssertEqual(accounts.map(\.email), ["a@example.com"])
        XCTAssertEqual(accounts.first?.password, "new")
        XCTAssertNil(accounts.first?.pushSubscriptionPendingSince)
        XCTAssertEqual(accounts.first?.pushRelaySubscriptionId, "relay-sub-a")
        XCTAssertEqual(Array(keychain.writes.dropFirst(writes)), ["accounts-local"])
    }

    func testConfirmationLeavesASubscriptionReplacedInTheMeantime() {
        let old = account("a", subscriptionId: "sub-1")
        let new = account("a", subscriptionId: "sub-2")
        store.saveAccounts([new])
        store.recordConfirmedPushSubscription("sub-1", replacing: "sub-1", for: old)
        XCTAssertEqual(store.loadAccounts(), [new])
    }

    func testConfirmationAdoptsAnotherSubscriptionOfTheAccount() {
        let a = account("a", subscriptionId: "sub-1")
        store.saveAccounts([a])
        store.recordConfirmedPushSubscription("sub-2", replacing: "sub-1", for: a)
        let stored = store.loadAccounts().first
        XCTAssertEqual(stored?.pushSubscriptionId, "sub-2")
        XCTAssertNil(stored?.pushRelaySubscriptionId)
        XCTAssertNil(stored?.pushSubscriptionPendingSince)
    }

    func testPushEmailStateIsStoredForAnAccountSyncedFromAnotherDevice() throws {
        store.saveAccounts([account("a")])
        let index = try XCTUnwrap(keychain.items.firstIndex { $0.account == "accounts-local" })
        keychain.items[index].data = Data("[]".utf8)
        store.recordPushEmailState("s1", for: account("a"))
        XCTAssertEqual(store.loadAccounts().first?.pushEmailState, "s1")
    }

    func testSavingTheAppsCopyKeepsWhatTheExtensionRecorded() {
        let a = account("a", subscriptionId: "sub-a")
        store.saveAccounts([a])
        store.recordConfirmedPushSubscription("sub-a", replacing: "sub-a", for: a)
        store.recordPushEmailState("s2", for: a)

        store.saveAccounts([a])
        XCTAssertEqual(store.loadAccounts().first?.pushEmailState, "s2")
        XCTAssertNil(store.loadAccounts().first?.pushSubscriptionPendingSince)

        let new = account("a", subscriptionId: "sub-b")
        store.saveAccounts([new])
        XCTAssertEqual(store.loadAccounts().first?.pushSubscriptionPendingSince, new.pushSubscriptionPendingSince)

        // Same id, but another subscription.
        store.recordConfirmedPushSubscription("sub-b", replacing: "sub-b", for: new)
        var first = new
        first.pushSubscriptionExpires = Date(timeIntervalSinceReferenceDate: 5000)
        store.saveAccounts([first])
        var reused = first
        reused.pushSubscriptionExpires = Date(timeIntervalSinceReferenceDate: 9000)
        store.saveAccounts([reused])
        XCTAssertEqual(store.loadAccounts().first?.pushSubscriptionPendingSince, new.pushSubscriptionPendingSince)
    }

    func testUnchangedAccountsAreNotWrittenAgain() {
        store.saveAccounts([account("a"), account("b")])
        let writes = keychain.writes
        store.saveAccounts([account("a"), account("b")])
        XCTAssertEqual(keychain.writes, writes)
    }

    // MARK: - Migration

    private func addLegacyItem(_ key: String, _ data: Data, group: String, synchronizable: Bool = false) {
        keychain.items.append(.init(
            service: "land.temmi.barker.account", account: key, group: group, synchronizable: synchronizable,
            data: data, accessible: kSecAttrAccessibleAfterFirstUnlock as String
        ))
    }

    func testSingleAccountIsMigratedFromEitherGroup() throws {
        for group in [shared, own] {
            setUp()
            addLegacyItem("default", try JSONEncoder().encode(account("a")), group: group)
            XCTAssertEqual(store.loadAccounts(), [account("a")], group)
            XCTAssertTrue(keychain.stored("default").isEmpty, group)
            XCTAssertEqual(store.loadAccounts(), [account("a")], group)
        }
    }

    func testFailedMigrationKeepsTheSingleAccount() throws {
        addLegacyItem("default", try JSONEncoder().encode(account("a")), group: shared)
        keychain.addFailure = errSecInteractionNotAllowed
        XCTAssertEqual(store.loadAccounts(), [account("a")])
        XCTAssertEqual(keychain.stored("default").count, 1)

        keychain.addFailure = nil
        XCTAssertEqual(store.loadAccounts(), [account("a")])
        XCTAssertTrue(keychain.stored("default").isEmpty)
    }

    /// Another device was updated first, and its list arrived through iCloud.
    func testMigrationJoinsTheListsOfTwoDevices() throws {
        let mine = account("both", subscriptionId: "sub"), onlyHere = account("here")
        addLegacyItem("accounts", try JSONEncoder().encode([mine, onlyHere]), group: shared)
        let theirs = account("both", password: "new"), onlyThere = account("there")
        addLegacyItem("accounts", try JSONEncoder().encode([theirs, onlyThere]), group: shared, synchronizable: true)

        var both = mine
        both.password = "new"
        XCTAssertEqual(store.loadAccounts(), [both, onlyThere, onlyHere])
        XCTAssertEqual(store.loadAccounts(), [both, onlyThere, onlyHere])
        XCTAssertEqual(keychain.stored("accounts").map(\.synchronizable), [true])
    }

    func testOutdatedLocalListIsRemovedEvenIfNothingChanged() throws {
        store.saveAccounts([account("a", password: "new")])
        let old = try JSONEncoder().encode([account("a")])
        keychain.items.insert(.init(
            service: "land.temmi.barker.account", account: "accounts", group: shared, synchronizable: false,
            data: old, accessible: kSecAttrAccessibleAfterFirstUnlock as String
        ), at: 0)
        store.saveAccounts([account("a", password: "new")])
        XCTAssertEqual(store.loadAccounts().first?.password, "new")
    }

    // MARK: - App-only secrets

    private let record = SMIMECertRecord(p12Data: Data([1, 2, 3]), passphrase: "x")
    private let certKey = "smime-cert-a"

    private func addOldItem(_ key: String, _ data: Data) {
        keychain.items.append(.init(
            service: "land.temmi.barker.account", account: key, group: shared, synchronizable: false,
            data: data, accessible: kSecAttrAccessibleAfterFirstUnlock as String
        ))
    }

    private func assertPrivate(_ key: String, _ data: Data?, line: UInt = #line) {
        let items = keychain.stored(key)
        XCTAssertEqual(items.map(\.group), [own], line: line)
        XCTAssertEqual(items.first?.accessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, line: line)
        if let data { XCTAssertEqual(items.first?.data, data, line: line) }
    }

    func testNewSecretsAreWrittenToThePrivateGroup() {
        XCTAssertTrue(store.saveSMIMECert(record, accountId: "a"))
        XCTAssertTrue(store.savePushRelaySettings(Data("relay".utf8)))
        assertPrivate(certKey, nil)
        assertPrivate("push-relay", Data("relay".utf8))
        XCTAssertEqual(store.loadSMIMECert(accountId: "a"), record)
    }

    func testOldSecretsAreReadableAndMoved() throws {
        let data = try JSONEncoder().encode(record)
        addOldItem(certKey, data)
        addOldItem("push-relay", Data("relay".utf8))
        XCTAssertEqual(store.loadSMIMECert(accountId: "a"), record)
        XCTAssertEqual(store.loadPushRelaySettings(), Data("relay".utf8))

        store.isolateSecrets(accountIds: ["a"])
        store.isolateSecrets(accountIds: ["a"])
        assertPrivate(certKey, data)
        assertPrivate("push-relay", Data("relay".utf8))
    }

    func testFailedMoveKeepsTheOldItem() throws {
        addOldItem(certKey, try JSONEncoder().encode(record))
        keychain.addFailure = errSecInteractionNotAllowed
        store.isolateSecrets(accountIds: ["a"])
        XCTAssertEqual(keychain.stored(certKey).map(\.group), [shared])
        XCTAssertEqual(store.loadSMIMECert(accountId: "a"), record)

        keychain.addFailure = nil
        store.isolateSecrets(accountIds: ["a"])
        assertPrivate(certKey, nil)
    }

    func testMoveInterruptedBeforeTheDeleteKeepsTheNewerPrivateItem() {
        XCTAssertTrue(store.savePushRelaySettings(Data("new".utf8)))
        addOldItem("push-relay", Data("old".utf8))
        XCTAssertEqual(store.loadPushRelaySettings(), Data("new".utf8))
        store.isolateSecrets(accountIds: [])
        assertPrivate("push-relay", Data("new".utf8))
    }

    func testRemovingACertificateAlsoRemovesAnUnmovedCopy() throws {
        store.saveSMIMECert(record, accountId: "a")
        addOldItem(certKey, try JSONEncoder().encode(record))
        store.deleteSMIMECert(accountId: "a")
        XCTAssertTrue(keychain.stored(certKey).isEmpty)
    }

    func testFailedCertificateWriteIsReported() {
        keychain.addFailure = errSecInteractionNotAllowed
        XCTAssertFalse(store.saveSMIMECert(record, accountId: "a"))
    }

    func testExtensionsCannotReadTheSecrets() {
        store.saveSMIMECert(record, accountId: "a")
        let view = FakeKeychain(groups: [shared])
        view.items = keychain.items
        let extensionStore = KeychainStore(accessGroup: shared, privateAccessGroup: nil, api: view.api)
        XCTAssertNil(extensionStore.loadSMIMECert(accountId: "a"))
    }
}
