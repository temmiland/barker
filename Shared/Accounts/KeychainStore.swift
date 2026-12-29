import Foundation
import os
import Security

struct StoredAccount: Codable, Equatable {
    var host: String
    var email: String
    var password: String
    /// nil = account predates this feature -> default "on".
    var notificationsEnabled: Bool?
    var pushSubscriptionId: String?
    var pushSubscriptionExpires: Date?
    /// Id of the corresponding registration at the push relay (not the JMAP subscription).
    /// Needed to unregister it on discard - without this, dead endpoints would accumulate
    /// there on every relaunch (see AppState.releaseRelaySubscription).
    /// Multiple accounts deliberately share the same relay registration (one device token).
    var pushRelaySubscriptionId: String?
    /// Set when creating a PushSubscription, reset to nil once it has been confirmed
    /// (RFC 8620 §7.2.2). If it stays set for too long, the verification push required
    /// for it was presumably lost - see
    /// AppState.retryUnconfirmedPushSubscriptions().
    var pushSubscriptionPendingSince: Date?
    /// JMAP `accountId` (RFC 8620 §2) - only known after `JMAPClient.connect()`, filled in
    /// afterwards. Maps an incoming push (`changedAccounts`) to a local account, see
    /// NotificationServiceExtension.
    var accountId: String?
    /// Cached mailbox id of the inbox - saves the NotificationServiceExtension the
    /// `fetchMailboxes()` roundtrip within the tight ~30s time budget. Refreshed on every
    /// regular `refreshMailboxes()` of the app; if it ever becomes stale (mailbox recreated),
    /// the query built on it simply fails and the candidate is skipped - no special case
    /// needed.
    var inboxMailboxId: String?
    /// nil = account predates this feature -> show mailbox section collapsed.
    var mailboxSectionCollapsed: Bool?
    /// Ids of the mailboxes whose children are folded away in the mailbox list (#4).
    /// A list rather than a Set so it survives `Codable` as plain JSON; the tree builder
    /// turns it back into a Set for lookup. Ids of mailboxes that no longer exist are
    /// harmless - nothing ever looks them up.
    var collapsedMailboxIds: [String]?
    /// Manual order in the account list (see ManageAccountsView). nil = legacy account,
    /// falls back in `bootstrap()` to the previous load/creation order.
    var sortOrder: Int?
    /// JMAP `Email` state (RFC 8620 §5.2) as of the last push this device
    /// successfully processed for this account - set by
    /// `JMAPClient.processPush` (see #2, #6). Lets a push ask the server
    /// specifically "what mail was *created* since then" instead of inferring
    /// "genuinely new" from the newest unread inbox mail's identity: any change
    /// that only touches an existing mail (marked read/unread, moved to
    /// trash/junk, ...) is structurally excluded rather than needing to be
    /// separately special-cased. nil until the first push for this account -
    /// that round only establishes the baseline and deliberately reports no mail,
    /// since with nothing to diff against it couldn't tell a just-arrived mail from
    /// one that has sat unread for weeks. Same for an invalidated state later on.
    var pushEmailState: String?
    /// Origins besides `host` the user allowed this account's password to go to, as
    /// `CredentialOrigin.description` - for providers whose session names other servers.
    var approvedOrigins: [String]?

    var approvedCredentialOrigins: Set<CredentialOrigin> {
        Set((approvedOrigins ?? []).compactMap { CredentialOrigin($0) })
    }
}

extension StoredAccount {
    /// Identifies the account on this device - unlike the JMAP `accountId`, which is only
    /// unique per server. Same value as `AppState.AccountSession.id`.
    var key: String { KeychainStore.accountKey(host: host, email: email) }
}

/// Locally imported S/MIME certificate along with key (.p12/.pfx) for signing
/// outgoing mail of an account (see SMIMEOutgoingSigner, AccountDetailView).
struct SMIMECertRecord: Codable, Equatable {
    var p12Data: Data
    var passphrase: String
    var commonName: String?
    var email: String?
    var notAfter: Date?
}

