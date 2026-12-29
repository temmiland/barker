import SwiftUI

struct MailboxListView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.mailWorkspace) private var workspace
    @Environment(\.openWindow) private var openWindow
    @State private var showCompose = false
    @State private var newMailboxAccountId: String?
    @State private var showUndoDialog = false
    /// Whether the combined inbox's row of individual accounts is folded away (#72).
    @AppStorage("mailboxListUnifiedInboxCollapsed") private var isUnifiedSectionCollapsed = false
    @State private var isEditingMailboxes = false
    @State private var mailboxToEdit: MailboxRef?
    @State private var isChangingMailbox = false
    @State private var mailboxError: String?
    /// iPad's settings entry point (#87 follow-up). A sheet rather than the push
    /// navigation iPhone still uses: on iPad this list is a permanently visible
    /// sidebar with `List(selection:)` driving `sidebarSelection`, and pushing
    /// settings onto the *same* `NavigationStack` that binding lives in meant
    /// picking a different mailbox while settings was open popped settings right
    /// back off - the list's own selection change reads as "go back". A sheet has
    /// no such coupling. The Mac doesn't use this at all - there settings is its
    /// own window instead (see `settingsMenuEntry`).
    @State private var showSettingsSheet = false
    /// Mac-only right-click actions on a mailbox row (#87 follow-up).
    @State private var mailboxPendingDeletion: MailboxRef?
    /// A folded mailbox's chevron has to be lightened in opposite directions per
    /// appearance - see `mailboxRow`.
    @Environment(\.colorScheme) private var colorScheme

    /// Icon size, text size, row padding and fold-chevron hit target for mailbox/
    /// inbox rows. iPhone and iPad keep the touch-sized values this view always
    /// had. The Mac Catalyst target opts out of UIKit's automatic 77% window
    /// scale-down ("Optimize Interface for Mac", #87's own build setting), so
    /// those same values render oversized there - a `NavigationSplitView`
    /// sidebar column full of 44pt touch targets and body-sized text, instead of
    /// the compact rows every native Mac sidebar uses. Trimmed by hand to match.
    private var sidebarIconSize: CGFloat {
        #if targetEnvironment(macCatalyst)
        14
        #else
        19
        #endif
    }

    private var sidebarRowFont: Font {
        #if targetEnvironment(macCatalyst)
        .system(size: 12)
        #else
        .body
        #endif
    }

    private var sidebarLabelSpacing: CGFloat {
        #if targetEnvironment(macCatalyst)
        7
        #else
        12
        #endif
    }

    private var sidebarIconColumn: CGFloat {
        #if targetEnvironment(macCatalyst)
        20
        #else
        28
        #endif
    }

    private var sidebarRowVerticalPadding: CGFloat {
        #if targetEnvironment(macCatalyst)
        1
        #else
        2
        #endif
    }

    private var sidebarChevronHitSize: CGFloat {
        #if targetEnvironment(macCatalyst)
        22
        #else
        44
        #endif
    }

    /// A row's icon sat flush against the sidebar's left inset, and the fold chevron
    /// flush against its right - Mail leaves a few points of breathing room on both
    /// edges (#87 follow-up).
    private var sidebarLeadingPadding: CGFloat {
        #if targetEnvironment(macCatalyst)
        4
        #else
        0
        #endif
    }

    private var sidebarChevronTrailingPadding: CGFloat {
        #if targetEnvironment(macCatalyst)
        4
        #else
        0
        #endif
    }

    /// A sidebar row holds one line of text. `List`'s own default keeps every row at
    /// touch height, which on the Mac reads as a column of oversized buttons rather
    /// than a sidebar (#87).
    private var sidebarMinRowHeight: CGFloat {
        #if targetEnvironment(macCatalyst)
        24
        #else
        36
        #endif
    }

    /// Drives the sidebar's *native* selection highlight - the inset, rounded,
    /// appearance-aware bar Mail draws, which also greys out when the window gives up
    /// focus. Painting a `listRowBackground` by hand instead gets an edge-to-edge blue
    /// band that matches nothing on either platform.
    ///
    /// Writing the binding is what a click on a row does, so a selection still ends up
    /// in `openMailbox`/`openUnifiedInbox` - the same path the iPhone's navigation link
    /// takes (#87).
    private var sidebarSelection: Binding<MailWorkspace.MailboxSelection?> {
        Binding(
            get: { workspace?.mailboxSelection },
            set: { selection in
                switch selection {
                case .none:
                    break
                case .unified:
                    openUnifiedInbox()
                case let .mailbox(accountId, mailboxId):
                    guard let mailbox = app.mailbox(id: mailboxId, accountId: accountId) else { return }
                    openMailbox(MailboxRef(accountId: accountId, mailbox: mailbox))
                }
            }
        )
    }

    /// `List(selection:)`'s own highlight under Mac Catalyst turned out not to be
    /// appearance-aware: it painted every selected row with the same light-mode grey
    /// regardless of the system's actual (dark) appearance. Painted by hand instead,
    /// off `.primary` the same way `foldChevron`'s opacity already does above, so it
    /// derives from the current appearance rather than hard-coding one tone (#87).
    ///
    /// Inset and rounded, not edge-to-edge: `.listRowBackground` fills the row's full
    /// bounds by default, which is the other half of what didn't look native about the
    /// system highlight it's replacing - Mail's own selection pill sits a few points in
    /// from both edges with rounded corners, not flush against them.
    ///
    /// Sidebar only: on the iPhone, `nil` leaves the inset-grouped list its own cell
    /// background. `Color.clear` there let the grouped backdrop show through every row
    /// with a fold chevron, tinting those rows unlike the rest of the list.
    private func sidebarRowBackground(_ selection: MailWorkspace.MailboxSelection) -> (some View)? {
        workspace == nil ? nil : sidebarHighlight(selection)
    }

    @ViewBuilder
    private func sidebarHighlight(_ selection: MailWorkspace.MailboxSelection) -> some View {
        if workspace?.mailboxSelection == selection {
            #if targetEnvironment(macCatalyst)
            RoundedRectangle(cornerRadius: 6)
                .fill(SystemAccent.color.opacity(colorScheme == .dark ? 0.25 : 0.16))
                .padding(.horizontal, 8)
            #else
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.08))
                .padding(.horizontal, 8)
            #endif
        } else {
            Color.clear
        }
    }

    /// One mailbox row.
    ///
    /// A mailbox with children carries the fold control at the *trailing* edge, in place
    /// of the navigation chevron a `NavigationLink` would draw there - which is why such a
    /// row is a `Button` that pushes the destination itself rather than a link: two
    /// chevrons at the same edge, one to navigate and one to fold, would be nonsense.
    /// Rows without children stay ordinary links.
    @ViewBuilder
    private func mailboxRow(
        _ row: AppState.MailboxTreeRow, accountId: String, isCollapsed: Bool
    ) -> some View {
        let ref = MailboxRef(accountId: accountId, mailbox: row.mailbox)
        if row.hasChildren {
            HStack(spacing: 0) {
                if workspace == nil {
                    Button {
                        openMailbox(ref)
                    } label: {
                        mailboxLabel(row)
                            // Without this the button only reacts on the text and icon
                            // themselves, leaving the gap between them and the chevron dead.
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    // A plain label in the sidebar: the row's tag and the list's
                    // selection do the opening, and a `Button` here would swallow the
                    // click before the list ever saw it. The fold button beside it
                    // still takes its own taps.
                    mailboxLabel(row)
                    Spacer(minLength: 0)
                }

                foldChevron(isCollapsed: isCollapsed) {
                    app.setMailboxCollapsed(
                        !isCollapsed, mailboxId: row.mailbox.id, accountId: accountId
                    )
                } accessibilityLabel: {
                    isCollapsed ? String(localized: "Unterpostfächer einblenden") : String(localized: "Unterpostfächer ausblenden")
                }
            }
            .tag(MailWorkspace.MailboxSelection.mailbox(accountId: ref.accountId, mailboxId: ref.mailbox.id))
            .listRowBackground(
                sidebarRowBackground(.mailbox(accountId: ref.accountId, mailboxId: ref.mailbox.id))
            )
            #if targetEnvironment(macCatalyst)
            .contextMenu { mailboxContextMenu(ref) }
            #endif
        } else {
            mailboxLink(ref) {
                mailboxLabel(row)
            }
        }
    }

    /// The fold control shared by any row that also stays independently navigable - see
    /// `mailboxRow`'s doc comment for why it can't just be a `NavigationLink`'s own
    /// trailing chevron.
    private func foldChevron(
        isCollapsed: Bool, action: @escaping () -> Void, accessibilityLabel: () -> String
    ) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.22), action)
        } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                // Lighter than the navigation chevrons beside it while folded, so the two
                // can be told apart at a glance.
                //
                // The opacity has to flip with the appearance, which is not obvious:
                // `primary` is black on light and white on dark, so the *same* reduced
                // opacity lightens the glyph in one and darkens it in the other. Measured
                // against the neighbouring chevrons - light mode 203, dark mode 83 on a
                // 0-255 scale - these two values put the folded one at roughly 228 and
                // 150: lighter in both.
                .foregroundStyle(
                    isCollapsed
                        ? AnyShapeStyle(Color.primary.opacity(colorScheme == .dark ? 0.55 : 0.12))
                        : AnyShapeStyle(.tertiary)
                )
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                // The target is the whole strip, not the glyph - a chevron on its own is
                // far under the 44pt Apple asks for, and it sits right next to a row that
                // would happily take the miss. Trailing alignment inside that strip, so
                // the glyph lands where a NavigationLink draws its own chevron and the two
                // line up down the column. Shrunk on Mac Catalyst (`sidebarChevronHitSize`)
                // - a fixed 44pt-tall element forces its whole row to that height, which is
                // what was blowing up every sidebar row's height on the Mac (#87).
                .frame(width: sidebarChevronHitSize, height: sidebarChevronHitSize, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, sidebarChevronTrailingPadding)
        .accessibilityLabel(accessibilityLabel())
    }

    private func editableMailboxRow(_ row: AppState.MailboxTreeRow, accountId: String) -> some View {
        HStack(spacing: 12) {
            Button {
                isChangingMailbox = true
                Task {
                    defer { isChangingMailbox = false }
                    do {
                        try await app.setMailboxSubscribed(
                            row.mailbox.isSubscribed == false,
                            accountId: accountId, mailboxId: row.mailbox.id
                        )
                    } catch { mailboxError = error.localizedDescription }
                }
            } label: {
                Image(systemName: row.mailbox.isSubscribed == false ? "circle" : "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(row.mailbox.isSubscribed == false ? Color.secondary : .blue)
                    // A fixed 44pt touch target here forces the whole row to that
                    // height regardless of list style - the same issue `foldChevron`
                    // had on the Mac sidebar (#87).
                    .frame(width: sidebarChevronHitSize, height: sidebarChevronHitSize)
            }
            .buttonStyle(.plain)
            .disabled(isChangingMailbox || !app.isOnline)
            .accessibilityLabel(
                row.mailbox.isSubscribed == false
                    ? String(localized: "\(AppState.displayName(for: row.mailbox)) einblenden")
                    : String(localized: "\(AppState.displayName(for: row.mailbox)) ausblenden")
            )

            Button {
                mailboxToEdit = MailboxRef(accountId: accountId, mailbox: row.mailbox)
            } label: {
                HStack {
                    mailboxLabel(row)
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isChangingMailbox || !(row.mailbox.canRename || row.mailbox.canDelete))
        }
    }

    /// Icon, name and unread count - the part that looks the same either way.
    private func mailboxLabel(_ row: AppState.MailboxTreeRow) -> some View {
        HStack(spacing: sidebarLabelSpacing) {
            Image(systemName: AppState.icon(for: row.mailbox))
                .font(.system(size: sidebarIconSize))
                .foregroundStyle(SystemAccent.color)
                .frame(width: sidebarIconColumn)
            Text(AppState.displayName(for: row.mailbox))
                .font(sidebarRowFont)
                .lineLimit(1)
            Spacer()
            if let unread = row.mailbox.unreadEmails, unread > 0 {
                Text("\(unread)")
                    .font(sidebarRowFont)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(String(localized: "\(unread) ungelesen"))
            }
        }
        .padding(.vertical, sidebarRowVerticalPadding)
        .padding(.leading, sidebarLeadingPadding + CGFloat(row.depth) * 16)
    }

    /// Icon, title and unread count for a plain inbox row - shared by the combined
    /// inbox row and each account's own inbox listed under it (#72).
    private func inboxRow(icon: String, title: String, unread: Int?) -> some View {
        HStack(spacing: sidebarLabelSpacing) {
            Image(systemName: icon)
                .font(.system(size: sidebarIconSize))
                .foregroundStyle(SystemAccent.color)
                .frame(width: sidebarIconColumn)
            Text(title)
                .font(sidebarRowFont)
                .lineLimit(1)
            Spacer()
            if let unread, unread > 0 {
                Text("\(unread)")
                    .font(sidebarRowFont)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(String(localized: "\(unread) ungelesen"))
            }
        }
        .padding(.vertical, sidebarRowVerticalPadding)
        .padding(.leading, sidebarLeadingPadding)
    }

    private var composePlacement: ToolbarItemPlacement {
        workspace == nil ? .bottomBar : .topBarTrailing
    }

    /// The overflow menu's "Einstellungen" entry, one of three different
    /// presentations depending on platform/idiom (#87):
    /// - Mac: opens the separate settings `Window`.
    /// - iPad (a sidebar sharing `List(selection:)` with mailbox picking): a sheet,
    ///   so picking a mailbox can no longer pop it off screen (see `showSettingsSheet`).
    /// - iPhone: unchanged - a plain pushed destination on its own nav stack, where
    ///   there is no sidebar selection underneath to conflict with it.
    @ViewBuilder
    private var settingsMenuEntry: some View {
        #if targetEnvironment(macCatalyst)
        Button {
            openWindow(id: "settings")
        } label: {
            Label(String(localized: "Einstellungen"), systemImage: "gearshape")
        }
        #else
        if workspace == nil {
            NavigationLink {
                SettingsView()
            } label: {
                Label(String(localized: "Einstellungen"), systemImage: "gearshape")
            }
        } else {
            Button {
                showSettingsSheet = true
            } label: {
                Label(String(localized: "Einstellungen"), systemImage: "gearshape")
            }
        }
        #endif
    }

    private func openMailbox(_ ref: MailboxRef) {
        if let workspace { workspace.select(ref, app: app) }
        else { app.navPath.append(ref) }
    }

    private func openUnifiedInbox() {
        if let workspace { workspace.selectUnified(app: app) }
        else { app.navPath.append(UnifiedInboxRef()) }
    }

    @ViewBuilder
    private func mailboxLink<Label: View>(_ ref: MailboxRef, @ViewBuilder label: () -> Label) -> some View {
        if workspace == nil {
            NavigationLink(value: ref, label: label)
        } else {
            let selection = MailWorkspace.MailboxSelection.mailbox(accountId: ref.accountId, mailboxId: ref.mailbox.id)
            label()
                .tag(selection)
                .listRowBackground(sidebarRowBackground(selection))
                #if targetEnvironment(macCatalyst)
                .contextMenu { mailboxContextMenu(ref) }
                #endif
        }
    }

    #if targetEnvironment(macCatalyst)
    /// Right-click actions on a mailbox row (#87) - exposes what `AppState` and
    /// `NewMailboxSheet` already support, the same as "Postfächer bearbeiten"
    /// could on iPhone/iPad: rename, delete, mark everything in it read. Nothing
    /// here is new backend capability.
    @ViewBuilder
    private func mailboxContextMenu(_ ref: MailboxRef) -> some View {
        Button {
            markAllAsRead(ref)
        } label: {
            Label(String(localized: "Alle als gelesen markieren"), systemImage: "envelope.open")
        }
        .disabled((ref.mailbox.unreadEmails ?? 0) == 0)
        Button {
            mailboxToEdit = ref
        } label: {
            Label(String(localized: "Umbenennen…"), systemImage: "pencil")
        }
        // `isChangingMailbox` too, matching `editableMailboxRow`'s own rename/
        // delete button (#87 follow-up) - without it, renaming mid-flight of an
        // in-progress subscribe/unsubscribe toggle races that request.
        .disabled(isChangingMailbox || !ref.mailbox.canRename)
        Button(role: .destructive) {
            mailboxPendingDeletion = ref
        } label: {
            Label(String(localized: "Löschen…"), systemImage: "trash")
        }
        // Matches `NewMailboxSheet`'s own delete button's guard exactly (#87
        // follow-up) - offline, `app.deleteMailbox` would just throw and this
        // path should look disabled up front like every other mailbox edit
        // control, not open a confirmation dialog first and fail after.
        .disabled(
            isChangingMailbox || !ref.mailbox.canDelete || !app.isOnline
                || app.mailboxes(accountId: ref.accountId).contains { $0.parentId == ref.mailbox.id }
        )
    }

    /// Loads the mailbox just far enough to select everything currently fetched and
    /// reuses the same batch path the multi-select toolbar already drives
    /// (`MessageListModel.batchSetSeen`) - see `ReminderMessageDestination` for the
    /// same "spin up a standalone model" pattern. Only reaches messages the initial
    /// page loads, like the rest of the app's local-first list (#87 follow-up).
    private func markAllAsRead(_ ref: MailboxRef) {
        Task {
            let model = MessageListModel(app: app, accountId: ref.accountId, mailbox: ref.mailbox)
            // No server sync needed - only reaches messages the initial page loads
            // either way, so a full mailbox sync first would only add network cost
            // and latency without widening what this actually marks read (#87).
            await model.initialLoad(sync: false)
            model.selectAll()
            await model.batchSetSeen(true)
            // No list shows this model, so nobody else would report it.
            if let message = model.errorMessage { mailboxError = message }
        }
    }

    private struct SidebarDisclosure {
        let isCollapsed: Bool
        let accessibilityLabel: String
        let toggle: () -> Void
    }

    private var desktopSidebar: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if app.showsUnifiedInbox { desktopInboxes }
                    ForEach(app.accounts) { session in
                        desktopAccount(session)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 12)
            }
            .background(Color(uiColor: .secondarySystemBackground))
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                moveDesktopSidebarSelection(by: press.key == .upArrow ? -1 : 1, proxy: proxy)
            }
        }
    }

    private var desktopInboxes: some View {
        VStack(spacing: 2) {
            desktopRow(
                .unified, icon: "tray.2.fill", title: AppState.unifiedInboxTitle,
                unread: app.unifiedInboxUnread,
                disclosure: SidebarDisclosure(
                    isCollapsed: isUnifiedSectionCollapsed,
                    accessibilityLabel: isUnifiedSectionCollapsed
                        ? String(localized: "Postfächer einblenden") : String(localized: "Postfächer ausblenden"),
                    toggle: { isUnifiedSectionCollapsed.toggle() }
                )
            ) {
                openUnifiedInbox()
            }
            if !isUnifiedSectionCollapsed {
                ForEach(app.unifiedInboxSources) { source in
                    let ref = MailboxRef(accountId: source.accountId, mailbox: source.mailbox)
                    desktopMailbox(ref, depth: 1, title: app.email(accountId: source.accountId))
                }
            }
        }
    }

    private func desktopAccount(_ session: AppState.AccountSession) -> some View {
        let isCollapsed = session.stored.mailboxSectionCollapsed ?? false
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Button {
                    app.setMailboxSectionCollapsed(!isCollapsed, accountId: session.id)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .frame(width: 11)
                        Text(session.email)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(session.email)
                .accessibilityAddTraits(.isHeader)

                Button {
                    newMailboxAccountId = session.id
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Neues Postfach"))
                .accessibilityLabel(String(localized: "Neues Postfach"))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .frame(height: 20)

            if !isCollapsed {
                let collapsed = app.collapsedMailboxIds(accountId: session.id)
                ForEach(visibleDesktopMailboxes(session)) { row in
                    let ref = MailboxRef(accountId: session.id, mailbox: row.mailbox)
                    let isBranchCollapsed = collapsed.contains(row.mailbox.id)
                    let disclosure = row.hasChildren ? SidebarDisclosure(
                        isCollapsed: isBranchCollapsed,
                        accessibilityLabel: isBranchCollapsed
                            ? String(localized: "Unterpostfächer einblenden") : String(localized: "Unterpostfächer ausblenden"),
                        toggle: {
                            app.setMailboxCollapsed(!isBranchCollapsed, mailboxId: row.mailbox.id, accountId: session.id)
                        }
                    ) : nil
                    desktopMailbox(ref, depth: row.depth, disclosure: disclosure)
                }
            }
        }
    }

    private func visibleDesktopMailboxes(_ session: AppState.AccountSession) -> [AppState.MailboxTreeRow] {
        AppState.mailboxTree(
            session.mailboxes.filter { $0.isSubscribed != false },
            collapsed: app.collapsedMailboxIds(accountId: session.id)
        )
    }

    private func desktopMailbox(
        _ ref: MailboxRef, depth: Int, title: String? = nil, disclosure: SidebarDisclosure? = nil
    ) -> some View {
        desktopRow(
            .mailbox(accountId: ref.accountId, mailboxId: ref.mailbox.id),
            icon: title == nil ? AppState.icon(for: ref.mailbox) : "tray",
            title: title ?? AppState.displayName(for: ref.mailbox),
            unread: ref.mailbox.unreadEmails, depth: depth, disclosure: disclosure
        ) {
            openMailbox(ref)
        }
        .contextMenu { mailboxContextMenu(ref) }
    }

    private func desktopRow(
        _ selection: MailWorkspace.MailboxSelection, icon: String, title: String, unread: Int?,
        depth: Int = 0, disclosure: SidebarDisclosure? = nil, activate: @escaping () -> Void
    ) -> some View {
        let isSelected = workspace?.mailboxSelection == selection
        return HStack(spacing: 0) {
            Button(action: activate) {
                HStack(spacing: 8) {
                    Image(systemName: icon)
                        .font(.system(size: 14))
                        .foregroundStyle(SystemAccent.color)
                        .frame(width: 17)
                    Text(title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let unread, unread > 0 {
                        Text("\(unread)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(String(localized: "\(unread) ungelesen"))
                    }
                }
                .padding(.leading, 7 + CGFloat(depth) * 13)
                .padding(.trailing, 7)
                .frame(height: 25)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffectDisabled()
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if let disclosure {
                Button(action: disclosure.toggle) {
                    Image(systemName: disclosure.isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 25)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 3)
                .accessibilityLabel(disclosure.accessibilityLabel)
            }
        }
        .background(
            isSelected ? SystemAccent.color.opacity(colorScheme == .dark ? 0.26 : 0.15) : Color.clear,
            in: .rect(cornerRadius: 6)
        )
        .id(selection)
    }

    private func moveDesktopSidebarSelection(by offset: Int, proxy: ScrollViewProxy) -> KeyPress.Result {
        var choices: [MailWorkspace.MailboxSelection] = []
        if app.showsUnifiedInbox {
            choices.append(.unified)
            if !isUnifiedSectionCollapsed {
                choices += app.unifiedInboxSources.map { .mailbox(accountId: $0.accountId, mailboxId: $0.mailbox.id) }
            }
        }
        for session in app.accounts where session.stored.mailboxSectionCollapsed != true {
            choices += visibleDesktopMailboxes(session).map { .mailbox(accountId: session.id, mailboxId: $0.mailbox.id) }
        }
        // The per-account inbox also appears under the combined inbox.
        var seen = Set<MailWorkspace.MailboxSelection>()
        choices = choices.filter { seen.insert($0).inserted }
        guard !choices.isEmpty else { return .ignored }
        let current = workspace?.mailboxSelection.flatMap { choices.firstIndex(of: $0) }
        let index = current.map { min(max($0 + offset, 0), choices.count - 1) } ?? 0
        let next = choices[index]
        sidebarSelection.wrappedValue = next
        proxy.scrollTo(next)
        return .handled
    }
    #endif

    /// The list itself. The sidebar hands `List` a selection binding - that is what
    /// buys the native highlight, keyboard navigation between mailboxes and the
    /// greyed-out selection of an unfocused window. The iPhone's push list has no
    /// such notion and keeps its plain `List` (#87).
    @ViewBuilder
    private var listBody: some View {
        #if targetEnvironment(macCatalyst)
        if workspace != nil { desktopSidebar }
        else { mailboxList }
        #else
        mailboxList
        #endif
    }

    @ViewBuilder
    private var mailboxList: some View {
        if workspace == nil {
            List { listContent }
        } else {
            List(selection: sidebarSelection) { listContent }
                .environment(\.defaultMinListRowHeight, sidebarMinRowHeight)
        }
    }

    @ViewBuilder
    private var listContent: some View {
        if app.showsUnifiedInbox {
            Section {
                HStack(spacing: 0) {
                    if workspace == nil {
                        Button {
                            openUnifiedInbox()
                        } label: {
                            inboxRow(
                                icon: "tray.2.fill", title: AppState.unifiedInboxTitle,
                                unread: app.unifiedInboxUnread
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        inboxRow(
                            icon: "tray.2.fill", title: AppState.unifiedInboxTitle,
                            unread: app.unifiedInboxUnread
                        )
                        Spacer(minLength: 0)
                    }

                    foldChevron(isCollapsed: isUnifiedSectionCollapsed) {
                        isUnifiedSectionCollapsed.toggle()
                    } accessibilityLabel: {
                        isUnifiedSectionCollapsed ? String(localized: "Postfächer einblenden") : String(localized: "Postfächer ausblenden")
                    }
                }
                .tag(MailWorkspace.MailboxSelection.unified)
                .listRowBackground(sidebarRowBackground(.unified))

                // Every account's own inbox, listed right under the combined one
                // instead of behind a separate switcher control (#72), foldable
                // away like any other mailbox section.
                if !isUnifiedSectionCollapsed {
                    ForEach(app.unifiedInboxSources) { source in
                        mailboxLink(MailboxRef(accountId: source.accountId, mailbox: source.mailbox)) {
                            inboxRow(
                                icon: "tray", title: app.email(accountId: source.accountId),
                                unread: source.mailbox.unreadEmails
                            )
                        }
                    }
                }
            }
        }

        ForEach(app.accounts) { session in
            accountSection(session)
        }
    }

    /// One account and its mailboxes.
    ///
    /// The sidebar uses a real, collapsible `Section` header, which is what puts the
    /// account name in the small grey type Mail uses for "iCloud" and hands the
    /// collapse chevron to the system. The iPhone keeps the `DisclosureGroup` row it
    /// has shipped with since #21/#73 - as a section header the account would lose the
    /// full-size row treatment that list is built around (#87).
    @ViewBuilder
    private func accountSection(_ session: AppState.AccountSession) -> some View {
        let isExpanded = Binding(
            get: { isEditingMailboxes || !(session.stored.mailboxSectionCollapsed ?? false) },
            set: { expanded in app.setMailboxSectionCollapsed(!expanded, accountId: session.id) }
        )

        if workspace == nil {
            Section {
                DisclosureGroup(isExpanded: isExpanded) {
                    mailboxRows(session)
                        // Slightly negative rather than the list's own
                        // default: the DisclosureGroup already indents its
                        // content beyond that default, and this leading value
                        // lands the icon at the same column as the "Alle
                        // Postfächer" row above (#73), which has no override
                        // and so sits at the plain default (tuned by eye on
                        // device - 0 landed a hair to the right of it).
                        .listRowInsets(
                            EdgeInsets(top: 0, leading: -3, bottom: 0, trailing: 18)
                        )
                } label: {
                    accountHeader(session)
                }
            }
        } else {
            Section(isExpanded: isExpanded) {
                mailboxRows(session)
            } header: {
                accountHeader(session)
            }
        }
    }

    private func accountHeader(_ session: AppState.AccountSession) -> some View {
        HStack {
            // On the iPhone push list this is a regular, full-weight row like any
            // other. In the sidebar it plays the part a native `Section` header plays
            // in Apple's own Mail sidebar - out of the way of the mailboxes it groups -
            // even though, unlike a plain header, it stays interactive here (#87).
            Text(session.email)
                .textCase(nil)
                #if targetEnvironment(macCatalyst)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.7))
                #else
                .font(workspace == nil ? .body : .callout.weight(.semibold))
                .foregroundStyle(workspace == nil ? .primary : .secondary)
                #endif
                .lineLimit(1)
            Spacer()
            Button {
                newMailboxAccountId = session.id
            } label: {
                Image(systemName: "plus.circle")
                    .font(.system(size: sidebarIconSize))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Neues Postfach"))
        }
        // Tuned by eye on device to align with the mailbox icons
        // below it (#73).
        .padding(.leading, 2)
    }

    private func mailboxRows(_ session: AppState.AccountSession) -> some View {
        let collapsed = app.collapsedMailboxIds(accountId: session.id)
        return ForEach(
            AppState.mailboxTree(
                isEditingMailboxes ? session.mailboxes : session.mailboxes.filter { $0.isSubscribed != false },
                collapsed: isEditingMailboxes ? [] : collapsed
            )
        ) { row in
            if isEditingMailboxes {
                editableMailboxRow(row, accountId: session.id)
            } else {
                mailboxRow(row, accountId: session.id, isCollapsed: collapsed.contains(row.mailbox.id))
            }
        }
    }

    var body: some View {
        NavigationStack(path: $app.navPath) {
            listBody
            .modifier(MailboxListStyle(isSidebar: workspace != nil))
            .navigationBarTitleDisplayMode(workspace == nil ? .large : .inline)
            .navigationTitle(String(localized: "Postfächer"))
            // `.safeAreaInset` was tried for this instead (to give the gap under the
            // title real, controlled sizing), but it renders *above* where the large
            // title itself draws - the large title isn't fixed chrome, it scrolls
            // with the list's own content, so the inset view (which sits above the
            // whole scrollable region) ended up above the title instead of below it,
            // and broke scrolling in the process. Back to this - a tighter gap than
            // Apple Mail's, but correct and functional (#17 follow-up).
            .navigationSubtitle(app.refreshStatus)
            .navigationDestination(for: MailboxRef.self) { ref in
                MessageListView(app: app, accountId: ref.accountId, mailbox: ref.mailbox)
                    .id(MailboxSource(accountId: ref.accountId, mailbox: ref.mailbox).id)
            }
            .navigationDestination(for: UnifiedInboxRef.self) { _ in
                MessageListView(
                    app: app,
                    sources: app.unifiedInboxSources,
                    title: AppState.unifiedInboxTitle
                )
            }
            .navigationDestination(for: MessageReminderNavigation.self) { route in
                ReminderMessageDestination(app: app, route: route)
            }
            .refreshable { await app.refreshMailboxes() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if isEditingMailboxes {
                        Button(String(localized: "Fertig")) { isEditingMailboxes = false }
                            .disabled(isChangingMailbox)
                    } else {
                        Menu {
                            #if targetEnvironment(macCatalyst)
                            // Mailbox editing lives in the settings window's own
                            // "Postfächer" tab on the Mac (#87) - there is no inline
                            // edit mode to jump into here any more.
                            #else
                            Button {
                                isEditingMailboxes.toggle()
                            } label: {
                                Label(String(localized: "Postfächer bearbeiten"), systemImage: "pencil")
                            }
                            .disabled(isChangingMailbox)
                            #endif
                            Button {
                                Task { await app.refreshMailboxes() }
                            } label: {
                                Label(String(localized: "Postfächer aktualisieren"), systemImage: "arrow.clockwise")
                            }
                            settingsMenuEntry
                        } label: {
                            Image(systemName: "ellipsis")
                        }
                        .menuIndicator(.hidden)
                        .accessibilityLabel(String(localized: "Weitere Optionen"))
                    }
                }
                if workspace == nil {
                    ToolbarSpacer(.flexible, placement: composePlacement)
                    ToolbarItem(placement: composePlacement) {
                        Button {
                            showCompose = true
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("Neue E-Mail")
                        .keyboardShortcut("n", modifiers: .command)
                        .disabled(app.accounts.isEmpty)
                    }
                }
            }
            .desktopMailNavigation(visible: workspace == nil)
            .task {
                await app.refreshMailboxes()
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-autoEditMailboxes") {
                    // Inline editing only exists on iPhone/iPad any more - on the Mac
                    // it moved into the settings window's own "Postfächer" tab (#87),
                    // so this opens that window instead of a mode the Mac UI no
                    // longer has a way to reach.
                    #if targetEnvironment(macCatalyst)
                    openWindow(id: "settings")
                    #else
                    isEditingMailboxes = true
                    #endif
                }
                if ProcessInfo.processInfo.arguments.contains("-autoOpenInbox"),
                   let first = app.accounts.first,
                   let inbox = app.mailbox(role: "inbox", accountId: first.id),
                   app.navPath.isEmpty {
                    openMailbox(MailboxRef(accountId: first.id, mailbox: inbox))
                }
                if ProcessInfo.processInfo.arguments.contains("-autoOpenUnifiedInbox"),
                   app.showsUnifiedInbox,
                   app.navPath.isEmpty {
                    openUnifiedInbox()
                }
                if ProcessInfo.processInfo.arguments.contains("-autoCompose") {
                    showCompose = true
                }
                if ProcessInfo.processInfo.arguments.contains("-autoSettings") {
                    #if targetEnvironment(macCatalyst)
                    openWindow(id: "settings")
                    #else
                    if workspace == nil {
                        app.navPath.append("settings")
                    } else {
                        showSettingsSheet = true
                    }
                    #endif
                }
                if ProcessInfo.processInfo.arguments.contains("-autoManageAccounts") {
                    app.navPath.append("manage-accounts")
                }
                if ProcessInfo.processInfo.arguments.contains("-autoStorageSettings") {
                    app.navPath.append("storage-settings")
                }
                // Folding can't be triggered by tapping on a simulator, so this stands in
                // for it: collapses every mailbox that has children, in every account.
                if ProcessInfo.processInfo.arguments.contains("-autoCollapseMailboxes") {
                    for session in app.accounts {
                        for row in AppState.mailboxTree(session.mailboxes) where row.hasChildren {
                            app.setMailboxCollapsed(true, mailboxId: row.mailbox.id, accountId: session.id)
                        }
                    }
                }
                // Stands in for the gesture itself, which can't be triggered on a
                // simulator from the command line - posts the same notification a
                // real shake does, so everything downstream of it is the real path.
                if ProcessInfo.processInfo.arguments.contains("-autoShake") {
                    // Detached on purpose: this task is cancelled as soon as a
                    // preceding auto-argument navigates away, and a cancelled
                    // `Task.sleep` returns instantly - the wait below would then spin
                    // through in no time and shake before there was anything to undo.
                    Task.detached {
                        // Waits for a preceding auto-argument to produce something to
                        // undo (opening a mail marks it read, for instance) rather than
                        // racing it on a fixed delay, but shakes anyway once the budget
                        // is up, so "nothing to undo" stays reachable on its own.
                        for _ in 0..<60 {
                            if await MainActor.run(body: { app.undoableAction != nil }) { break }
                            try? await Task.sleep(for: .milliseconds(500))
                        }
                        await MainActor.run {
                            NotificationCenter.default.post(name: .deviceDidShake, object: nil)
                        }
                    }
                }
                #endif
            }
            .navigationDestination(for: String.self) { token in
                if token == "settings" {
                    SettingsView()
                } else if token == "manage-accounts" {
                    ManageAccountsView()
                } else if token == "storage-settings" {
                    StorageSettingsView()
                }
            }
            .alert(String(localized: "Erinnerung"), isPresented: Binding(
                get: { app.reminderNavigationError != nil },
                set: { if !$0 { app.reminderNavigationError = nil } }
            )) {
                Button(String(localized: "OK")) {}
            } message: {
                Text(app.reminderNavigationError ?? "")
            }
        }
        .sheet(isPresented: Binding(
            get: { mailboxToEdit != nil },
            set: { if !$0 { mailboxToEdit = nil } }
        )) {
            if let mailboxToEdit {
                NewMailboxSheet(accountId: mailboxToEdit.accountId, mailbox: mailboxToEdit.mailbox)
                    .environmentObject(app)
            }
        }
        .alert(String(localized: "Postfach"), isPresented: Binding(
            get: { mailboxError != nil },
            set: { if !$0 { mailboxError = nil } }
        )) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(mailboxError ?? "")
        }
        // Mac-only right-click delete (#87) - same confirmation copy as
        // `NewMailboxSheet`'s own delete button, so the two paths to the same
        // destructive action read identically.
        .confirmationDialog(String(localized: "Postfach löschen?"), isPresented: Binding(
            get: { mailboxPendingDeletion != nil },
            set: { if !$0 { mailboxPendingDeletion = nil } }
        ), titleVisibility: .visible) {
            Button(String(localized: "Postfach und enthaltene E-Mails löschen"), role: .destructive) {
                guard let ref = mailboxPendingDeletion else { return }
                isChangingMailbox = true
                Task {
                    defer { isChangingMailbox = false }
                    do {
                        try await app.deleteMailbox(accountId: ref.accountId, mailboxId: ref.mailbox.id)
                    } catch {
                        mailboxError = error.localizedDescription
                    }
                }
            }
            Button(String(localized: "Abbrechen"), role: .cancel) {}
        } message: {
            Text(String(localized: "„\(mailboxPendingDeletion?.mailbox.name ?? "")“ wird auf dem Server gelöscht. Enthaltene E-Mails werden dauerhaft gelöscht, wenn sie in keinem weiteren Postfach liegen. Dies kann nicht rückgängig gemacht werden."))
        }
        // iPad only (see `showSettingsSheet`'s doc comment) - the Mac opens its own
        // settings window instead, and iPhone still pushes `SettingsView` (#87).
        .sheet(isPresented: $showSettingsSheet) {
            NavigationStack {
                SettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(String(localized: "Fertig")) { showSettingsSheet = false }
                        }
                    }
            }
            .environmentObject(app)
        }
        .sheet(isPresented: $showCompose) {
            if let accountId = app.accounts.first?.id {
                ComposeView(mode: .new(), accountId: accountId)
                    .environmentObject(app)
            }
        }
        .sheet(isPresented: Binding(
            get: { newMailboxAccountId != nil },
            set: { if !$0 { newMailboxAccountId = nil } }
        )) {
            if let newMailboxAccountId {
                NewMailboxSheet(accountId: newMailboxAccountId)
                    .environmentObject(app)
            }
        }
        // Both of these sit on the root rather than in MessageListView: the list and
        // the detail view are on the navigation stack at the same time, so a receiver
        // in either would fire twice for one shake (#70).
        .onReceive(NotificationCenter.default.publisher(for: .deviceDidShake)) { _ in
            // A shake with nothing to take back does nothing at all - the same as
            // everywhere else on iOS, and better than a dialog that only says no.
            guard app.undoableAction != nil else { return }
            showUndoDialog = true
        }
        // An alert, not a confirmationDialog: iOS' own shake-to-undo is an alert, and
        // the dialog dropped the cancel button here, leaving tapping outside as the
        // only way out of a question that deserves a visible "no".
        .alert(app.undoableAction?.title ?? "", isPresented: $showUndoDialog) {
            Button(String(localized: "Abbrechen"), role: .cancel) {}
            Button(String(localized: "Widerrufen")) {
                Task { await app.performUndo() }
            }
        } message: {
            Text(String(localized: "Diese Aktion rückgängig machen?"))
        }
        .alert(String(localized: "Widerrufen fehlgeschlagen"), isPresented: Binding(
            get: { app.undoError != nil },
            set: { if !$0 { app.undoError = nil } }
        )) {
            Button(String(localized: "OK")) {}
        } message: {
            Text(app.undoError ?? "")
        }
    }
}

private struct ReminderMessageDestination: View {
    @StateObject private var model: MessageListModel
    private let emailId: String

    init(app: AppState, route: MessageReminderNavigation) {
        _model = StateObject(wrappedValue: MessageListModel(
            app: app,
            accountId: route.accountId,
            mailbox: route.mailbox
        ))
        emailId = route.emailId
    }

    var body: some View {
        // `model` is a standalone instance no message list displays, so an address
        // search run on it would compute results nobody sees (#9).
        MessageDetailView(model: model, emailId: emailId, supportsAddressSearch: false)
            .task { await model.initialLoad() }
    }
}

private struct MailboxListStyle: ViewModifier {
    let isSidebar: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if isSidebar { content.listStyle(.sidebar) }
        else { content.listStyle(.insetGrouped) }
    }
}
