import SwiftUI
import UniformTypeIdentifiers

/// Account detail view (see ManageAccountsView): notification toggle plus
/// S/MIME certificate management for signing this account's outgoing mail.
struct AccountDetailView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.usesDesktopSettings) private var usesDesktopSettings
    let accountId: String

    @State private var cert: SMIMECertRecord?
    @State private var showFileImporter = false
    @State private var pendingP12Data: Data?
    @State private var showPassphrasePrompt = false
    @State private var passphrase = ""
    @State private var errorMessage: String?
    @State private var showRemoveConfirm = false

    private var session: AppState.AccountSession? { app.account(id: accountId) }
    private var title: String { session?.email ?? String(localized: "Konto") }

    var body: some View {
        Group {
            if usesDesktopSettings {
                DesktopSettingsPage(title: title, showsBack: true) {
                    DesktopSettingsRow(title: String(localized: "Benachrichtigungen"), symbol: "bell") {
                        notificationToggle.labelsHidden().toggleStyle(.switch).fixedSize()
                    }
                    Divider()
                    DesktopSettingsGroup(title: String(localized: "S/MIME-Zertifikat")) {
                        certificateControls
                    }
                    Text(certificateHelp).font(.caption).foregroundStyle(.secondary)
                    if !otherOrigins.isEmpty {
                        Divider()
                        DesktopSettingsGroup(title: String(localized: "Weitere Server")) {
                            originToggles.toggleStyle(.switch)
                        }
                        Text(originsHelp).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                List {
                    Section { notificationToggle.tint(.green) }
                    Section {
                        certificateControls
                    } header: {
                        Text(String(localized: "S/MIME-Zertifikat"))
                    } footer: {
                        Text(certificateHelp)
                    }
                    if !otherOrigins.isEmpty {
                        Section {
                            originToggles.tint(.green)
                        } header: {
                            Text(String(localized: "Weitere Server"))
                        } footer: {
                            Text(originsHelp)
                        }
                    }
                }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .onAppear { cert = app.smimeCert(accountId: accountId) }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [
                UTType(filenameExtension: "p12") ?? .data,
                UTType(filenameExtension: "pfx") ?? .data,
            ]
        ) { result in
            switch result {
            case .success(let url): loadP12(from: url)
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
        .alert(String(localized: "Zertifikat-Passwort"), isPresented: $showPassphrasePrompt) {
            SecureField(String(localized: "Passwort"), text: $passphrase)
            Button(String(localized: "Importieren")) { importCert() }
            Button(String(localized: "Abbrechen"), role: .cancel) {
                pendingP12Data = nil
                passphrase = ""
            }
        } message: {
            Text(String(localized: "Bitte das Passwort für die Zertifikatsdatei eingeben."))
        }
        .alert(String(localized: "Fehler"), isPresented: .init(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .confirmationDialog(
            String(localized: "Zertifikat entfernen?"), isPresented: $showRemoveConfirm, titleVisibility: .visible
        ) {
            Button(String(localized: "Entfernen"), role: .destructive) {
                app.removeSMIMECert(accountId: accountId)
                cert = nil
            }
            Button(String(localized: "Abbrechen"), role: .cancel) {}
        } message: {
            Text(String(localized: "Ausgehende Mails dieses Kontos werden danach nicht mehr signiert."))
        }
    }

    private var notificationToggle: some View {
        Toggle(String(localized: "Benachrichtigungen"), isOn: notificationsBinding)
    }

    /// Servers besides the account's own that may get its password, or would need it.
    private var otherOrigins: [CredentialOrigin] {
        guard let session else { return [] }
        return session.stored.approvedCredentialOrigins.union(session.client.unapprovedOrigins).sorted()
    }

    private var originToggles: some View {
        ForEach(otherOrigins, id: \.self) { origin in
            Toggle(origin.description, isOn: Binding(
                get: { session?.stored.approvedCredentialOrigins.contains(origin) ?? false },
                set: { app.setOrigins([origin], approved: $0, accountId: accountId) }
            ))
        }
    }

    private var originsHelp: String {
        String(localized: "Der Mailserver verweist auf diese Adressen. Barker sendet das Passwort dieses Kontos nur an die eingeschalteten.")
    }

    private var certificateHelp: String {
        String(localized: "Signiert ausgehende Mails dieses Kontos digital (S/MIME), damit Empfänger die Echtheit prüfen können. Erwartet eine .p12/.pfx-Datei mit Zertifikat und privatem Schlüssel.")
    }

    @ViewBuilder
    private var certificateControls: some View {
        if let cert {
            VStack(alignment: .leading, spacing: 4) {
                Label(String(localized: "Signiert mit \(cert.commonName ?? cert.email ?? String(localized: "Zertifikat"))"), systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.blue)
                if let notAfter = cert.notAfter {
                    Text(String(localized: "Gültig bis \(notAfter.formatted(date: .abbreviated, time: .omitted))"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
            Button(String(localized: "Zertifikat entfernen"), role: .destructive) {
                showRemoveConfirm = true
            }
        } else {
            Button(String(localized: "S/MIME-Zertifikat importieren…")) {
                showFileImporter = true
            }
        }
    }

    private var notificationsBinding: Binding<Bool> {
        Binding(
            get: { session?.stored.notificationsEnabled ?? true },
            set: { newValue in Task { await app.setNotifications(enabled: newValue, accountId: accountId) } }
        )
    }

    private func loadP12(from url: URL) {
        let needsAccess = url.startAccessingSecurityScopedResource()
        defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            pendingP12Data = try Data(contentsOf: url)
            passphrase = ""
            showPassphrasePrompt = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importCert() {
        guard let data = pendingP12Data else { return }
        do {
            try app.importSMIMECert(accountId: accountId, p12Data: data, passphrase: passphrase)
            cert = app.smimeCert(accountId: accountId)
        } catch {
            errorMessage = error.localizedDescription
        }
        pendingP12Data = nil
        passphrase = ""
    }
}
