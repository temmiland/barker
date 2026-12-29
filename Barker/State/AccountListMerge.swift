import Foundation

/// Combines the account list this app holds in memory with the one in the Keychain.
///
/// The Keychain item is shared by all of the user's devices through iCloud, and Barker can
/// stay in memory for days. Writing the list from memory as it is would delete an account
/// added on another device since, bring back one removed there, and undo a new password.
struct AccountListMerge {
    /// What to write.
    var accounts: [StoredAccount]
    /// What the next merge has to be given as `base`.
    var base: [StoredAccount]

    /// - Parameters:
    ///   - memory: The app's own list.
    ///   - base: The list as last read or written. What differs from it in `stored` was
    ///     changed elsewhere, what differs from it in `memory` was changed here.
    ///   - stored: The list in the Keychain right now.
    ///   - removedKey: The account being removed here. No other one is ever deleted.
    /// - Returns: nil if `memory` lacks an account it used to have although nobody removed
    ///   it - an incomplete state that must not be written.
    init?(memory: [StoredAccount], base: [StoredAccount], stored: [StoredAccount], removing removedKey: String? = nil) {
        let baseByKey = Dictionary(base.map { ($0.key, $0) }, uniquingKeysWith: { _, new in new })
        let storedByKey = Dictionary(stored.map { ($0.key, $0) }, uniquingKeysWith: { _, new in new })
        let memoryKeys = Set(memory.map(\.key))

        var removedElsewhere: [StoredAccount] = []
        var result: [StoredAccount] = []
        for var account in memory {
            let known = baseByKey[account.key]
            if let current = storedByKey[account.key] {
                if let known { account.adoptChanges(from: current, since: known) }
            } else if let known, !stored.isEmpty {
                // An empty list also is what an unreadable Keychain looks like, so it
                // doesn't count as "all removed".
                removedElsewhere.append(known)
                continue
            }
            result.append(account)
        }
        for account in stored where !memoryKeys.contains(account.key) && account.key != removedKey {
            guard removedKey != nil || baseByKey[account.key] == nil else { return nil }
            result.append(account)
        }
        accounts = result
        // Remembered as known for as long as memory still has them, or the next merge would
        // take them for accounts just added here.
        self.base = result + removedElsewhere
    }
}

private extension StoredAccount {
    /// Takes over the synced fields that were changed elsewhere and not here.
    mutating func adoptChanges(from stored: StoredAccount, since base: StoredAccount) {
        adopt(\.password, from: stored, since: base)
        adopt(\.notificationsEnabled, from: stored, since: base)
        adopt(\.sortOrder, from: stored, since: base)
        adopt(\.mailboxSectionCollapsed, from: stored, since: base)
        adopt(\.collapsedMailboxIds, from: stored, since: base)
        adopt(\.approvedOrigins, from: stored, since: base)
    }

    mutating func adopt<Value: Equatable>(
        _ field: WritableKeyPath<StoredAccount, Value>, from stored: StoredAccount, since base: StoredAccount
    ) {
        if self[keyPath: field] == base[keyPath: field] { self[keyPath: field] = stored[keyPath: field] }
    }
}
