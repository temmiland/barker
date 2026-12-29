import Foundation
import Security
@testable import Barker

/// In-memory stand-in for the data protection Keychain, for unsigned test runs. Models what
/// `KeychainStore` relies on: an item is identified by service, account, access group and
/// synchronizable; one added without a group lands in the first group; a query without a
/// group covers all of them; a query without synchronizable only finds local items.
final class FakeKeychain {
    struct Item: Equatable {
        var service: String
        var account: String
        var group: String
        var synchronizable: Bool
        var data: Data
        var accessible: String
    }

    /// The process's access groups in entitlement order.
    let groups: [String]
    var items: [Item] = []
    /// Accounts (`kSecAttrAccount`) written to, by add or update.
    private(set) var writes: [String] = []
    /// Makes every add fail with this status.
    var addFailure: OSStatus?

    init(groups: [String]) {
        self.groups = groups
    }

    var api: KeychainAPI {
        KeychainAPI(
            add: { self.add($0 as! [String: Any]) },
            update: { self.update($0 as! [String: Any], $1 as! [String: Any]) },
            delete: { self.delete($0 as! [String: Any]) },
            copyMatching: { self.copyMatching($0 as! [String: Any]) }
        )
    }

    func stored(_ account: String) -> [Item] { items.filter { $0.account == account } }

    private func matches(_ item: Item, _ query: [String: Any]) -> Bool {
        guard item.service == query[kSecAttrService as String] as? String,
              item.account == query[kSecAttrAccount as String] as? String,
              groups.contains(item.group) else { return false }
        if let group = query[kSecAttrAccessGroup as String] as? String, group != item.group { return false }
        if query[kSecAttrSynchronizable as String] as? String == kSecAttrSynchronizableAny as String { return true }
        return item.synchronizable == (query[kSecAttrSynchronizable as String] as? Bool ?? false)
    }

    private func add(_ attributes: [String: Any]) -> OSStatus {
        if let addFailure { return addFailure }
        let group = attributes[kSecAttrAccessGroup as String] as? String ?? groups[0]
        guard groups.contains(group) else { return errSecMissingEntitlement }
        var target = attributes
        target[kSecAttrAccessGroup as String] = group
        guard !items.contains(where: { matches($0, target) }) else { return errSecDuplicateItem }
        let item = Item(
            service: attributes[kSecAttrService as String] as! String,
            account: attributes[kSecAttrAccount as String] as! String,
            group: group,
            synchronizable: attributes[kSecAttrSynchronizable as String] as? Bool ?? false,
            data: attributes[kSecValueData as String] as! Data,
            accessible: attributes[kSecAttrAccessible as String] as! String
        )
        items.append(item)
        writes.append(item.account)
        return errSecSuccess
    }

    private func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
        let indices = items.indices.filter { matches(items[$0], query) }
        guard !indices.isEmpty else { return errSecItemNotFound }
        for index in indices {
            if let data = changes[kSecValueData as String] as? Data { items[index].data = data }
            if let accessible = changes[kSecAttrAccessible as String] as? String { items[index].accessible = accessible }
            writes.append(items[index].account)
        }
        return errSecSuccess
    }

    private func delete(_ query: [String: Any]) -> OSStatus {
        let before = items.count
        items.removeAll { matches($0, query) }
        return items.count < before ? errSecSuccess : errSecItemNotFound
    }

    private func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        guard let item = items.first(where: { matches($0, query) }) else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, item.data as NSData)
    }
}