/// On-disk half of `StoredAccount` that's safe - and useful - to sync across the user's
/// devices via iCloud Keychain (see #1): credentials plus a few small UI preferences. Kept
/// private to `KeychainStore` - callers only ever see the merged `StoredAccount`.
private struct SyncedAccountFields: Codable {
    var host: String
    var email: String
    var password: String
    var notificationsEnabled: Bool?
    var sortOrder: Int?
    var mailboxSectionCollapsed: Bool?
    var collapsedMailboxIds: [String]?
    /// Synced with the password it is about: another device would only ask again.
    var approvedOrigins: [String]?
}

/// On-disk half of `StoredAccount` that must stay local to this device (see #1) - push
/// subscription bookkeeping and cached ids only valid for the device that created them.
/// Syncing them would let two devices' independent registrations overwrite each other and
/// both would lose push (the same failure mode as the same-device race guarded against in
/// `AppState.ensurePushSubscriptions()`, just across devices instead of across launches).
/// Linked back to its `SyncedAccountFields` counterpart by `key`
/// (`KeychainStore.accountKey(host:email:)`, the same identity `AppState` uses for an
/// `AccountSession`) since the two live in separate Keychain items.
private struct LocalAccountFields: Codable, Equatable {
    var key: String
    var pushSubscriptionId: String?
    var pushSubscriptionExpires: Date?
    var pushRelaySubscriptionId: String?
    var pushSubscriptionPendingSince: Date?
    var accountId: String?
    var inboxMailboxId: String?
    /// Not named in the #1 field split (added afterwards), but device-specific for the same
    /// reason as the others: each device tracks its own last-processed push state.
    var pushEmailState: String?

    /// The app holds the accounts in memory from launch on and doesn't see what the
    /// NotificationServiceExtension records in the meantime. These two values therefore
    /// come from the Keychain when the app saves its copy.
    func keepingExtensionChanges(from stored: LocalAccountFields?) -> LocalAccountFields {
        guard let stored else { return self }
        var result = self
        // Only the extension advances this. An older state would make the next push report
        // mail again that was already announced.
        result.pushEmailState = stored.pushEmailState ?? pushEmailState
        // Confirmed by the extension. The expiry tells apart a new subscription for which
        // the server reused the id; it is still missing if the confirmation came in before
        // the app had saved the subscription at all.
        if let pushSubscriptionId, stored.pushSubscriptionId == pushSubscriptionId,
           stored.pushSubscriptionPendingSince == nil,
           stored.pushSubscriptionExpires == nil || stored.pushSubscriptionExpires == pushSubscriptionExpires {
            result.pushSubscriptionPendingSince = nil
        }
        return result
    }
}

/// The Security calls `KeychainStore` is built on. Replaceable, because the real ones need
/// a signed build: the tests check the access groups and migrations against a stand-in.
struct KeychainAPI {
    var add: (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }
    var update: (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) }
    var delete: (CFDictionary) -> OSStatus = { SecItemDelete($0) }
    var copyMatching: (CFDictionary) -> (status: OSStatus, result: AnyObject?) = { query in
        var result: AnyObject?
        let status = SecItemCopyMatching(query, &result)
        return (status, result)
    }
}

struct KeychainStore {
    /// Shared Keychain access group (app + both extensions, see the Keychain Sharing
    /// capability of the targets). The entitlements spell it
    /// `$(AppIdentifierPrefix)land.temmi.barker.shared`, and Xcode fills in the prefix
    /// itself; SecItem queries need it written out. Each target's Info.plist carries it
    /// as `KeychainAccessGroup`, built from `DEVELOPMENT_TEAM`, so a fork changes its
    /// team in one place instead of also here (for this team the app identifier prefix
    /// is the team id).
    static let sharedAccessGroup = accessGroup(
        fromInfoValue: Bundle.main.object(forInfoDictionaryKey: "KeychainAccessGroup") as? String
    )

