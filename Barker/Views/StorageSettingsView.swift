import SwiftUI

/// Controls offline storage - the counterpart to "Load Attachments and Originals"
/// in Mail. The message index is always complete and only appears here as
/// information; what's configurable is how much content is kept.
struct StorageSettingsView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.usesDesktopSettings) private var usesDesktopSettings
    @State private var preset = CachePolicy.activePreset
    @State private var usage: MailStore.CacheUsage?
    @State private var isClearing = false
    @State private var showClearConfirmation = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if usesDesktopSettings { desktopSettings }
            else { mobileSettings }
        }
        .confirmationDialog(
            String(localized: "Offline-Speicher leeren?"), isPresented: $showClearConfirmation, titleVisibility: .visible
        ) {
            Button(String(localized: "Leeren"), role: .destructive) {
                Task { await clear() }
            }
            Button(String(localized: "Abbrechen"), role: .cancel) {}
        } message: {
            Text(String(localized: "Nachrichteninhalte und Anhänge werden vom Gerät entfernt. Auf dem Server bleibt alles erhalten."))
        }
        .alert(String(localized: "Fehler"), isPresented: .init(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .task { await refreshUsage() }
    }

    private var desktopSettings: some View {
        DesktopSettingsPage(title: String(localized: "Offline-Speicher")) {
            DesktopSettingsGroup {
                DesktopSettingsRow(
                    title: String(localized: "Umfang"), subtitle: preset.subtitle, symbol: "internaldrive"
                ) {
                    Picker(String(localized: "Umfang"), selection: Binding(get: { preset }, set: selectPreset)) {
                        ForEach(CachePolicy.Preset.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
            }
            DesktopSettingsGroup(title: String(localized: "Belegt")) {
                desktopUsageRow(String(localized: "Nachrichtenindex"), value: indexUsage)
                Divider()
                desktopUsageRow(String(localized: "Nachrichteninhalte"), value: bodyUsage)
                Divider()
                desktopUsageRow(String(localized: "Anhänge"), value: attachmentUsage)
            }
            HStack {
                Spacer()
                clearButton
            }
        }
    }

    private var mobileSettings: some View {
        List {
            Section {
                ForEach(CachePolicy.Preset.allCases) { option in
                    Button { selectPreset(option) } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: preset == option ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(preset == option ? Color.accentColor : .secondary)
                                .font(.title3)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title)
                                    .foregroundStyle(.primary)
                                Text(option.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(preset == option ? .isSelected : [])
                }
            } header: {
                Text(String(localized: "Umfang"))
            } footer: {
                Text(String(localized: "Betreff, Absender und Vorschau aller E‑Mails werden immer offline vorgehalten und nie verworfen. Diese Einstellung bestimmt nur, wie viele vollständige Nachrichten und Anhänge zusätzlich gespeichert werden."))
            }

            Section(String(localized: "Belegt")) {
                usageRow(String(localized: "Nachrichtenindex"), value: indexUsage)
                usageRow(String(localized: "Nachrichteninhalte"), value: bodyUsage)
                usageRow(String(localized: "Anhänge"), value: attachmentUsage)
            }

            Section {
                clearButton
            } footer: {
                Text(String(localized: "Verwirft gespeicherte Nachrichteninhalte und Anhänge. Die E‑Mail-Liste bleibt vollständig; einzelne Nachrichten werden beim Öffnen neu geladen."))
            }
        }
        .navigationTitle(String(localized: "Offline-Speicher"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var clearButton: some View {
        Button(role: .destructive) {
            showClearConfirmation = true
        } label: {
            if isClearing { ProgressView() }
            else { Text(String(localized: "Offline-Speicher leeren")) }
        }
        .disabled(isClearing)
    }

    private var indexUsage: String? { usage.map { String(localized: "\($0.envelopeCount) E‑Mails") } }
    private var bodyUsage: String? {
        usage.map { String(localized: "\($0.bodyCount) E‑Mails") + ", " + Self.size($0.bodyBytes) }
    }
    private var attachmentUsage: String? { usage.map { Self.size($0.blobBytes) } }

    private func desktopUsageRow(_ title: String, value: String?) -> some View {
        DesktopSettingsRow(title: title) {
            Text(value ?? "…").foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func selectPreset(_ option: CachePolicy.Preset) {
        preset = option
        CachePolicy.activePreset = option
        Task { await applyBudget() }
    }

    private func usageRow(_ title: String, value: String?) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value ?? "…")
                .foregroundStyle(.secondary)
        }
    }

    private func refreshUsage() async {
        usage = try? await MailStore.shared.usage()
    }

    private func applyBudget() async {
        await SyncEngine.shared.housekeeping()
        await refreshUsage()
    }

    private func clear() async {
        isClearing = true
        do {
            try await MailStore.shared.clearContentCache()
        } catch {
            errorMessage = error.localizedDescription
        }
        await refreshUsage()
        isClearing = false
    }

    private static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
