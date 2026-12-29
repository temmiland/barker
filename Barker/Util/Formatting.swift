import Foundation

enum MailDates {
    static var locale: Locale { .autoupdatingCurrent }

    private static let time: DateFormatter = make("jmm")
    private static let weekday: DateFormatter = make("EEEE")
    private static let shortDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter
    }()
    private static let full: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static func make(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(format)
        return formatter
    }

    /// Date column in the message list, like in Mail: time / yesterday / weekday / date.
    static func listLabel(_ date: Date?) -> String {
        guard let date else { return "" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return time.string(from: date) }
        if calendar.isDateInYesterday(date) { return String(localized: "Gestern") }
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: date),
            to: calendar.startOfDay(for: Date())
        ).day ?? 99
        if days >= 0 && days < 7 { return weekday.string(from: date) }
        return shortDate.string(from: date)
    }

    static func detailLabel(_ date: Date?) -> String {
        guard let date else { return "" }
        return full.string(from: date)
    }
}

extension Email {
    var isUnread: Bool { !(keywords?["$seen"] ?? false) }
    var isFlagged: Bool { keywords?["$flagged"] ?? false }
    var isDraft: Bool { keywords?["$draft"] ?? false }

    var fromDisplay: String { from?.first?.displayName ?? String(localized: "Unbekannter Absender") }

    var initials: String {
        let source: String
        if let name = from?.first?.name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            source = name
        } else {
            source = from?.first?.email ?? "?"
        }
        let letters = source.split(separator: " ").prefix(2).compactMap(\.first)
        return letters.isEmpty ? "?" : String(letters).uppercased()
    }

    var subjectDisplay: String {
        let trimmed = subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? String(localized: "(Kein Betreff)") : trimmed
    }

    var previewDisplay: String? {
        guard let preview else { return nil }
        let normalized = preview.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return normalized.isEmpty ? nil : normalized
    }

    var toLine: String {
        let names = (to ?? []).map(\.displayName)
        return names.isEmpty ? "" : names.joined(separator: ", ")
    }

}