    /// The app's own access group, which the extensions are not in: its application
    /// identifier, a group every signed app belongs to without an entitlement. Has to be
    /// named in every write - an item added without a group lands in the *first* group of
    /// the entitlements, which is the shared one. Only the app's Info.plist carries it.
    static let privateAccessGroup = accessGroup(
        fromInfoValue: Bundle.main.object(forInfoDictionaryKey: "KeychainPrivateAccessGroup") as? String
    )

    /// Sharing with the notification extensions requires a configured signing team.
    static func accessGroup(fromInfoValue value: String?) -> String? {
        guard let value, !value.isEmpty, !value.hasPrefix("."), !value.contains("$(") else {
            return nil
        }
        return value
    }

    /// Category identifier for the HTML preview (NotificationContentExtension) - must match
    /// `UNNotificationExtensionCategory` in its Info.plist.
    static let mailPreviewCategory = "MAIL_PREVIEW"

    private let service = "land.temmi.barker.account"
    /// Now the *synced* half of the accounts (see #1) - unchanged key string so existing
    /// items (from before #1, unsplit, local-only) are still found by `loadLegacyUnsplitAccounts`.
    private let accountsKey = "accounts"
    /// The local-device half of the accounts (see #1). Never synchronizable.
    private let localAccountsKey = "accounts-local"
    private let legacyKey = "default"
    /// Where the accounts live - shared with the extensions.
    private let accessGroup: String?
    /// Where the S/MIME certificates and the relay token live - the app only.
    private let privateAccessGroup: String?
    private let api: KeychainAPI

    init(
        accessGroup: String? = nil,
        privateAccessGroup: String? = KeychainStore.privateAccessGroup,
        api: KeychainAPI = KeychainAPI()
    ) {
        self.accessGroup = accessGroup
        self.privateAccessGroup = privateAccessGroup
        self.api = api
    }

    // MARK: - Accounts

    /// Links an account's synced fields to its separate local-device fields (see
    /// `SyncedAccountFields`/`LocalAccountFields`) - the same identity `AppState` uses for an
    /// `AccountSession`, so both layers agree on which local record belongs to which synced one.
    static func accountKey(host: String, email: String) -> String {
        "\(email.lowercased())|\(host.lowercased())"
    }

    func loadAccounts() -> [StoredAccount] {
        if let list = loadSplitAccounts(accessGroup: accessGroup) { return list }
        // Migration into the split representation (see #1): no local item yet, so `accountsKey`
        // still holds the old, unsplit format, or another device's synced list. Read once,
        // then persist split going forward.
        if let list = loadLegacyUnsplitAccounts(accessGroup: accessGroup) {
            saveAccounts(list)
            return list
        }
        // Migration from the single-account version
        if let single = loadLegacySingleAccount(accessGroup: accessGroup) { return [single] }
        // Migration to the shared access group: existing accounts are still in the Keychain
        // without an access group and would no longer be found by a group-filtered query
        // (looks like a logout). Read once without a filter and immediately rewrite with the
        // access group set - in whichever format (split or not) they're still stored in.
        if accessGroup != nil {
            if let list = loadSplitAccounts(accessGroup: nil) {
                saveAccounts(list)
                return list
            }
            if let list = loadLegacyUnsplitAccounts(accessGroup: nil) {
                saveAccounts(list)
                return list
            }
            if let single = loadLegacySingleAccount(accessGroup: nil) { return [single] }
        }
        return []
    }

    /// The old item is only deleted once the account can be read back in the new format:
    /// until then it is the only copy.
    private func loadLegacySingleAccount(accessGroup: String?) -> StoredAccount? {
        guard let data = read(legacyKey, accessGroup: accessGroup),
              let single = try? JSONDecoder().decode(StoredAccount.self, from: data) else { return nil }
        saveAccounts([single])
        if loadSplitAccounts(accessGroup: self.accessGroup) == [single] {
            delete(legacyKey, accessGroup: accessGroup)
        }
        return single
    }

