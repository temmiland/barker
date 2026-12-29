import SwiftUI

private struct MailWorkspaceKey: EnvironmentKey {
    static let defaultValue: MailWorkspace? = nil
}

extension EnvironmentValues {
    var mailWorkspace: MailWorkspace? {
        get { self[MailWorkspaceKey.self] }
        set { self[MailWorkspaceKey.self] = newValue }
    }
}

struct MailWorkspaceView: View {
    @EnvironmentObject private var app: AppState
    @State private var workspace = MailWorkspace()
    @State private var showCompose = false
    @State private var visibility: NavigationSplitViewVisibility = .all
    #if targetEnvironment(macCatalyst)
    @Environment(\.openWindow) private var openWindow
    @State private var macCommands = MacMailCommands()
    @State private var showsSidebar = true
    @State private var sidebarWidth: CGFloat = 216
    @State private var messageListWidth: CGFloat = 328
    #endif

    var body: some View {
        workspaceLayout
            .environment(\.mailWorkspace, workspace)
            // On the Mac (seen on macOS 27.3) a sheet doesn't inherit environment objects:
            // without its own `environmentObject`, content that reads `AppState` crashes.
            .sheet(isPresented: $showCompose) {
                if let accountId = composeAccountId {
                    ComposeView(mode: .new(), accountId: accountId)
                        .environmentObject(app)
                }
            }
            .onChange(of: app.accounts.map(\.id), initial: true) { _, _ in
                selectInitialMailbox()
            }
            .onChange(of: app.splitReminderNavigation, initial: true) { _, route in
                guard let route else { return }
                workspace.select(MailboxRef(accountId: route.accountId, mailbox: route.mailbox), app: app)
                workspace.open(MailKey(accountId: route.accountId, emailId: route.emailId))
                app.splitReminderNavigation = nil
            }
            .onChange(of: availableMailboxes) { _, available in
                if case let .mailbox(accountId, mailboxId) = workspace.mailboxSelection,
                   !available.contains("\(accountId)|\(mailboxId)") {
                    // Another one right away - without a model the list column would show
                    // its progress indicator forever. The compact layout stays where it is.
                    workspace.clear()
                    selectInitialMailbox()
                    workspace.preferredColumn = .sidebar
                } else if workspace.mailboxSelection == .unified,
                          workspace.model?.sources.map(\.id).sorted() != app.unifiedInboxSources.map(\.id).sorted() {
                    workspace.clear()
                    selectInitialMailbox()
                } else {
                    // The mailboxes may arrive only after the account itself.
                    selectInitialMailbox()
                }
            }
    }

    /// Opens the inbox if no mailbox is open.
    private func selectInitialMailbox() {
        guard workspace.mailboxSelection == nil else { return }
        if app.showsUnifiedInbox {
            workspace.selectUnified(app: app)
        } else if let source = app.unifiedInboxSources.first {
            workspace.select(MailboxRef(accountId: source.accountId, mailbox: source.mailbox), app: app)
        }
    }

