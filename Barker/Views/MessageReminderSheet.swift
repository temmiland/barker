import SwiftUI

struct MessageReminderSheet: View {
    @Environment(\.dismiss) private var dismiss

    let email: Email
    let accountId: String
    let onChange: (Date?) -> Void

    @State private var existingReminder: MessageReminderRecord?
    @State private var customDate = Self.defaultCustomDate
    @State private var isWorking = false
    @State private var errorMessage: String?

    private static var defaultCustomDate: Date {
        let raw = Date().addingTimeInterval(60 * 60)
        let calendar = Calendar.current
        let minute = calendar.component(.minute, from: raw)
        return calendar.date(byAdding: .minute, value: 5 - minute % 5, to: raw) ?? raw
    }

    private var tonight: Date? {
        let calendar = Calendar.current
        guard let date = calendar.date(bySettingHour: 20, minute: 0, second: 0, of: Date()),
              date.timeIntervalSinceNow > 60 else { return nil }
        return date
    }

    private var tomorrowMorning: Date {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86_400)
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }

    var body: some View {
        NavigationStack {
            Form {
                if let existingReminder {
                    Section(String(localized: "Aktuelle Erinnerung")) {
                        LabeledContent(String(localized: "Zeitpunkt")) {
                            Text(existingReminder.scheduledAt.formatted(date: .abbreviated, time: .shortened))
                        }
                        Button(String(localized: "Erinnerung entfernen"), role: .destructive) {
                            removeReminder()
                        }
                        .disabled(isWorking)
                    }
                }

                Section(String(localized: "Schnellauswahl")) {
                    presetButton(String(localized: "In einer Stunde"), date: Date().addingTimeInterval(60 * 60))
                    if let tonight {
                        presetButton(String(localized: "Heute Abend"), date: tonight)
                    }
                    presetButton(String(localized: "Morgen"), date: tomorrowMorning)
                }

                Section(String(localized: "Eigener Zeitpunkt")) {
                    DatePicker(
                        String(localized: "Datum und Uhrzeit"),
                        selection: $customDate,
                        in: Date().addingTimeInterval(60)...,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    Button(existingReminder == nil ? String(localized: "Erinnerung erstellen") : String(localized: "Erinnerung ändern")) {
                        schedule(at: customDate)
                    }
                    .disabled(isWorking)
                }
            }
            .navigationTitle(String(localized: "Erinnerung"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Abbrechen")) { dismiss() }
                        .disabled(isWorking)
                }
            }
            .overlay {
                if isWorking {
                    ProgressView()
                }
            }
            .alert(String(localized: "Erinnerung fehlgeschlagen"), isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button(String(localized: "OK")) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .task {
                existingReminder = await MessageReminderStore.shared.reminder(
                    accountId: accountId,
                    emailId: email.id
                )
                if let existingReminder {
                    customDate = existingReminder.scheduledAt
                }
            }
        }
    }

    private func presetButton(_ title: String, date: Date) -> some View {
        Button {
            schedule(at: date)
        } label: {
            HStack {
                Text(title)
                Spacer()
                Text(date.formatted(date: .abbreviated, time: .shortened))
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(isWorking)
    }

    private func schedule(at date: Date) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task {
            do {
                let reminder = try await MessageReminderStore.shared.schedule(
                    email: email,
                    accountId: accountId,
                    at: date
                )
                existingReminder = reminder
                onChange(reminder.scheduledAt)
                isWorking = false
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isWorking = false
            }
        }
    }

    private func removeReminder() {
        guard !isWorking else { return }
        isWorking = true
        Task {
            await MessageReminderStore.shared.remove(accountId: accountId, emailId: email.id)
            existingReminder = nil
            onChange(nil)
            isWorking = false
            dismiss()
        }
    }
}