    /// Already-migrated representation (see #1): the synced item plus its separate,
    /// non-synced local counterpart, joined by `accountKey(host:email:)`. `nil` (rather than
    /// `[]`) when either half is missing, so callers can tell "nothing migrated yet" apart
    /// from "migrated, zero accounts".
    private func loadSplitAccounts(accessGroup: String?) -> [StoredAccount]? {
        guard let localData = read(localAccountsKey, accessGroup: accessGroup),
              let localList = try? JSONDecoder().decode([LocalAccountFields].self, from: localData),
              let syncedData = read(accountsKey, accessGroup: accessGroup, matchAnySynchronizable: true),
              let synced = try? JSONDecoder().decode([SyncedAccountFields].self, from: syncedData)
        else { return nil }
        // `uniquingKeysWith` (last wins) rather than `uniqueKeysWithValues`, which would trap
        // on a duplicate key - malformed persisted state should degrade gracefully like
        // everywhere else in this file (`try?`), not crash the app or the NotificationServiceExtension.
        let localByKey = Dictionary(localList.map { ($0.key, $0) }, uniquingKeysWith: { _, new in new })
        return synced.map { fields in
            let local = localByKey[Self.accountKey(host: fields.host, email: fields.email)]
            return StoredAccount(
                host: fields.host, email: fields.email, password: fields.password,
                notificationsEnabled: fields.notificationsEnabled,
                pushSubscriptionId: local?.pushSubscriptionId,
                pushSubscriptionExpires: local?.pushSubscriptionExpires,
                pushRelaySubscriptionId: local?.pushRelaySubscriptionId,
                pushSubscriptionPendingSince: local?.pushSubscriptionPendingSince,
                accountId: local?.accountId,
                inboxMailboxId: local?.inboxMailboxId,
                mailboxSectionCollapsed: fields.mailboxSectionCollapsed,
                collapsedMailboxIds: fields.collapsedMailboxIds,
                sortOrder: fields.sortOrder,
                pushEmailState: local?.pushEmailState,
                approvedOrigins: fields.approvedOrigins
            )
        }
    }

    /// Pre-#1 combined format: every field (synced and device-specific alike) as one blob
    /// under `accountsKey`, without `kSecAttrSynchronizable`.
    ///
    /// Next to it, the synced list of another device that has already been updated may have
    /// arrived. Both are then joined, because the result replaces the synced list on every
    /// device: with only one of them, the accounts only the other one has would be lost.
    /// Where both know an account, the synced fields win - they were written later.
    private func loadLegacyUnsplitAccounts(accessGroup: String?) -> [StoredAccount]? {
        func list(synchronizable: Bool) -> [StoredAccount]? {
            read(accountsKey, accessGroup: accessGroup, synchronizable: synchronizable)
                .flatMap { try? JSONDecoder().decode([StoredAccount].self, from: $0) }
        }
        guard let synced = list(synchronizable: true) else { return list(synchronizable: false) }
        guard let own = list(synchronizable: false) else { return synced }
        let ownByKey = Dictionary(own.map { ($0.key, $0) }, uniquingKeysWith: { _, new in new })
        let syncedKeys = Set(synced.map(\.key))
        return synced.map { account in
            guard var merged = ownByKey[account.key] else { return account }
            merged.password = account.password
            merged.notificationsEnabled = account.notificationsEnabled
            merged.sortOrder = account.sortOrder
            merged.mailboxSectionCollapsed = account.mailboxSectionCollapsed
            merged.collapsedMailboxIds = account.collapsedMailboxIds
            merged.approvedOrigins = account.approvedOrigins
            return merged
        } + own.filter { !syncedKeys.contains($0.key) }
    }