    @ViewBuilder
    private var workspaceLayout: some View {
        #if targetEnvironment(macCatalyst)
        desktopColumns
            .environment(\.macMailCommands, macCommands)
            .focusedSceneValue(\.macMailCommands, macCommands)
            .onChange(of: macCommands.request) { _, request in
                if let request { performMacCommand(request.command) }
            }
            .frame(minWidth: 840, minHeight: 450)
            .background {
                MacMailToolbar(
                    hasMailbox: workspace.model != nil,
                    hasAccount: composeAccountId != nil,
                    hasMessage: workspace.selectedMessage != nil,
                    perform: { macCommands.request = .init(command: $0) }
                )
                .frame(width: 0, height: 0)
            }
        #else
        NavigationSplitView(columnVisibility: $visibility, preferredCompactColumn: $workspace.preferredColumn) {
            MailboxListView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 340)
        } content: {
            messageColumn
                .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 480)
        } detail: {
            readerColumn
                .navigationSplitViewColumnWidth(min: 360, ideal: 640)
        }
        .navigationSplitViewStyle(.balanced)
        #endif
    }

    private var messageColumn: some View {
        NavigationStack {
            if let model = workspace.model {
                MessageListView(model: model)
                    .id(ObjectIdentifier(model))
            } else {
                ProgressView()
                    .navigationTitle(String(localized: "E-Mails"))
            }
        }
    }

    private var readerColumn: some View {
        NavigationStack {
            if let model = workspace.model, let key = workspace.selectedMessage {
                MessageDetailView(model: model, key: key)
                    .id(ObjectIdentifier(model))
            } else {
                emptyReadingPane
                #if !targetEnvironment(macCatalyst)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button { showCompose = true } label: {
                            Label(String(localized: "Neue E-Mail"), systemImage: "square.and.pencil")
                        }
                        .keyboardShortcut("n", modifiers: .command)
                        .disabled(composeAccountId == nil)
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {} label: { Label(String(localized: "Löschen"), systemImage: "trash") }.disabled(true)
                        Button {} label: { Label(String(localized: "Bewegen"), systemImage: "folder") }.disabled(true)
                        Button {} label: { Label(String(localized: "Antworten"), systemImage: "arrowshape.turn.up.left") }.disabled(true)
                    }
                }
                #endif
            }
        }
    }

    #if targetEnvironment(macCatalyst)
    private var desktopColumns: some View {
        GeometryReader { geometry in
            let available = geometry.size.width - (showsSidebar ? 2 : 1)
            let sidebarLimit = max(174, min(320, available - 610))
            let sidebar = showsSidebar ? min(sidebarWidth, sidebarLimit) : 0
            let listLimit = max(280, min(500, available - sidebar - 330))
            let list = min(messageListWidth, listLimit)
            HStack(spacing: 0) {
                if showsSidebar {
                    MailboxListView()
                        .frame(width: sidebar)
                    MacPaneDivider(width: sidebar, limits: 174...sidebarLimit, label: String(localized: "Postfächer")) {
                        sidebarWidth = $0
                    }
                    .zIndex(1)
                }
                messageColumn.frame(width: list)
                MacPaneDivider(width: list, limits: 280...listLimit, label: String(localized: "E-Mails")) {
                    messageListWidth = $0
                }
                .zIndex(1)
                readerColumn.frame(maxWidth: .infinity)
            }
        }
    }

    private func performMacCommand(_ command: MacMailCommand) {
        switch command {
        case .sidebar:
            showsSidebar.toggle()
        case .refresh:
            Task {
                await app.refreshMailboxes()
                await workspace.model?.load(reset: true)
            }
        case .settings:
            openWindow(id: "settings")
        case .compose:
            if composeAccountId != nil { showCompose = true }
        default:
            break
        }
    }
    #endif

    @ViewBuilder
    private var emptyReadingPane: some View {
        #if targetEnvironment(macCatalyst)
        VStack(spacing: 10) {
            Image(systemName: "envelope")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(String(localized: "Keine E-Mail ausgewählt"))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
        ContentUnavailableView(
            String(localized: "Keine E-Mail ausgewählt"), systemImage: "envelope",
            description: Text(String(localized: "Wähle eine E-Mail aus der Liste aus."))
        )
        #endif
    }

    private var composeAccountId: String? {
        workspace.model?.composeAccountId ?? app.accounts.first?.id
    }

    private var availableMailboxes: [String] {
        app.accounts.flatMap { account in
            account.mailboxes.map { "\(account.id)|\($0.id)" }
        }.sorted()
    }
}

extension View {
    @ViewBuilder
    func desktopMailNavigation(visible: Bool = false) -> some View {
        #if targetEnvironment(macCatalyst)
        toolbar(visible ? .visible : .hidden, for: .navigationBar)
        #else
        self
        #endif
    }
}
