import Foundation
import UserNotifications

struct MessageReminderTarget: Codable, Hashable, Sendable {
    let accountId: String
    let emailId: String
}

struct MessageReminderRecord: Codable, Hashable, Sendable {
    let notificationId: String
    let target: MessageReminderTarget
    let scheduledAt: Date
}

enum MessageReminderError: LocalizedError {
    case notificationsDisabled
    case invalidDate

    var errorDescription: String? {
        switch self {
        case .notificationsDisabled:
            return String(localized: "Benachrichtigungen sind für Barker deaktiviert. Du kannst sie in den Systemeinstellungen erlauben.")
        case .invalidDate:
            return String(localized: "Der Erinnerungszeitpunkt muss in der Zukunft liegen.")
        }
    }
}

actor MessageReminderStore {
    static let shared = MessageReminderStore()
    static let categoryIdentifier = "MESSAGE_REMINDER"
    static let accountIdKey = "messageReminderAccountId"
    static let emailIdKey = "messageReminderEmailId"

    private let recordsKey = "messageReminderRecords"
    private let pendingTargetKey = "pendingMessageReminderTarget"
    private let defaults = UserDefaults.standard
    private let center = UNUserNotificationCenter.current()

    /// Returns mail ids whose reminder is still pending and removes stale local
    /// records in one notification-center round trip for the entire message list.
    func reminderEmailIds(accountId: String) async -> Set<String> {
        let pendingIds = Set(await center.pendingNotificationRequests().map(\.identifier))
        let accountRecords = records.filter { $0.value.target.accountId == accountId }
        var updated = records

        for (key, record) in accountRecords where !pendingIds.contains(record.notificationId) {
            updated[key] = nil
        }
        if updated != records {
            records = updated
        }

        return Set(accountRecords.values.compactMap { record in
            pendingIds.contains(record.notificationId) ? record.target.emailId : nil
        })
    }

    func reminder(accountId: String, emailId: String) async -> MessageReminderRecord? {
        let key = recordKey(accountId: accountId, emailId: emailId)
        guard let record = records[key] else { return nil }
        let pendingIds = Set(await center.pendingNotificationRequests().map(\.identifier))
        guard pendingIds.contains(record.notificationId) else {
            var updated = records
            updated[key] = nil
            records = updated
            return nil
        }
        return record
    }

    func schedule(email: Email, accountId: String, at date: Date) async throws -> MessageReminderRecord {
        guard date.timeIntervalSinceNow > 1 else { throw MessageReminderError.invalidDate }
        try await ensureAuthorization()

        let key = recordKey(accountId: accountId, emailId: email.id)
        let notificationId = records[key]?.notificationId ?? "message-reminder-\(UUID().uuidString)"
        let target = MessageReminderTarget(accountId: accountId, emailId: email.id)
        let record = MessageReminderRecord(
            notificationId: notificationId,
            target: target,
            scheduledAt: date
        )

        let content = UNMutableNotificationContent()
        content.title = String(localized: "Erinnerung: \(email.subjectDisplay)")
        content.body = email.fromDisplay
        content.sound = .default
        content.categoryIdentifier = Self.categoryIdentifier
        content.userInfo = [
            Self.accountIdKey: accountId,
            Self.emailIdKey: email.id
        ]

        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date
        )
        let request = UNNotificationRequest(
            identifier: notificationId,
            content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        )
        try await center.add(request)

        var updated = records
        updated[key] = record
        records = updated
        return record
    }

    func remove(accountId: String, emailId: String) {
        let key = recordKey(accountId: accountId, emailId: emailId)
        guard let record = records[key] else { return }
        center.removePendingNotificationRequests(withIdentifiers: [record.notificationId])
        center.removeDeliveredNotifications(withIdentifiers: [record.notificationId])
        var updated = records
        updated[key] = nil
        records = updated
    }

    func removeAll(accountId: String, emailIds: [String]? = nil) {
        let wantedIds = emailIds.map(Set.init)
        let matching = records.values.filter { record in
            record.target.accountId == accountId
                && (wantedIds == nil || wantedIds?.contains(record.target.emailId) == true)
        }
        let notificationIds = matching.map(\.notificationId)
        center.removePendingNotificationRequests(withIdentifiers: notificationIds)
        center.removeDeliveredNotifications(withIdentifiers: notificationIds)

        var updated = records
        for record in matching {
            updated[recordKey(accountId: accountId, emailId: record.target.emailId)] = nil
        }
        records = updated
    }

    func markDelivered(notificationId: String) {
        guard let entry = records.first(where: { $0.value.notificationId == notificationId }) else { return }
        var updated = records
        updated[entry.key] = nil
        records = updated
    }

    func queueNavigation(to target: MessageReminderTarget) {
        guard let data = try? JSONEncoder().encode(target) else { return }
        defaults.set(data, forKey: pendingTargetKey)
    }

    func pendingNavigationTarget() -> MessageReminderTarget? {
        guard let data = defaults.data(forKey: pendingTargetKey) else { return nil }
        return try? JSONDecoder().decode(MessageReminderTarget.self, from: data)
    }

    func clearPendingNavigationTarget() {
        defaults.removeObject(forKey: pendingTargetKey)
    }

    private func ensureAuthorization() async throws {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return
        case .notDetermined:
            guard try await center.requestAuthorization(options: [.alert, .sound, .badge]) else {
                throw MessageReminderError.notificationsDisabled
            }
        case .denied:
            throw MessageReminderError.notificationsDisabled
        @unknown default:
            throw MessageReminderError.notificationsDisabled
        }
    }

    private var records: [String: MessageReminderRecord] {
        get {
            guard let data = defaults.data(forKey: recordsKey) else { return [:] }
            return (try? JSONDecoder().decode([String: MessageReminderRecord].self, from: data)) ?? [:]
        }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: recordsKey)
            } else if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: recordsKey)
            }
        }
    }

    private func recordKey(accountId: String, emailId: String) -> String {
        "\(accountId)\u{1f}\(emailId)"
    }
}