    /// Replaces the whole account list, so it is for the app alone, which owns that list.
    /// The NotificationServiceExtension works from a copy that can be outdated by the time
    /// the mail server has answered; it uses `recordConfirmedPushSubscription` and
    /// `recordPushEmailState` instead.
    func saveAccounts(_ accounts: [StoredAccount]) {
        let stored = Dictionary(
            (loadLocalFields() ?? []).map { ($0.key, $0) }, uniquingKeysWith: { _, new in new }
        )
        let synced = accounts.map {
            SyncedAccountFields(
                host: $0.host, email: $0.email, password: $0.password,
                notificationsEnabled: $0.notificationsEnabled, sortOrder: $0.sortOrder,
                mailboxSectionCollapsed: $0.mailboxSectionCollapsed,
                collapsedMailboxIds: $0.collapsedMailboxIds,
                approvedOrigins: $0.approvedOrigins
            )
        }
        let local = accounts.map { account in
            LocalAccountFields(
                key: account.key,
                pushSubscriptionId: account.pushSubscriptionId,
                pushSubscriptionExpires: account.pushSubscriptionExpires,
                pushRelaySubscriptionId: account.pushRelaySubscriptionId,
                pushSubscriptionPendingSince: account.pushSubscriptionPendingSince,
                accountId: account.accountId, inboxMailboxId: account.inboxMailboxId,
                pushEmailState: account.pushEmailState
            ).keepingExtensionChanges(from: stored[account.key])
        }
        // Local item written first, deliberately: NotificationServiceExtension can get here
        // through a migration in `loadAccounts()`, under a tight ~30s time/memory budget,
        // and can be suspended mid-call. If that happens
        // between the two writes below, whichever item was written *second* is the one that
        // might still hold stale content - writing local first means an interruption leaves
        // the (already-existing, unchanged) synced item intact, so `loadSplitAccounts` still
        // finds both halves and never has to fall back to treating the synced-only blob as the
        // legacy unsplit format (which would decode fine - it's a field subset - but silently
        // wipe every local field with nil, e.g. resetting `pushEmailState` mid-flight).
        // Both writes are also skipped entirely when their half is unchanged (e.g.
        // a renewed push subscription only touches the local half) - with sorted keys the
        // encoding of unchanged values is always the same, so a byte comparison against what's
        // currently stored reliably detects "nothing to do" here and avoids both the extra
        // Keychain write and, for the synced half, needless iCloud Keychain sync churn.
        if let localData = try? Self.encoder.encode(local),
           localData != read(localAccountsKey, accessGroup: accessGroup) {
            write(localAccountsKey, localData, accessGroup: accessGroup)
        }
        // kSecAttrAccessible stays AfterFirstUnlock (see `write`); any `...ThisDeviceOnly`
        // variant is incompatible with Synchronizable.
        if let syncedData = try? Self.encoder.encode(synced) {
            if syncedData != read(accountsKey, accessGroup: accessGroup, synchronizable: true) {
                write(accountsKey, syncedData, accessGroup: accessGroup, synchronizable: true)
            } else {
                // Nothing to write, so nothing cleans up either: a local-only item left
                // beside the synced one could be read in its place with outdated accounts.
                delete(accountsKey, accessGroup: accessGroup)
            }
        }
    }

    /// Without `.sortedKeys` the order of the keys differs from one process to the next.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    // MARK: - Push state (NotificationServiceExtension)

    /// Records that the mail server accepted the verification code for `subscriptionId`.
    ///
    /// - Parameter previousId: The subscription the account had before the server was asked.
    ///   If it has another one by now, the app replaced or dropped it in the meantime, and
    ///   that newer state stays.
    func recordConfirmedPushSubscription(
        _ subscriptionId: String, replacing previousId: String?, for account: StoredAccount
    ) {
        updateLocalFields(of: account) { local in
            guard local.pushSubscriptionId == subscriptionId || local.pushSubscriptionId == previousId else { return }
            if local.pushSubscriptionId != subscriptionId {
                local.pushSubscriptionId = subscriptionId
                // Unknown for an adopted subscription, see `JMAPClient.confirmPushSubscription`.
                local.pushRelaySubscriptionId = nil
            }
            local.pushSubscriptionPendingSince = nil
        }
    }

