import SwiftUI

#if targetEnvironment(macCatalyst)
struct SettingsWindowView: View {
    static let size = CGSize(width: 560, height: 390)
    @State private var pane = Pane.initial
    @Environment(\.colorScheme) private var colorScheme

    private enum Pane: String, CaseIterable, Identifiable {
        case general, mailboxes, appearance, compose, accounts, storage

        var id: Self { self }

        static var initial: Self {
            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            if let index = args.firstIndex(of: "-autoSettings"), args.indices.contains(index + 1),
               let pane = Self(rawValue: args[index + 1]) {
                return pane
            }
            #endif
            return .general
        }

        var title: String {
            switch self {
            case .general: String(localized: "Allgemein")
            case .mailboxes: String(localized: "Postfächer")
            case .appearance: String(localized: "Darstellung")
            case .compose: String(localized: "Verfassen")
            case .accounts: String(localized: "Konten")
            case .storage: String(localized: "Speicher")
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .mailboxes: "tray.2"
            case .appearance: "paintpalette"
            case .compose: "square.and.pencil"
            case .accounts: "person.crop.circle"
            case .storage: "internaldrive"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 4) {
                ForEach(Pane.allCases) { item in
                    Button { pane = item } label: {
                        HStack(spacing: 8) {
                            Image(systemName: item.symbol)
                                .foregroundStyle(pane == item ? SystemAccent.color : .secondary)
                                .frame(width: 16)
                            Text(item.title)
                                .fontWeight(pane == item ? .semibold : .regular)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                        .background(
                            pane == item ? SystemAccent.color.opacity(colorScheme == .dark ? 0.27 : 0.15) : Color.clear,
                            in: .rect(cornerRadius: 6)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(pane == item ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .frame(width: 138)
            .background(Color(uiColor: .secondarySystemBackground))

            Divider()

            NavigationStack {
                switch pane {
                case .general: general
                case .mailboxes: MailboxesSettingsTab()
                case .appearance: MailAppearanceSettingsView()
                case .compose: SignatureSettingsView()
                case .accounts: ManageAccountsView()
                case .storage: StorageSettingsView()
                }
            }
            .id(pane)
        }
        .environment(\.usesDesktopSettings, true)
        .font(.system(size: 13))
        .controlSize(.small)
        .tint(SystemAccent.color)
        .frame(width: Self.size.width, height: Self.size.height)
        .background {
            MacSettingsWindowGeometry(size: Self.size)
                .frame(width: 0, height: 0)
        }
    }

    private var general: some View {
        DesktopSettingsPage(title: String(localized: "E-Mail-Liste")) {
            MessageListPreferencesFields(usesDesktopLayout: true)
            messageExample
        }
    }

    private var messageExample: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(String(localized: "Beispielnachricht"), systemImage: "tray")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 29)
                .background(.primary.opacity(0.035))

            Divider()

            MessageRow(email: Self.exampleEmail)
                .padding(12)
        }
        .background(Color(uiColor: .systemBackground))
        .clipShape(.rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(.primary.opacity(0.12))
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
    }

    private static let exampleEmail = Email(
        id: "settings-preview",
        from: [EmailAddress(name: "Anna Miller", email: nil)],
        subject: String(localized: "Planung für Freitag"),
        receivedAt: Date(),
        preview: String(localized: "Hallo! Ich habe die Unterlagen für Freitag zusammengestellt. In der Übersicht findest du die Themen, für die wir noch etwas Zeit einplanen sollten. Sag mir gern Bescheid, wenn du noch etwas ergänzen möchtest. Dann können wir vor dem Termin die Reihenfolge festlegen. Bis Freitag, Anna")
    )
}

private struct MacSettingsWindowGeometry: UIViewRepresentable {
    let size: CGSize

    func makeUIView(context: Context) -> MacWindowAnchor {
        let anchor = MacWindowAnchor()
        anchor.isUserInteractionEnabled = false
        anchor.windowChanged = { window in
            guard let scene = window?.windowScene else { return }
            scene.title = String(localized: "Einstellungen")
            scene.sizeRestrictions?.minimumSize = size
            scene.sizeRestrictions?.maximumSize = size
            let current = scene.effectiveGeometry.systemFrame
            if !current.isEmpty, current.size != size {
                let frame = CGRect(
                    x: current.midX - size.width / 2, y: current.midY - size.height / 2,
                    width: size.width, height: size.height
                )
                scene.requestGeometryUpdate(.Mac(systemFrame: frame))
            }
        }
        return anchor
    }

    func updateUIView(_ uiView: MacWindowAnchor, context: Context) {}
}

/// The Mac-only home for what `MailboxListView.editableMailboxRow` does inline
/// on iPhone/iPad: show/hide a mailbox and jump into `NewMailboxSheet` to
/// rename or delete it. Deliberately a fresh, small implementation rather than
/// reaching into `MailboxListView`'s private state - that view's row layout is
/// under active, unrelated revision elsewhere in #87 and this tab's `List`-in-a-
/// `Form`-tab shape has nothing in common with a sidebar row anyway.
private struct MailboxesSettingsTab: View {
    @EnvironmentObject private var app: AppState
    @State private var mailboxToEdit: MailboxRef?
    @State private var isChangingMailbox = false
    @State private var mailboxError: String?

    var body: some View {
        DesktopSettingsPage(title: String(localized: "Postfächer")) {
            if app.accounts.isEmpty {
                Text(String(localized: "Es ist noch kein Konto eingerichtet."))
                    .foregroundStyle(.secondary)
            }
            ForEach(app.accounts) { session in
                DesktopSettingsGroup(title: session.email) {
                    let rows = AppState.mailboxTree(session.mailboxes)
                    ForEach(rows) { row in
                        mailboxRow(row, accountId: session.id)
                        if row.id != rows.last?.id { Divider() }
                    }
                }
            }
        }
        .sheet(item: $mailboxToEdit) { ref in
            NewMailboxSheet(accountId: ref.accountId, mailbox: ref.mailbox)
                .environmentObject(app)
        }
        .alert(String(localized: "Postfach"), isPresented: Binding(
            get: { mailboxError != nil },
            set: { if !$0 { mailboxError = nil } }
        )) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(mailboxError ?? "")
        }
    }

    private func mailboxRow(_ row: AppState.MailboxTreeRow, accountId: String) -> some View {
        let name = AppState.displayName(for: row.mailbox)
        let visible = row.mailbox.isSubscribed != false
        return DesktopSettingsRow(title: name, symbol: AppState.icon(for: row.mailbox)) {
            Button {
                mailboxToEdit = MailboxRef(accountId: accountId, mailbox: row.mailbox)
            } label: {
                Image(systemName: "pencil")
                    .foregroundStyle(.secondary)
                    .frame(width: 23, height: 23)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Bearbeiten"))
            .accessibilityLabel(String(localized: "Bearbeiten"))
            .disabled(isChangingMailbox || !(row.mailbox.canRename || row.mailbox.canDelete))
            .opacity(row.mailbox.canRename || row.mailbox.canDelete ? 1 : 0)
            .accessibilityHidden(!(row.mailbox.canRename || row.mailbox.canDelete))

            Toggle(name, isOn: Binding(get: { visible }, set: { newValue in
                isChangingMailbox = true
                Task {
                    defer { isChangingMailbox = false }
                    do {
                        try await app.setMailboxSubscribed(newValue, accountId: accountId, mailboxId: row.mailbox.id)
                    } catch { mailboxError = error.localizedDescription }
                }
            }))
            .labelsHidden()
            .toggleStyle(.switch)
            .fixedSize()
            .disabled(isChangingMailbox || !app.isOnline)
            .accessibilityLabel(visible
                ? String(localized: "\(name) ausblenden")
                : String(localized: "\(name) einblenden"))
        }
        .padding(.leading, CGFloat(min(row.depth, 6)) * 12)
    }
}

extension MailboxRef: Identifiable {
    var id: String { "\(accountId)|\(mailbox.id)" }
}
#endif
