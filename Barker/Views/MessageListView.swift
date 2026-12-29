import SwiftUI

struct MessageListView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.mailWorkspace) private var workspace
    #if targetEnvironment(macCatalyst)
    @Environment(\.macMailCommands) private var macCommands
    #endif
    @StateObject private var model: MessageListModel
    @State private var composeRequest: ComposeRequest?
    @State private var showFilterSheet = false
    @State private var showBatchMoveSheet = false
    @State private var messageToMove: MailItem?
    @State private var selectionExport: SelectionExportSheet?
    @State private var isCollectingExport = false
    @State private var exportNotice: ExportNotice?
    @State private var pendingExportNotice: ExportNotice?
    #if DEBUG
    @State private var debugPreviewItem: MailItem?
    #endif
    @State private var editMode: EditMode = .inactive
    /// Counts how often selecting was started - see `runBatch`.
    @State private var selectionRound = 0
    @FocusState private var searchFieldFocused: Bool

    /// `browsingBottomBar`'s own measured on-screen height, kept in sync by the
    /// `.onGeometryChange` on that view itself rather than hand-derived from its current
    /// frame/padding constants, so a future resize of the bar can't silently drift out of
    /// sync with the scroll clearance reserved for it below. 64 (its height today: 48pt
    /// controls + 8pt padding above and below) is only the pre-layout fallback (#94).
    @State private var browsingBottomBarHeight: CGFloat = 64

    /// The collected files, held until the share sheet is dismissed (#84).
    private struct SelectionExportSheet: Identifiable {
        let urls: [URL]
        var id: String { urls.map(\.path).joined(separator: "|") }
    }

    /// What an export has to say afterwards. The title names the unit it is talking
    /// about, since the same alert reports on attachments and on PDFs (#86).
    private struct ExportNotice {
        let title: String
        let message: String
    }

    /// Which account a new, replied, or forwarded mail is written from. In the
    /// combined inbox that is the account of the mail being answered, not the list's -
    /// there is no list-wide sender there (#73).
    private struct ComposeRequest: Identifiable {
        let mode: ComposeMode
        let accountId: String

        var id: String { "\(accountId)|\(mode.id)" }
    }

    init(model: MessageListModel) {
        _model = StateObject(wrappedValue: model)
    }

    init(app: AppState, accountId: String, mailbox: Mailbox) {
        _model = StateObject(wrappedValue: MessageListModel(app: app, accountId: accountId, mailbox: mailbox))
    }

    /// A list made of several mailboxes - the combined inbox (#73).
    init(app: AppState, sources: [MailboxSource], title: String) {
        _model = StateObject(wrappedValue: MessageListModel(app: app, sources: sources, title: title))
    }

    private var selectionActionPlacement: ToolbarItemPlacement {
        workspace == nil ? .bottomBar : .secondaryAction
    }

    private var isSelecting: Bool {
        editMode.isEditing
    }

    private var isMacCatalyst: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        false
        #endif
    }

    private var messageRowInsets: EdgeInsets {
        isMacCatalyst
            ? EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
            : EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 16)
    }

    private var searchIsActive: Bool {
        !model.searchQuery.isEmpty || (!isMacCatalyst && searchFieldFocused)
    }

    /// `List(selection:)` also writes into this binding to mark the row whose
    /// NavigationLink is currently pushed - not a real selection outside of Auswählen
    /// mode. Swapping to a `.constant` there prevents that write from ever reaching
    /// `model.selectedIds` in the first place, instead of reacting to it after the fact
    /// (see #37).
    private var listSelection: Binding<Set<MailKey>> {
        isSelecting ? $model.selectedIds : .constant([])
    }

    /// "\(Konto) · \(Aktualisierungsstatus)", e.g. "user@icloud.com · Gerade aktualisiert" -
    /// shown both as the navigation subtitle while browsing and in the selection header.
    /// The combined inbox has no single account to name and shows the status alone.
    private var accountStatusLine: String {
        [model.accountLabel, app.refreshStatus]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private var selectionHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(String(localized: "\(model.selectedDisplayedCount) ausgewählt"))
                .font(.largeTitle.bold())
            if !accountStatusLine.isEmpty {
                Text(accountStatusLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .background(Color(.systemBackground))
    }

    private func finishSelecting() {
        editMode = .inactive
        model.clearSelection()
    }

    /// Runs an action on the selection and then leaves selection mode - unless the user has
    /// left it already and started over, or has selected further mails. The action waits for
    /// the server, which can take long enough for that.
    private func runBatch(_ action: @escaping () async -> Void) {
        let round = selectionRound
        Task {
            await action()
            if round == selectionRound, model.selectedDisplayedCount == 0 { editMode = .inactive }
        }
    }

    /// Opens Compose with the complete mail. The list's own copy is no substitute when that
    /// can't be loaded: it has no attachments, no Reply-To and only a preview of the text,
    /// and nothing in Compose would show that the rest is missing.
    private func compose(from item: MailItem, _ mode: (Email) -> ComposeMode) async {
        do {
            let original = try await SyncEngine.shared.body(
                client: app.client(accountId: item.accountId),
                accountId: item.accountId,
                emailId: item.email.id
            )
            // Loading may have taken a while. A mail started since then must not be
            // replaced along with its text.
            guard composeRequest == nil else { return }
            composeRequest = ComposeRequest(mode: mode(original), accountId: item.accountId)
        } catch {
            model.errorMessage = app.isOnline
                ? error.localizedDescription
                : String(localized: "Diese E‑Mail wurde noch nicht für die Offline-Nutzung geladen.")
        }
    }

    private func reply(to item: MailItem) async {
        await compose(from: item) { .reply($0, all: false) }
    }

    private func forward(_ item: MailItem) async {
        await compose(from: item) { .forward($0) }
    }

    private func submitSearch(field: MailSearchField = .text) {
        searchFieldFocused = false
        Task { await model.submitSearch(field: field) }
    }

    /// Collects the files of everything selected - the attachments, or the mails
    /// themselves as printed PDFs (#86) - and hands them to the share sheet (#84). The
    /// selection stays put: the share sheet can be cancelled, and clearing it first
    /// would leave nothing to retry with.
    private func exportSelection(as format: MessageListModel.ShareFormat) {
        isCollectingExport = true
        let round = selectionRound
        Task {
            let export = await model.collectSelection(as: format)
            isCollectingExport = false
            // Collecting takes as long as the mails need to load, and "Auswahl
            // beenden" during that is a cancellation - without this the share sheet
            // would still slide up afterwards, over whatever is on screen by then.
            guard isSelecting, round == selectionRound else { return }
            guard !export.urls.isEmpty else {
                exportNotice = emptyNotice(format, hasFailures: export.hasFailures)
                return
            }
            // Raised once the share sheet is gone - an alert and a sheet at the same
            // time would fight over the presentation.
            pendingExportNotice = export.hasFailures ? failureNotice(export, format: format) : nil
            selectionExport = SelectionExportSheet(urls: export.urls)
        }
    }

    /// Nothing came back at all. Without failures that is only a question for the
    /// attachments - every mail yields a PDF unless loading or rendering it failed.
    private func emptyNotice(
        _ format: MessageListModel.ShareFormat,
        hasFailures: Bool
    ) -> ExportNotice {
        switch format {
        case .attachments:
            ExportNotice(
                title: String(localized: "Anhänge"),
                message: hasFailures
                    ? String(localized: "Die Anhänge konnten nicht geladen werden. Ohne Verbindung lassen sich nur bereits geöffnete Anhänge teilen.")
                    : String(localized: "Die ausgewählten E-Mails haben keine Anhänge.")
            )
        case .pdf:
            // Unlike the attachments, an empty, failure-free PDF export has no
            // legitimate reading - every selected mail becomes exactly one PDF unless
            // it failed, so an empty result without a failure only means nothing was
            // selected in the first place (see `collectSelection`'s callers).
            ExportNotice(
                title: String(localized: "PDFs"),
                message: hasFailures
                    ? String(localized: "Die E-Mails konnten nicht als PDF gesichert werden. Ohne Verbindung lassen sich nur bereits geöffnete E-Mails teilen.")
                    : String(localized: "Es ist keine E-Mail ausgewählt.")
            )
        }
    }

    /// Mails and attachments are counted apart on purpose: for a mail whose body never
    /// arrived, the number of attachments in it is unknown (see `SelectionExport`).
    private func failureNotice(
        _ export: MessageListModel.SelectionExport,
        format: MessageListModel.ShareFormat
    ) -> ExportNotice {
        var parts: [String] = []
        if export.failedAttachments > 0 {
            parts.append(String(localized: "\(export.failedAttachments) Anhänge konnten nicht geladen werden"))
        }
        if export.failedMails > 0 {
            parts.append(String(localized: "\(export.failedMails) E-Mails konnten nicht geladen werden"))
        }
        let count = export.urls.count
        let title: String
        let shared: String
        switch format {
        case .attachments:
            title = String(localized: "Anhänge")
            shared = String(localized: "Geteilt wurden \(count) Anhänge.")
        case .pdf:
            title = String(localized: "PDFs")
            shared = String(localized: "Geteilt wurden \(count) PDFs.")
        }
        return ExportNotice(
            title: title,
            message: "\(parts.joined(separator: ", ")). \(shared)"
        )
    }

    private func openMessage(_ item: MailItem) {
        if let workspace { workspace.open(item.id) }
        else { app.navPath.append(item) }
    }

    @ViewBuilder
    private func messageLink<Label: View>(_ item: MailItem, @ViewBuilder label: () -> Label) -> some View {
        if let workspace {
            Button { openMessage(item) } label: {
                label().contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Suppresses Mac Catalyst's automatic pointer-hover highlight on this
            // button, which layers its own translucent effect over whatever the row
            // already paints - the reason the plain, solid fill below could still show
            // a sheen while the pointer was over it (#87).
            .hoverEffectDisabled(true)
            .listRowBackground(messageRowBackground(isSelected: workspace.selectedMessage == item.id))
        } else {
            NavigationLink(value: item, label: label)
        }
    }

    /// The open message's row, styled like Mail's own message-list selection: a solid,
    /// inset, rounded highlight - not the barely-there tint a plain `.listRowBackground`
    /// tint gave it before. `Color.accentColor` rather than a hardcoded `.blue`, so it
    /// follows the Mac's own accent color setting like the sidebar's icons - only
    /// possible because the app ships no fixed `AccentColor` asset override; `BarkerApp`
    /// still tints its own controls off `.primary`, which is a separate mechanism this
    /// doesn't go through (#87).
    @ViewBuilder
    private func messageRowBackground(isSelected: Bool) -> some View {
        if isSelected {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(SystemAccent.color.opacity(isMacCatalyst ? 0.17 : 1))
                .padding(.horizontal, 8)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private func messageRow(for item: MailItem) -> some View {
        let email = item.email
        if isSelecting {
            MessageRow(email: email, hasReminder: model.reminderIds.contains(item.id))
        } else {
            messageLink(item) {
                // The context menu sits on this label content, not on the NavigationLink
                // itself: both `.swipeActions` (below, on the row) and the link's own tap
                // target would otherwise share the exact same interactive view as this
                // long-press+preview interaction, and the two lose touches to each other -
                // a swipe that doesn't move fast enough right away gets swallowed by the
                // context menu's recognizer instead of revealing the swipe buttons, which
                // is why swiping used to only work reliably as a short, sharp flick right
                // at the row's edge (#80).
                MessageRow(email: email, hasReminder: model.reminderIds.contains(item.id))
                    .contextMenu {
                        Button {
                            Task { await reply(to: item) }
                        } label: {
                            Label(String(localized: "Antworten"), systemImage: "arrowshape.turn.up.left")
                        }
                        Button {
                            Task { await forward(item) }
                        } label: {
                            Label(String(localized: "Weiterleiten"), systemImage: "arrowshape.turn.up.right")
                        }
                        Divider()
                        Button {
                            Task { await model.toggleFlag(item) }
                        } label: {
                            Label(
                                email.isFlagged ? String(localized: "Markierung entfernen") : String(localized: "Markieren"),
                                systemImage: email.isFlagged ? "flag.slash" : "flag"
                            )
                        }
                        Button {
                            Task { await model.setSeen(item, seen: email.isUnread) }
                        } label: {
                            Label(
                                email.isUnread ? String(localized: "Als gelesen markieren") : String(localized: "Als ungelesen markieren"),
                                systemImage: email.isUnread ? "envelope.open" : "envelope.badge"
                            )
                        }
                        Button {
                            messageToMove = item
                        } label: {
                            Label(String(localized: "Bewegen"), systemImage: "folder")
                        }
                        Divider()
                        Button(role: .destructive) {
                            Task { await model.delete(item) }
                        } label: {
                            Label(
                                model.deletesPermanently(item) ? String(localized: "Löschen") : String(localized: "In Papierkorb"),
                                systemImage: "trash"
                            )
                        }
                    } preview: {
                        MessageContextPreview(app: app, email: email, accountId: item.accountId)
                    }
            }
        }
    }

    private var messageList: some View {
        List(selection: listSelection) {
            ForEach(model.displayed) { item in
                messageRow(for: item)
                    .tag(item.id)
                    .listRowInsets(messageRowInsets)
                    .contentShape(Rectangle())
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        if !isSelecting {
                            Button {
                                Task { await model.setSeen(item, seen: item.email.isUnread) }
                            } label: {
                                Label(
                                    item.email.isUnread ? String(localized: "Gelesen") : String(localized: "Ungelesen"),
                                    systemImage: item.email.isUnread
                                        ? "envelope.open.fill" : "envelope.badge.fill"
                                )
                            }
                            .tint(.blue)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if !isSelecting {
                            Button(role: .destructive) {
                                Task { await model.delete(item) }
                            } label: {
                                Label(
                                    model.deletesPermanently(item) ? String(localized: "Löschen") : String(localized: "Papierkorb"),
                                    systemImage: "trash.fill"
                                )
                            }
                            .tint(.red)
                            Button {
                                Task { await model.toggleFlag(item) }
                            } label: {
                                Label(
                                    item.email.isFlagged ? String(localized: "Markierung entf.") : String(localized: "Markieren"),
                                    systemImage: "flag.fill"
                                )
                            }
                            .tint(.orange)
                        }
                    }
                    .onAppear {
                        Task { await model.loadMoreIfNeeded(current: item) }
                    }
            }
            if model.isLoadingMore {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        // `browsingBottomBar` floats over this list via `.safeAreaInset(edge: .bottom)`
        // on `body`. iOS 26's automatic soft scroll-edge effect deliberately lets list
        // content scroll and show through underneath a floating bar like that one - but
        // a row positioned there doesn't reliably receive `.swipeActions` gestures
        // (#94: tested at 9 X positions along such a row, 0/9 registered - a dead zone,
        // not a narrow hit-testing margin). Reserving this extra scroll margin, exactly
        // `browsingBottomBar`'s own height, keeps every real row's frame clear of that
        // band instead of depending on it being gesture-safe. `browsingBottomBar` itself,
        // its floating/translucent look, and the "content visible through it" effect
        // during a mid-list scroll are untouched - only how far the list's own rows can
        // come to rest near the bottom changes. Not needed while selecting: the native
        // `.bottomBar` toolbar replaces `browsingBottomBar` then (see `body`) and has no
        // such dead zone of its own.
        .contentMargins(.bottom, isSelecting || workspace != nil ? 0 : browsingBottomBarHeight, for: .scrollContent)
    }

    private var searchContent: some View {
        List {
            Picker(String(localized: "Suchbereich"), selection: $model.searchScope) {
                ForEach(MailSearchScope.allCases) { scope in
                    Text(model.scopeTitle(scope)).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 18, trailing: 16))

            // Nothing to suggest before a single character is typed - Apple Mail keeps
            // showing the mailbox itself there, rather than a column of dangling
            // "Betreff enthält:" labels with no query behind them.
            if model.showsSuggestions && !model.searchQuery.isEmpty {
                if !model.topSearchResults.isEmpty {
                    Section {
                        ForEach(model.topSearchResults) { item in
                            messageLink(item) {
                                MessageRow(
                                    email: item.email,
                                    hasReminder: model.reminderIds.contains(item.id),
                                    highlightedQuery: model.searchQuery
                                )
                            }
                            .listRowInsets(messageRowInsets)
                        }
                    } header: {
                        searchSectionHeader(String(localized: "Toptreffer"))
                    }
                }

                Section {
                    ForEach(model.senderSuggestions, id: \.self) { sender in
                        Button { submitSearch(field: .sender) } label: {
                            searchSuggestionLabel(sender.displayName, systemImage: "person.crop.circle")
                        }
                    }
                    searchSuggestion(
                        String(localized: "Absender:in enthält: \(model.searchQuery)"),
                        systemImage: "person.crop.circle",
                        field: .sender
                    )
                    searchSuggestion(model.searchQuery, systemImage: "magnifyingglass", field: .text)
                    searchSuggestion(
                        String(localized: "Betreff enthält: \(model.searchQuery)"),
                        systemImage: "envelope",
                        field: .subject
                    )
                    searchSuggestion(
                        String(localized: "Name des Anhangs enthält: \(model.searchQuery)"),
                        systemImage: "paperclip",
                        field: .attachmentName
                    )
                } header: {
                    searchSectionHeader(String(localized: "Vorschläge"))
                }
            } else {
                ForEach(model.displayed) { item in
                    messageLink(item) {
                        MessageRow(
                            email: item.email,
                            hasReminder: model.reminderIds.contains(item.id),
                            highlightedQuery: model.searchQuery
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 16))
                }
            }
        }
        .listStyle(.plain)
    }

    private func searchSuggestion(
        _ title: String,
        systemImage: String,
        field: MailSearchField
    ) -> some View {
        Button { submitSearch(field: field) } label: {
            searchSuggestionLabel(title, systemImage: systemImage)
        }
    }

    private func searchSuggestionLabel(_ title: String, systemImage: String) -> some View {
        Label {
            Text(title).foregroundStyle(.primary)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(.blue)
        }
    }

    private func searchSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.title3.bold())
            .foregroundStyle(.primary)
            .textCase(nil)
    }

    private var searchBar: some View {
        HStack(spacing: 0) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 20))
                .foregroundStyle(.secondary)
                .padding(.trailing, 12)
            TextField(String(localized: "Suchen"), text: $model.searchText)
                .focused($searchFieldFocused)
                .textFieldStyle(.plain)
                .font(.body)
                .submitLabel(.search)
                .onSubmit { submitSearch() }
            Spacer(minLength: 8)
            if !model.searchText.isEmpty {
                Button { model.searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Suchtext löschen"))
            } else {
                Button { searchFieldFocused = true } label: {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Suche aktivieren"))
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 18)
        .frame(minHeight: 48)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private var desktopSearchBar: some View {
        HStack(spacing: 7) {
            Button { searchFieldFocused = true } label: {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Suche aktivieren"))

            TextField(String(localized: "Suchen"), text: $model.searchText)
                .focused($searchFieldFocused)
                .textFieldStyle(.plain)
                .onSubmit { submitSearch() }

            let canClose = searchFieldFocused || !model.searchText.isEmpty
            Button {
                model.searchText = ""
                searchFieldFocused = false
                Task { await model.clearSearchIfNeeded() }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            .disabled(!canClose)
            .opacity(canClose ? 1 : 0)
            .accessibilityHidden(!canClose)
            .accessibilityLabel(String(localized: "Suche schließen"))
        }
        .font(.system(size: 12))
        .padding(.horizontal, 8)
        .frame(height: 27)
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(searchFieldFocused ? SystemAccent.color : .primary.opacity(0.11))
                .allowsHitTesting(false)
        }
    }

    private var desktopMailboxHeader: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(model.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !app.isOnline || app.pendingOutboxCount > 0 {
                    Text(app.refreshStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            HStack(spacing: 8) {
                desktopSearchBar
                Menu {
                    Button {
                        model.filterActive = true
                        showFilterSheet = true
                    } label: {
                        Label(String(localized: "Filter bearbeiten"), systemImage: "line.3.horizontal.decrease")
                    }
                    if model.filterActive {
                        Button {
                            model.filterActive = false
                        } label: {
                            Label(String(localized: "Filter deaktivieren"), systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }
                } label: {
                    Image(systemName: model.filterActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(model.filterActive ? SystemAccent.color : .secondary)
                }
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .accessibilityLabel(String(localized: "E-Mails filtern"))
            }
        }
        .padding(12)
        .background(Color(.systemBackground))
        .overlay(alignment: .bottom) { Divider() }
    }

    /// The filter control, the search field and the compose button - or, while
    /// searching, the search field and a close button.
    ///
    /// Every branch below keeps `searchBar` in the *same* slot of this `HStack`, and
    /// that is load-bearing: SwiftUI identifies siblings by their position, so moving
    /// the field between the branches of an `if` tears down its `TextField` and builds
    /// a new one. Tapping the field then focused a view that was removed from the
    /// responder chain in that very same update, `searchFieldFocused` fell straight
    /// back to `false`, and the resulting focus/layout ping-pong spun until the
    /// scene-update watchdog killed the app (#65 follow-up).
    @ViewBuilder
    private var browsingBottomBar: some View {
        HStack(spacing: 12) {
            if !searchIsActive {
                filterControl
            }

            if model.filterActive && !searchIsActive {
                Spacer(minLength: 0)
            } else {
                searchBar
                    .frame(maxWidth: .infinity)
            }

            if searchIsActive {
                Button {
                    model.searchText = ""
                    searchFieldFocused = false
                    Task { await model.clearSearchIfNeeded() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 20, weight: .semibold))
                        .frame(width: 48, height: 48)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .accessibilityLabel(String(localized: "Suche schließen"))
            } else {
                Button {
                    guard let accountId = model.composeAccountId else { return }
                    composeRequest = ComposeRequest(mode: .new(), accountId: accountId)
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 20))
                        .frame(width: 48, height: 48)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .accessibilityLabel(String(localized: "Neue E-Mail"))
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 8)
        // Keeps `browsingBottomBarHeight` - the scroll clearance reserved for
        // `messageList`'s rows below - honest about this view's actual rendered size
        // instead of a hand-derived constant that could quietly go stale (#94).
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { browsingBottomBarHeight = $0 }
    }

    @ViewBuilder
    private var filterControl: some View {
        if model.filterActive {
            HStack(spacing: 10) {
                Button { model.filterActive = false } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(.blue))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Filter deaktivieren"))
                Button { showFilterSheet = true } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(String(localized: "Gefiltert nach")).font(.footnote.weight(.semibold))
                        HStack(spacing: 3) {
                            Text(model.criteria.summary).font(.footnote)
                            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(.blue)
                    }
                    .lineLimit(1)
                }
                .buttonStyle(.plain)
                .accessibilityHint(String(localized: "Filter bearbeiten"))
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 48)
            .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            Button { model.filterActive = true } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 20))
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Circle())
            .accessibilityLabel(String(localized: "E-Mails filtern"))
        }
    }

    @ToolbarContentBuilder
    private var messageToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            if isSelecting {
                Button {
                    finishSelecting()
                } label: {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel(String(localized: "Auswahl beenden"))
            } else if !isMacCatalyst {
                // This mode switch exists to get touch to the same place a
                // keyboard already reaches on its own - so only iPhone and iPad
                // need the button that switches into it (#87).
                Button(String(localized: "Auswählen")) { editMode = .active }
                    .disabled(searchIsActive || model.displayed.isEmpty)
            }
        }
        if !isMacCatalyst && !isSelecting && !searchIsActive && !model.displayed.isEmpty {
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        Task {
                            await model.load(reset: true)
                            await app.refreshMailboxes()
                        }
                    } label: {
                        Label(String(localized: "Postfach aktualisieren"), systemImage: "arrow.clockwise")
                    }
                    Button {
                        model.filterActive = true
                        showFilterSheet = true
                    } label: {
                        Label(
                            model.filterActive ? String(localized: "Filter bearbeiten") : String(localized: "E-Mails filtern"),
                            systemImage: "line.3.horizontal.decrease"
                        )
                    }
                    if model.filterActive {
                        Button {
                            model.filterActive = false
                        } label: {
                            Label(String(localized: "Filter deaktivieren"), systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel(String(localized: "Weitere Optionen"))
            }
        }
        if isSelecting {
            ToolbarItem(placement: .topBarLeading) {
                Button(model.allDisplayedSelected ? String(localized: "Nichts auswählen") : String(localized: "Alle auswählen")) {
                    if model.allDisplayedSelected {
                        model.selectedIds.removeAll()
                    } else {
                        model.selectAll()
                    }
                }
            }
        }
        if isSelecting {
            ToolbarItem(placement: selectionActionPlacement) {
                Menu {
                    Button {
                        runBatch { await model.batchSetSeen(true) }
                    } label: {
                        Label(String(localized: "Als gelesen markieren"), systemImage: "envelope.open")
                    }
                    Button {
                        runBatch { await model.batchSetSeen(false) }
                    } label: {
                        Label(String(localized: "Als ungelesen markieren"), systemImage: "envelope.badge")
                    }
                    Button {
                        runBatch { await model.batchSetFlagged(true) }
                    } label: {
                        Label(String(localized: "Markieren"), systemImage: "flag")
                    }
                    Button {
                        runBatch { await model.batchSetFlagged(false) }
                    } label: {
                        Label(String(localized: "Markierung entfernen"), systemImage: "flag.slash")
                    }
                } label: {
                    Image(systemName: "flag.badge.ellipsis")
                }
                .disabled(model.selectedDisplayedCount == 0)
                .accessibilityLabel(String(localized: "Auswahl markieren"))
            }
            ToolbarItem(placement: selectionActionPlacement) {
                Button {
                    showBatchMoveSheet = true
                } label: {
                    Image(systemName: "folder")
                }
                .disabled(model.selectedDisplayedCount == 0)
                .accessibilityLabel(String(localized: "Bewegen"))
            }
            ToolbarItem(placement: selectionActionPlacement) {
                // A menu, like the flag/read one next to it: the two ways to share
                // a selection hang off the button they belong to instead of
                // sliding a dialog up over the list (#86).
                Menu {
                    Button {
                        exportSelection(as: .attachments)
                    } label: {
                        Label(String(localized: "Anhänge teilen"), systemImage: "paperclip")
                    }
                    Button {
                        exportSelection(as: .pdf)
                    } label: {
                        Label(String(localized: "Als PDF teilen"), systemImage: "doc.richtext")
                    }
                } label: {
                    if isCollectingExport {
                        ProgressView()
                    } else {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .disabled(model.selectedDisplayedCount == 0 || isCollectingExport)
                .accessibilityLabel(String(localized: "Auswahl teilen"))
            }
            ToolbarItem(placement: selectionActionPlacement) {
                Button(role: .destructive) {
                    runBatch { await model.batchDelete() }
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(model.selectedDisplayedCount == 0)
                .accessibilityLabel(String(localized: "Löschen"))
            }
        }
    }

    // `body` is split into three steps: as one expression it is too much for the type
    // checker of Xcode 26.
    private var listWithBars: some View {
        Group {
            if searchIsActive {
                searchContent
            } else {
                messageList
            }
        }
        .tint(isSelecting ? .blue : .primary)
        .environment(\.editMode, $editMode)
        .safeAreaInset(edge: .top, spacing: 0) {
            if isSelecting {
                selectionHeader
            } else if isMacCatalyst {
                desktopMailboxHeader
            } else if workspace != nil {
                HStack(spacing: 8) {
                    searchBar
                    filterControl
                }
                .padding(10)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !isSelecting && workspace == nil {
                browsingBottomBar
            }
        }
        .overlay {
            if model.isLoading {
                ProgressView()
            } else if model.displayed.isEmpty && !model.showsSuggestions {
                if searchIsActive {
                    ContentUnavailableView.search(text: model.searchQuery)
                } else if !app.isOnline {
                    ContentUnavailableView(
                        String(localized: "Keine E‑Mails im Offline-Speicher"),
                        systemImage: "wifi.slash",
                        description: Text(String(localized: "Sobald wieder eine Verbindung besteht, wird dieses Postfach geladen."))
                    )
                } else {
                    ContentUnavailableView(
                        model.filterActive ? String(localized: "Keine passenden E‑Mails") : String(localized: "Keine E‑Mails"),
                        systemImage: "tray"
                    )
                }
            }
        }
        .navigationTitle(isSelecting || (searchIsActive && !isMacCatalyst) ? "" : model.title)
        .navigationBarTitleDisplayMode(workspace != nil || isSelecting || searchIsActive ? .inline : .large)
        // `.safeAreaInset` was tried for this instead (to give the gap under the
        // title real, controlled sizing), but it renders *above* where the large
        // title itself draws - the large title isn't fixed chrome, it scrolls with
        // the list's own content, so the inset view (which sits above the whole
        // scrollable region) ended up above "Eingang" instead of below it, and broke
        // scrolling in the process. Back to this - a tighter gap than Apple Mail's,
        // but correct and functional (#17 follow-up).
        .navigationSubtitle(isMacCatalyst || isSelecting || searchIsActive ? "" : accountStatusLine)
        .navigationBarBackButtonHidden(isSelecting)
        .navigationDestination(for: MailItem.self) { item in
            MessageDetailView(model: model, key: item.id)
        }
    }

    private var listWithUpdates: some View {
        listWithBars
        .onChange(of: model.searchText) { _, _ in
            // While typing, the local full-text index - matches even without a connection and
            // without waiting for the server (server-side search only happens on „Suchen").
            Task { await model.updateLocalSearch() }
        }
        .onChange(of: model.searchScope) { _, _ in
            Task { await model.refreshSearchScope() }
        }
        .onChange(of: model.displayed.map(\.id)) { _, _ in
            model.pruneSelectionToDisplayed()
        }
        .onChange(of: editMode) { _, mode in
            if mode.isEditing {
                selectionRound += 1
                workspace?.closeMessage()
            } else {
                model.clearSelection()
            }
        }
        .refreshable {
            await model.load(reset: true)
            await app.refreshMailboxes()
        }
        .toolbar {
            if !isMacCatalyst || isSelecting { messageToolbar }
        }
        .desktopMailNavigation(visible: isSelecting || workspace == nil)
        #if targetEnvironment(macCatalyst)
        .onChange(of: macCommands?.request) { _, request in
            if request?.command == .search { searchFieldFocused = true }
        }
        #endif
        .onAppear {
            // Catches returning from the detail view, where a reminder gets
            // scheduled/removed - `.task` above only runs `initialLoad()` once and
            // there's no change notification wired back from the reminder store (#56).
            Task { await model.refreshReminderIds() }
        }
        .task {
            await model.initialLoad()
            #if DEBUG
            await applyDebugLaunchArguments()
            #endif
        }
    }

    var body: some View {
        listWithUpdates
        .sheet(item: $composeRequest) { request in
            ComposeView(mode: request.mode, accountId: request.accountId)
                .environmentObject(app)
        }
        .sheet(isPresented: $showFilterSheet) {
            FilterSheet(model: model)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showBatchMoveSheet) {
            MoveMailboxSheet(excludedMailboxIds: model.moveExclusions) { target in
                runBatch { await model.batchMove(to: target) }
            }
            .environmentObject(app)
        }
        .sheet(item: $messageToMove) { item in
            MoveMailboxSheet(
                excludedMailboxIds: [
                    item.accountId: Set([model.mailbox(forAccount: item.accountId)?.id].compactMap { $0 }),
                ]
            ) { target in
                Task { await model.move(item, to: target) }
            }
            .environmentObject(app)
        }
        #if DEBUG
        .sheet(item: $debugPreviewItem) { item in
            MessageContextPreview(app: app, email: item.email, accountId: item.accountId)
        }
        #endif
        .sheet(item: $selectionExport, onDismiss: {
            exportNotice = pendingExportNotice
            pendingExportNotice = nil
        }) { export in
            ShareSheet(items: export.urls) { selectionExport = nil }
        }
        .alert(exportNotice?.title ?? "", isPresented: .init(
            get: { exportNotice != nil },
            set: { if !$0 { exportNotice = nil } }
        )) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(exportNotice?.message ?? "")
        }
        .alert(String(localized: "Fehler"), isPresented: .init(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    #if DEBUG
    private func applyDebugLaunchArguments() async {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-autoFilter") {
            model.filterActive = true
        }
        if args.contains("-autoFilterSheet") {
            model.filterActive = true
            showFilterSheet = true
        }
        if let index = args.firstIndex(of: "-autoSearch"), args.indices.contains(index + 1) {
            model.searchText = args[index + 1]
            #if targetEnvironment(macCatalyst)
            macCommands?.request = .init(command: .search)
            #else
            searchFieldFocused = true
            #endif
        }
        if let index = args.firstIndex(of: "-autoSubmitSearch"), args.indices.contains(index + 1) {
            model.searchText = args[index + 1]
            await model.submitSearch()
        }
        if args.contains("-autoSelectMessages") {
            editMode = .active
            model.selectedIds = Set(model.displayed.prefix(2).map(\.id))
        }
        // Selects every mail the server reports an attachment for and exports
        // them - the share sheet is the one step of #84 that can't be driven from
        // here, so this at least gets the collection itself in front of a camera.
        if args.contains("-autoExportAttachments") {
            editMode = .active
            model.selectedIds = Set(
                model.displayed.filter { $0.email.hasAttachment == true }.map(\.id)
            )
            exportSelection(as: .attachments)
        }
        // The same for the PDF half of the share menu (#86), over the first few
        // mails - every mail can become a PDF, so which ones they are is beside
        // the point, and a whole mailbox would render for a while.
        if args.contains("-autoExportSelectionAsPDF") {
            editMode = .active
            model.selectedIds = Set(model.displayed.prefix(3).map(\.id))
            exportSelection(as: .pdf)
        }
        // Selects one mail per account instead of the first two of the list, so a
        // batch action in the combined inbox actually has to split across accounts.
        if args.contains("-autoSelectAcrossAccounts") {
            editMode = .active
            var seen = Set<String>()
            model.selectedIds = Set(
                model.displayed
                    .filter { seen.insert($0.accountId).inserted }
                    .map(\.id)
            )
        }
        // Exercises the cross-account move end to end (#11) without a tap: moves
        // the first displayed mail from its own account into another configured
        // account's Archive (falling back to its Inbox if it has none). No-op with
        // fewer than two accounts.
        if args.contains("-autoCrossAccountMove"),
           let item = model.displayed.first,
           let other = app.accounts.first(where: { $0.id != item.accountId }),
           let targetMailbox = app.mailbox(role: "archive", accountId: other.id)
               ?? app.mailbox(role: "inbox", accountId: other.id) {
            await model.move(item, to: MailboxRef(accountId: other.id, mailbox: targetMailbox))
        }
        if let index = args.firstIndex(of: "-autoMessagePreview") {
            let needle: String? = args.indices.contains(index + 1) && !args[index + 1].hasPrefix("-")
                ? args[index + 1] : nil
            debugPreviewItem = needle.flatMap { value in
                model.displayed.first {
                    ($0.email.subject ?? "").localizedCaseInsensitiveContains(value)
                }
            } ?? model.displayed.first
        }
        if let index = args.firstIndex(of: "-autoOpenEmail") {
            let needle: String? = args.indices.contains(index + 1) && !args[index + 1].hasPrefix("-")
                ? args[index + 1] : nil
            let target = needle.flatMap { n in
                model.displayed.first {
                    ($0.email.subject ?? "").localizedCaseInsensitiveContains(n)
                }
            } ?? model.displayed.first
            if let target {
                openMessage(target)
            }
        }
    }
    #endif
}

struct MessageRow: View {
    @AppStorage(MailPreferences.previewLinesKey, store: MailPreferences.store)
    private var configuredPreviewLines = 2
    /// Checked here too, not just inside `SenderAvatar` itself, so hiding it
    /// actually closes up this row's `HStack` spacing instead of leaving it
    /// reserved around a zero-size view (#87 follow-up).
    @AppStorage(MailPreferences.hideAvatarsKey, store: MailPreferences.store)
    private var hideAvatars = false

    private var previewLines: Int { MailPreferences.previewLines(configuredPreviewLines) }
    let email: Email
    var hasReminder: Bool = false
    var highlightedQuery: String?

    private var isDesktop: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        false
        #endif
    }

    private var bodyFont: Font { isDesktop ? .system(size: 12) : .subheadline }

    private func highlighted(_ value: String) -> AttributedString {
        var result = AttributedString(value)
        guard let query = highlightedQuery?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty,
              let range = result.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return result
        }
        result[range].backgroundColor = .yellow.opacity(0.35)
        return result
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(Color.blue)
                .frame(width: isDesktop ? 6 : 8, height: isDesktop ? 6 : 8)
                .opacity(email.isUnread ? 1 : 0)
                .accessibilityLabel(String(localized: "Ungelesen"))
                .accessibilityHidden(!email.isUnread)
                .padding(.top, isDesktop ? 6 : 18)

            if !hideAvatars {
                SenderAvatar(email: email, size: isDesktop ? 28 : 44)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(highlighted(email.fromDisplay))
                        .font(isDesktop
                            ? .system(size: 13, weight: email.isUnread ? .semibold : .medium)
                            : .body.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(MailDates.listLabel(email.receivedAt))
                        .font(isDesktop ? .caption.monospacedDigit() : .subheadline)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    if email.isFlagged {
                        Image(systemName: "flag.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityLabel(String(localized: "Markiert"))
                    }
                    if hasReminder {
                        Image(systemName: "bell.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityLabel(String(localized: "Erinnerung"))
                    }
                    if email.hasAttachment == true {
                        Image(systemName: "paperclip")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(String(localized: "Anhang"))
                    }
                    Text(highlighted(email.subjectDisplay))
                        .font(bodyFont)
                        .lineLimit(1)
                }
                if previewLines > 0, isDesktop {
                    if let preview = email.previewDisplay {
                        Text(highlighted(preview))
                            .font(bodyFont)
                            .foregroundStyle(.secondary)
                            .lineLimit(previewLines)
                    }
                } else if previewLines > 0 {
                    // Keep equal row heights for short/missing previews at Dynamic Type sizes.
                    ZStack(alignment: .topLeading) {
                        Text(verbatim: Array(repeating: " ", count: previewLines).joined(separator: "\n"))
                            .font(.subheadline)
                            .hidden()
                            .accessibilityHidden(true)

                        if let preview = email.previewDisplay {
                            Text(highlighted(preview))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(previewLines)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        // One element per mail for VoiceOver, also while selecting, where no button
        // around the row holds its parts together.
        .accessibilityElement(children: .combine)
    }
}