    /// Records the `Email` state up to which a push was processed for this account.
    func recordPushEmailState(_ state: String, for account: StoredAccount) {
        updateLocalFields(of: account) { $0.pushEmailState = state }
    }

    /// Changes one account's record in the local item, read fresh and written right back.
    /// Never writes the synced item: it holds the account list and the passwords, and a
    /// stale copy written there would bring back a removed account or an old password on
    /// every device. An account that is no longer in that list is left alone.
    private func updateLocalFields(of account: StoredAccount, _ change: (inout LocalAccountFields) -> Void) {
        guard let syncedData = read(accountsKey, accessGroup: accessGroup, matchAnySynchronizable: true),
              let synced = try? JSONDecoder().decode([SyncedAccountFields].self, from: syncedData),
              synced.contains(where: { Self.accountKey(host: $0.host, email: $0.email) == account.key }),
              var list = loadLocalFields() else { return }
        let index: Int
        if let existing = list.lastIndex(where: { $0.key == account.key }) {
            index = existing
        } else {
            // Synced from another device and not opened by the app here yet.
            list.append(LocalAccountFields(key: account.key))
            index = list.endIndex - 1
        }
        let before = list[index]
        change(&list[index])
        guard list[index] != before, let data = try? Self.encoder.encode(list) else { return }
        write(localAccountsKey, data, accessGroup: accessGroup)
    }

    private func loadLocalFields() -> [LocalAccountFields]? {
        guard let data = read(localAccountsKey, accessGroup: accessGroup) else { return nil }
        return try? JSONDecoder().decode([LocalAccountFields].self, from: data)
    }

    // MARK: - App-only secrets (S/MIME certificates, push relay token)

    // Unlike `accounts`, these are not shared with the extensions: they never send mail or
    // talk to the relay, and should not be able to read the certificate's private key and
    // passphrase or the relay token.

    private func smimeCertKey(accountId: String) -> String { "smime-cert-\(accountId)" }

