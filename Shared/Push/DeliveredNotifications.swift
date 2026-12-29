import Foundation
import UserNotifications

/// Which mail a delivered notification is about. `NotificationService` writes it into
/// `userInfo`; the long-press preview, the cleanup and the duplicate check read it back.
struct NotificationTag: Equatable {
    var emailId: String
    /// `StoredAccount.key`. nil on notifications delivered before this field existed.
    var accountKey: String?
    /// JMAP `accountId`, only unique per server: two accounts on different servers can
    /// share it. Read only when there is no `accountKey`.
    var jmapAccountId: String?

    private static let emailIdKey = "emailId"
    private static let accountKeyKey = "accountKey"
    private static let jmapAccountIdKey = "accountId"

    init(emailId: String, account: StoredAccount) {
        self.emailId = emailId
        accountKey = account.key
        jmapAccountId = account.accountId
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let emailId = userInfo[Self.emailIdKey] as? String else { return nil }
        self.emailId = emailId
        accountKey = userInfo[Self.accountKeyKey] as? String
        jmapAccountId = userInfo[Self.jmapAccountIdKey] as? String
    }

    func write(to content: UNMutableNotificationContent) {
        content.userInfo[Self.emailIdKey] = emailId
        content.userInfo[Self.accountKeyKey] = accountKey
        content.userInfo[Self.jmapAccountIdKey] = jmapAccountId
    }

    /// Never decided by `emailId` alone: JMAP ids are only unique within one account.
    func belongs(to account: StoredAccount) -> Bool {
        if let accountKey { return accountKey == account.key }
        guard let jmapAccountId, !jmapAccountId.isEmpty else { return false }
        return jmapAccountId == account.accountId
    }
}

// MARK: - Delivered-notification cleanup (see #24)

extension UNUserNotificationCenter {
    /// Clears the blank placeholder notifications the NotificationServiceExtension
    /// leaves behind when it suppresses a push that carried no new mail (see #6). It
    /// tries to take them away itself, but iOS only delivers a notification after the
    /// extension has handed its content back and may suspend the process immediately
    /// after, so that removal can lose the race - and the leftover then sits in the
    /// notification list as a bare "\u{00B7}" until something clears it (#58). The
    /// extension sweeps on its next push; this is the same sweep from the app side, so
    /// opening Barker also settles it rather than leaving it to whenever mail next
    /// arrives.
    func removeSuppressedNotifications() async {
        let stale = await deliveredNotifications()
            .filter { $0.request.content.userInfo["suppressed"] as? Bool == true }
            .map(\.request.identifier)
        guard !stale.isEmpty else { return }
        removeDeliveredNotifications(withIdentifiers: stale)
    }

    /// Removes delivered notifications belonging to the given mails - the counterpart
    /// to the `NotificationTag` that `NotificationService` applies to every
    /// notification it builds on delivery. Without this, a
    /// notification for a mail that's since been read/deleted/moved just sits in the
    /// Notification Center forever, since Apple never removes an already-shown alert
    /// on its own.
    ///
    /// Shared here in the app-and-extensions layer (rather than duplicated) so both
    /// the app - right after a local mutation, see `MessageListModel` - and the
    /// `NotificationServiceExtension` - cleaning up after a change made in another
    /// session, see `JMAPClient.processPush` - apply the exact same
    /// matching rule.
    ///
    /// The account is required, since JMAP only guarantees an `id` is unique *within*
    /// one account (see `NotificationTag.belongs(to:)`): matching on the mail id alone
    /// could clear another account's still-relevant notification.
    func removeDeliveredNotifications(forEmailIds emailIds: Set<String>, of account: StoredAccount) async {
        guard !emailIds.isEmpty else { return }
        let matches = await deliveredNotifications().filter { notification in
            guard let tag = NotificationTag(userInfo: notification.request.content.userInfo) else { return false }
            return emailIds.contains(tag.emailId) && tag.belongs(to: account)
        }
        guard !matches.isEmpty else { return }
        removeDeliveredNotifications(withIdentifiers: matches.map(\.request.identifier))
    }

    /// Removes every delivered mail notification of an account (`StoredAccount.key`) that
    /// is being removed: they show senders and subjects.
    func removeDeliveredNotifications(ofAccount accountKey: String) async {
        let matches = await deliveredNotifications().filter {
            NotificationTag(userInfo: $0.request.content.userInfo)?.accountKey == accountKey
        }
        guard !matches.isEmpty else { return }
        removeDeliveredNotifications(withIdentifiers: matches.map(\.request.identifier))
    }
}
