import SwiftUI

struct SettingsView: View {
    var body: some View {
        Form {
            Section(String(localized: "E-Mail-Liste")) {
                MessageListPreferencesFields()
                    .pickerStyle(.navigationLink)
            }
            Section(String(localized: "Nachrichten")) {
                NavigationLink {
                    MailAppearanceSettingsView()
                } label: {
                    Label(String(localized: "Farben im Dark Mode"), systemImage: "paintpalette")
                }
                NavigationLink {
                    StorageSettingsView()
                } label: {
                    Label(String(localized: "Offline-Speicher"), systemImage: "internaldrive")
                }
            }
            Section(String(localized: "Verfassen")) {
                NavigationLink(String(localized: "Signatur")) {
                    SignatureSettingsView()
                }
            }
            Section(String(localized: "Konten")) {
                NavigationLink {
                    ManageAccountsView()
                } label: {
                    Label(String(localized: "Konten verwalten"), systemImage: "person.crop.circle")
                }
            }
        }
        .navigationTitle(String(localized: "Einstellungen"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PushRelaySettingsView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.usesDesktopSettings) private var usesDesktopSettings
    @State private var address = ""
    @State private var token = ""
    @State private var error: String?

    var body: some View {
        Group {
            if usesDesktopSettings {
                DesktopSettingsPage(title: String(localized: "Push-Relay"), showsBack: true) {
                    DesktopSettingsGroup {
                        DesktopSettingsRow(title: String(localized: "Relay-URL")) {
                            addressField.textFieldStyle(.roundedBorder).frame(width: 210)
                        }
                        Divider()
                        DesktopSettingsRow(title: String(localized: "Registrierungstoken")) {
                            tokenField.textFieldStyle(.roundedBorder).frame(width: 210)
                        }
                    }
                    Text(relayHelp).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Spacer()
                        if app.isChangingPushRelay { ProgressView().controlSize(.small) }
                        saveButton
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                }
            } else {
                Form {
                    Section {
                        addressField
                        tokenField
                    } footer: {
                        Text(relayHelp)
                    }
                    Section {
                        saveButton
                        if app.isChangingPushRelay { ProgressView() }
                        if let error { Text(error).foregroundStyle(.red) }
                    }
                }
                .navigationTitle(String(localized: "Push-Relay"))
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .disabled(app.isChangingPushRelay)
        .onAppear(perform: loadSettings)
    }

    private var addressField: some View {
        TextField(String(localized: "Relay-URL"), text: $address, prompt: Text(verbatim: "https://relay.example.com"))
            .keyboardType(.URL)
            .textContentType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }

    private var tokenField: some View {
        SecureField(String(localized: "Registrierungstoken"), text: $token)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }

    private var relayHelp: String {
        String(localized: "Das Relay gilt für alle Konten auf diesem Gerät. Leere die URL, um Push-Mitteilungen zu deaktivieren.")
    }

    private var saveButton: some View {
        Button(String(localized: "Speichern")) {
            Task {
                do {
                    try await app.updatePushRelay(address: address, token: token)
                    loadSettings()
                    error = nil
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
        .disabled(address == (app.pushRelay.url?.absoluteString ?? "") && token == app.pushRelay.token)
    }

    private func loadSettings() {
        address = app.pushRelay.url?.absoluteString ?? ""
        token = app.pushRelay.token
    }
}

struct MessageListPreferencesFields: View {
    var usesDesktopLayout = false

    @AppStorage(MailPreferences.previewLinesKey, store: MailPreferences.store)
    private var previewLines = 2

    /// Hides `SenderAvatar` everywhere it appears - list, detail, action sheet,
    /// long-press preview - on every platform, not just Mac/iPad (#87 follow-up).
    @AppStorage(MailPreferences.hideAvatarsKey, store: MailPreferences.store)
    private var hideAvatars = false

    var body: some View {
        if usesDesktopLayout {
            VStack(spacing: 0) {
                HStack {
                    Text(String(localized: "Vorschau"))
                    Spacer()
                    previewPicker
                        .pickerStyle(.menu)
                        .labelsHidden()
                }
                .frame(minHeight: 36)

                Divider()

                HStack {
                    Text(String(localized: "Kontaktbilder und Initialen"))
                        .accessibilityHidden(true)
                    Spacer()
                    Toggle(
                        String(localized: "Kontaktbilder und Initialen"),
                        isOn: Binding(get: { !hideAvatars }, set: { hideAvatars = !$0 })
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .fixedSize()
                }
                .frame(minHeight: 36)
            }
        } else {
            previewPicker
            Toggle(String(localized: "Kontaktfoto/Initialen ausblenden"), isOn: $hideAvatars)
        }
    }

    private var previewPicker: some View {
        Picker(String(localized: "Vorschau"), selection: $previewLines) {
            Text(String(localized: "Keine")).tag(0)
            Text(String(localized: "1 Zeile")).tag(1)
            ForEach(2...5, id: \.self) { count in
                Text(String(localized: "\(count) Zeilen")).tag(count)
            }
        }
    }
}

/// Not `private` - the Mac settings window (#87) embeds this directly as a tab,
/// alongside the push destination `SettingsView` still uses on iPhone/iPad.
struct SignatureSettingsView: View {
    @Environment(\.usesDesktopSettings) private var usesDesktopSettings
    @AppStorage(MailPreferences.signatureKey, store: MailPreferences.store)
    private var signature = MailPreferences.defaultSignature

    var body: some View {
        if usesDesktopSettings {
            DesktopSettingsPage(title: String(localized: "Signatur")) {
                TextEditor(text: $signature)
                    .accessibilityLabel(String(localized: "Signatur"))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(height: 146)
                    .background(.primary.opacity(0.035), in: .rect(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false) }
                Text(signatureHelp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Form {
                Section {
                    TextEditor(text: $signature)
                        .frame(minHeight: 160)
                        .accessibilityLabel(String(localized: "Signatur"))
                } footer: {
                    Text(signatureHelp)
                }
            }
            .navigationTitle(String(localized: "Signatur"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var signatureHelp: String {
        String(localized: "Wird für alle Konten beim Verfassen, Antworten und Weiterleiten eingefügt. Für E-Mails ohne Signatur das Feld leeren. Bereits geöffnete Entwürfe bleiben unverändert.")
    }
}

/// Not `private` - see `SignatureSettingsView`'s note above.
struct MailAppearanceSettingsView: View {
    @Environment(\.usesDesktopSettings) private var usesDesktopSettings
    @AppStorage(MailPreferences.colorModeKey, store: MailPreferences.store)
    private var colorMode: HTMLColorMode = .automatic

    var body: some View {
        if usesDesktopSettings {
            DesktopSettingsPage(title: String(localized: "Darstellung")) {
                DesktopSettingsGroup {
                    DesktopSettingsRow(
                        title: String(localized: "Dark Mode"), symbol: "circle.lefthalf.filled"
                    ) {
                        colorPicker.pickerStyle(.menu).labelsHidden()
                    }
                    Divider()
                    NavigationLink {
                        SenderExceptionsSettingsView()
                    } label: {
                        DesktopSettingsRow(title: String(localized: "Absender-Ausnahmen"), symbol: "envelope") {
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
                Text(appearanceHelp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Form {
                Section {
                    colorPicker.pickerStyle(.inline)
                } footer: {
                    Text(appearanceHelp)
                }
                Section {
                    NavigationLink(String(localized: "Absender-Ausnahmen")) {
                        SenderExceptionsSettingsView()
                    }
                } footer: {
                    Text(String(localized: "Ausnahmen gelten für „Invertiert, außer für gewählte Absender“. Weitere Absender lassen sich im Menü einer geöffneten E-Mail hinzufügen."))
                }
            }
            .navigationTitle(String(localized: "Farben im Dark Mode"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var colorPicker: some View {
        Picker(String(localized: "Farben im Dark Mode"), selection: $colorMode) {
            ForEach(HTMLColorMode.allCases) { mode in
                Text(usesDesktopSettings && mode == .invertedWithExceptions
                    ? String(localized: "Invertiert mit Ausnahmen") : mode.label)
                    .tag(mode)
            }
        }
    }

    private var appearanceHelp: String {
        String(localized: "Legt fest, wie HTML-E-Mails im dunklen Erscheinungsbild dargestellt werden. Im hellen Erscheinungsbild bleiben die Originalfarben erhalten.")
    }
}

private struct SenderExceptionsSettingsView: View {
    @Environment(\.usesDesktopSettings) private var usesDesktopSettings
    @AppStorage(MailPreferences.exceptionSendersKey, store: MailPreferences.store)
    private var sendersRaw = ""

    private var senders: [String] { MailPreferences.senderExceptions(sendersRaw) }

    var body: some View {
        if usesDesktopSettings {
            DesktopSettingsPage(title: String(localized: "Absender-Ausnahmen"), showsBack: true) {
                if senders.isEmpty {
                    Text(String(localized: "Keine Absender-Ausnahmen")).foregroundStyle(.secondary)
                } else {
                    DesktopSettingsGroup {
                        ForEach(senders, id: \.self) { sender in
                            DesktopSettingsRow(title: sender, symbol: "envelope") {
                                Button {
                                    sendersRaw = senders.filter { $0 != sender }.joined(separator: "\n")
                                } label: {
                                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(String(localized: "Entfernen"))
                            }
                            if sender != senders.last { Divider() }
                        }
                    }
                }
                Text(String(localized: "Ausnahmen gelten für „Invertiert, außer für gewählte Absender“. Weitere Absender lassen sich im Menü einer geöffneten E-Mail hinzufügen."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            mobileList
        }
    }

    private var mobileList: some View {
        List {
            Section {
                if senders.isEmpty {
                    Text(String(localized: "Keine Absender-Ausnahmen"))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(senders, id: \.self) { sender in
                        Text(verbatim: sender)
                    }
                    .onDelete { offsets in
                        var remaining = senders
                        remaining.remove(atOffsets: offsets)
                        sendersRaw = remaining.joined(separator: "\n")
                    }
                }
            } footer: {
                Text(String(localized: "E-Mails dieser Absender behalten ihre Originalfarben, wenn „Invertiert, außer für gewählte Absender“ gewählt ist. Zum Entfernen nach links wischen oder „Bearbeiten“ antippen."))
            }
        }
        .navigationTitle(String(localized: "Absender-Ausnahmen"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                EditButton().disabled(senders.isEmpty)
            }
        }
    }
}