    /// False if the certificate could not be stored.
    @discardableResult
    func saveSMIMECert(_ record: SMIMECertRecord, accountId: String) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        return writeSecret(smimeCertKey(accountId: accountId), data) == errSecSuccess
    }

    func loadSMIMECert(accountId: String) -> SMIMECertRecord? {
        guard let data = readSecret(smimeCertKey(accountId: accountId)) else { return nil }
        return try? JSONDecoder().decode(SMIMECertRecord.self, from: data)
    }

    func deleteSMIMECert(accountId: String) {
        // Without a group this covers every group the app is in, so a copy that has not
        // been moved out of the shared one goes too.
        delete(smimeCertKey(accountId: accountId), accessGroup: nil)
    }

    // MARK: - Link tapped in the notification preview

    private static let previewLinkKey = "preview-link"

    /// In the shared group, the only storage the preview has in common with the app.
    func savePreviewLink(_ link: PreviewLink) {
        guard let data = try? JSONEncoder().encode(link) else { return }
        _ = write(Self.previewLinkKey, data, accessGroup: accessGroup, thisDeviceOnly: true)
    }

    /// The link tapped in the preview of this notification, if there is one. It is gone
    /// afterwards, whether it was still valid or not.
    func takePreviewLink(notificationId: String, now: Date = Date()) -> URL? {
        guard let data = read(Self.previewLinkKey, accessGroup: accessGroup) else { return nil }
        delete(Self.previewLinkKey, accessGroup: accessGroup)
        guard let link = try? JSONDecoder().decode(PreviewLink.self, from: data),
              link.belongs(toNotification: notificationId, at: now) else { return nil }
        return link.url
    }

    // Kept together in one local item so a token always belongs to its URL.
    func loadPushRelaySettings() -> Data? {
        readSecret("push-relay")
    }

    func savePushRelaySettings(_ data: Data) -> Bool {
        writeSecret("push-relay", data) == errSecSuccess
    }

    /// Falls back to any group the app is in: earlier versions stored these items in the
    /// shared group, and they stay readable there until `isolateSecrets` has moved them.
    private func readSecret(_ key: String) -> Data? {
        read(key, accessGroup: privateAccessGroup) ?? read(key, accessGroup: nil)
    }

    private func writeSecret(_ key: String, _ data: Data) -> OSStatus {
        let status = write(key, data, accessGroup: privateAccessGroup, thisDeviceOnly: true)
        if status == errSecSuccess { deleteSharedCopy(ofSecret: key) }
        return status
    }

    /// Only call once the private item exists.
    private func deleteSharedCopy(ofSecret key: String) {
        guard let privateAccessGroup, let accessGroup, accessGroup != privateAccessGroup else { return }
        delete(key, accessGroup: accessGroup)
    }

    /// Brings certificates and relay settings written by earlier versions up to date:
    ///
    /// - They ended up in the group shared with the extensions. The private copy is written
    ///   and read back before the shared one is deleted, so a failure or an interruption
    ///   leaves at least one of them; the next launch picks it up again.
    /// - They were stored as `AfterFirstUnlock`, which an encrypted backup carries over to
    ///   another device. That attribute is changed in place.
    func isolateSecrets(accountIds: [String]) {
        for key in ["push-relay"] + accountIds.map(smimeCertKey) {
            moveToPrivateGroup(key)
            let status = api.update(
                baseQuery(key, accessGroup: nil) as CFDictionary,
                [kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary
            )
            if status != errSecSuccess, status != errSecItemNotFound {
                Logger.accounts.error("Keychain: \(key) konnte nicht auf dieses Gerät beschränkt werden (\(status))")
            }
        }
    }

    private func moveToPrivateGroup(_ key: String) {
        guard let privateAccessGroup, let accessGroup, accessGroup != privateAccessGroup,
              let shared = read(key, accessGroup: accessGroup) else { return }
        // A private item is always the newer one: once it exists, nothing writes to the
        // shared group anymore.
        if read(key, accessGroup: privateAccessGroup) == nil {
            guard write(key, shared, accessGroup: privateAccessGroup, thisDeviceOnly: true) == errSecSuccess,
                  read(key, accessGroup: privateAccessGroup) == shared else {
                Logger.accounts.error("Keychain: \(key) konnte nicht in die private Gruppe verschoben werden")
                return
            }
        }
        deleteSharedCopy(ofSecret: key)
    }

    // MARK: - Keychain basics

    private func baseQuery(_ key: String, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    /// - Parameter matchAnySynchronizable: Synchronizable and non-synchronizable items are two
    ///   separate Keychain namespaces (see #1) - a query without `kSecAttrSynchronizable` only
    ///   ever matches the non-synchronizable one. Pass `true` for a key that may have been
    ///   written either way (e.g. `accountsKey`, migrated from local-only to synchronizable in
    ///   place), so an existing item isn't missed regardless of which side it's currently on.
    /// - Parameter synchronizable: Which of the two to read otherwise.
    private func read(
        _ key: String, accessGroup: String?, matchAnySynchronizable: Bool = false, synchronizable: Bool = false
    ) -> Data? {
        var query = baseQuery(key, accessGroup: accessGroup)
        if matchAnySynchronizable {
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        } else if synchronizable {
            query[kSecAttrSynchronizable as String] = true
        }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = api.copyMatching(query as CFDictionary)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    /// Writes `data` under `key`, replacing whatever is there.
    ///
    /// Deliberately *not* delete-then-add. That order leaves a window in which the item
    /// does not exist at all, and since the write's result was never checked, a failed
    /// add after a successful delete silently took the accounts with it - the user's
    /// next launch would land on the login screen with nothing anywhere saying why. The
    /// new item is therefore created first and the stale one removed only afterwards, so
    /// no failure path can leave the Keychain emptier than it started.
    ///
    /// - Parameter synchronizable: Written as `kSecAttrSynchronizable` on the new item so
    ///   it syncs across the user's devices via iCloud Keychain (see #1). Synchronizable
    ///   and non-synchronizable items are separate namespaces, so writing one leaves the
    ///   other in place - which is what the cleanup at the end takes care of, turning a
    ///   pre-#1 local-only `accounts` item into a synchronizable one without leaving the
    ///   old local one behind.
    /// - Parameter thisDeviceOnly: Keeps the item out of backups restored to another device.
    ///   Can't be combined with `synchronizable`.
    /// - Returns: The status of the write, `errSecSuccess` when the data is stored.
    @discardableResult
    private func write(
        _ key: String, _ data: Data, accessGroup: String?, synchronizable: Bool = false,
        thisDeviceOnly: Bool = false
    ) -> OSStatus {
        var attributes = baseQuery(key, accessGroup: accessGroup)
        attributes[kSecValueData as String] = data
        // The accounts must stay AfterFirstUnlock - the `...ThisDeviceOnly` variants are
        // incompatible with `kSecAttrSynchronizable` (see #1).
        let accessible = thisDeviceOnly
            ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleAfterFirstUnlock
        attributes[kSecAttrAccessible as String] = accessible
        if synchronizable { attributes[kSecAttrSynchronizable as String] = true }

        var status = api.add(attributes as CFDictionary)
        if status == errSecDuplicateItem {
            // Already there in this namespace: update in place rather than replace, which
            // again avoids a moment with no item.
            var query = baseQuery(key, accessGroup: accessGroup)
            if synchronizable { query[kSecAttrSynchronizable as String] = true }
            status = api.update(
                query as CFDictionary,
                [kSecValueData as String: data, kSecAttrAccessible as String: accessible] as CFDictionary
            )
        }
        if status != errSecSuccess, synchronizable {
            // iCloud Keychain can be unavailable - switched off in Settings, or an Apple
            // Account that never enabled it. Syncing is then simply not on offer, but the
            // accounts still have to survive a restart on *this* device, so they go in
            // without the flag. A later successful synchronizable write cleans this item
            // up again in the step below.
            Logger.accounts.error("Keychain: synchronisierter Schreibvorgang für \(key) fehlgeschlagen (\(status)), weiche auf gerätelokal aus.")
            var local = attributes
            local[kSecAttrSynchronizable as String] = nil
            status = api.add(local as CFDictionary)
            if status == errSecDuplicateItem {
                status = api.update(
                    baseQuery(key, accessGroup: accessGroup) as CFDictionary,
                    [kSecValueData as String: data] as CFDictionary
                )
            }
            // Written locally, so the synchronizable cleanup below must not run - there is
            // no synchronizable item to keep, and the local one is now the only copy.
            return status
        }
        guard status == errSecSuccess else {
            Logger.accounts.error("Keychain-Schreibvorgang für \(key) fehlgeschlagen: \(status) (\(SecCopyErrorMessageString(status, nil) as String? ?? "unbekannt"))")
            return status
        }

        // Only now that the new item exists: drop the pre-#1 local-only counterpart. Not
        // the other way round - a device whose iCloud Keychain is off must not end up with
        // neither item.
        if synchronizable {
            var stale = baseQuery(key, accessGroup: accessGroup)
            stale[kSecAttrSynchronizable as String] = false
            _ = api.delete(stale as CFDictionary)
        }
        return status
    }

    private func delete(_ key: String, accessGroup: String?) {
        _ = api.delete(baseQuery(key, accessGroup: accessGroup) as CFDictionary)
    }
}
