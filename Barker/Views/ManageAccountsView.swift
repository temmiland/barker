import SwiftUI

/// Overview of all configured JMAP accounts with add/remove.
struct ManageAccountsView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.usesDesktopSettings) private var usesDesktopSettings
    @State private var showAddAccount = false
    @State private var pendingRemoval: AppState.AccountSession?
    @State private var isOrderingAccounts = false

    var body: some View {
        Group {
            if usesDesktopSettings { desktopSettings }
            else { mobileSettings }
        }
        .sheet(isPresented: $showAddAccount) {
            AddAccountView(allowsCancel: true) {
                showAddAccount = false
            }
            .environmentObject(app)
        }
        .confirmationDialog(
            String(localized: "„\(pendingRemoval?.email ?? "")“ entfernen?"),
            isPresented: .init(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button(String(localized: "Entfernen"), role: .destructive) {
                if let id = pendingRemoval?.id { app.removeAccount(id: id) }
                pendingRemoval = nil
            }
            Button(String(localized: "Abbrechen"), role: .cancel) { pendingRemoval = nil }
        } message: {
            Text(String(localized: "Die Zugangsdaten werden gelöscht – mit iCloud-Schlüsselbund auch auf deinen anderen Geräten. Ein S/MIME-Zertifikat dieses Kontos wird von diesem Gerät entfernt."))
        }
    }

    private var desktopSettings: some View {
        DesktopSettingsPage(title: String(localized: "Konten")) {
            DesktopSettingsGroup {
                ForEach(Array(app.accounts.enumerated()), id: \.element.id) { index, session in
                    if isOrderingAccounts {
                        DesktopSettingsRow(title: session.email, subtitle: session.client.host, symbol: "person.crop.circle") {
                            orderingControls(index: index, session: session)
                        }
                    } else {
                        NavigationLink {
                            AccountDetailView(accountId: session.id)
                        } label: {
                            DesktopSettingsRow(
                                title: session.email, subtitle: session.client.host, symbol: "person.crop.circle"
                            ) {
                                if app.smimeCert(accountId: session.id) != nil {
                                    Image(systemName: "checkmark.seal.fill").foregroundStyle(SystemAccent.color)
                                        .accessibilityLabel(String(localized: "S/MIME-Zertifikat"))
                                }
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(String(localized: "Entfernen"), role: .destructive) { pendingRemoval = session }
                        }
                    }
                    if index < app.accounts.count - 1 { Divider() }
                }
            }
            HStack {
                Button { showAddAccount = true } label: {
                    Label(String(localized: "Konto hinzufügen"), systemImage: "plus")
                }
                Spacer()
                if !app.accounts.isEmpty {
                    Button(isOrderingAccounts ? String(localized: "Fertig") : String(localized: "Bearbeiten")) {
                        isOrderingAccounts.toggle()
                    }
                }
            }
            Divider()
            NavigationLink {
                PushRelaySettingsView()
            } label: {
                DesktopSettingsRow(title: String(localized: "Push-Relay"), symbol: "bell.badge") {
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func orderingControls(index: Int, session: AppState.AccountSession) -> some View {
        HStack(spacing: 5) {
            Button {
                app.moveAccounts(fromOffsets: IndexSet(integer: index), toOffset: index - 1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(index == 0)
            .help(String(localized: "Nach oben"))
            .accessibilityLabel(String(localized: "Nach oben"))

            Button {
                app.moveAccounts(fromOffsets: IndexSet(integer: index), toOffset: index + 2)
            } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(index >= app.accounts.count - 1)
            .help(String(localized: "Nach unten"))
            .accessibilityLabel(String(localized: "Nach unten"))

            Button(role: .destructive) {
                pendingRemoval = session
            } label: {
                Image(systemName: "minus.circle")
            }
            .help(String(localized: "Entfernen"))
            .accessibilityLabel(String(localized: "Entfernen"))
        }
    }

    private var mobileSettings: some View {
        List {
            Section {
                ForEach(app.accounts) { session in
                    NavigationLink {
                        AccountDetailView(accountId: session.id)
                    } label: {
                        HStack(spacing: 12) {
                            Circle()
                                .fill(Color(.systemGray3))
                                .frame(width: 36, height: 36)
                                .overlay {
                                    Text(String(session.email.prefix(1)).uppercased())
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(session.email)
                                    .lineLimit(1)
                                Text(session.client.host)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if app.smimeCert(accountId: session.id) != nil {
                                Image(systemName: "checkmark.seal.fill")
                                    .foregroundStyle(.blue)
                                    .accessibilityLabel(String(localized: "S/MIME-Zertifikat"))
                            }
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            pendingRemoval = session
                        } label: {
                            Label(String(localized: "Entfernen"), systemImage: "trash")
                        }
                        .tint(.red)
                    }
                }
                .onMove { app.moveAccounts(fromOffsets: $0, toOffset: $1) }
            } footer: {
                Text(String(localized: "Zum Entfernen nach links wischen. Zum Umsortieren „Bearbeiten“ antippen und Konten per Griff verschieben."))
            }

            Section {
                Button {
                    showAddAccount = true
                } label: {
                    Label(String(localized: "Konto hinzufügen"), systemImage: "plus.circle.fill")
                }
            }
            Section {
                NavigationLink {
                    PushRelaySettingsView()
                } label: {
                    Label(String(localized: "Push-Relay"), systemImage: "bell.badge")
                }
            }
        }
        .navigationTitle(String(localized: "Konten"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                EditButton()
            }
        }
    }
}
