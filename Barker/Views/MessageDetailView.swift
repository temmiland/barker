import SwiftUI
import QuickLook

struct MessageDetailView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.mailWorkspace) private var workspace
    #if targetEnvironment(macCatalyst)
    @Environment(\.macMailCommands) private var macCommands
    #endif
    @ObservedObject var model: MessageListModel

    @Environment(\.dismiss) private var dismiss
    @State private var currentKey: MailKey
    @State private var detail: Email?
    /// The account-scoped identity of `detail`. The wire model only carries the JMAP
    /// id, which may have the same value in another account.
    @State private var detailKey: MailKey?
    /// The body with its embedded images, and the mail it belongs to (see `resolvedHTML`).
    @State private var resolvedBody: (key: MailKey, resolution: CIDImageResolver.Resolution)?
    @State private var webHeight: CGFloat = 60
    @State private var htmlIsExpanded = false
    @State private var htmlCanExpand = false
    /// The mail the user loaded remote images for. Holds the mail's key instead of a flag,
    /// so moving on to a neighbor blocks again at once: a flag reset in `loadDetail()`
    /// would still apply to the next mail for a runloop turn (see `email`).
    @State private var remoteContentKey: MailKey?
    @State private var composeMode: ComposeMode?
    @State private var showMoveSheet = false
    @State private var showMessageActions = false
    @State private var showReminderSheet = false
    @State private var pendingMessageAction: MessageActionSheet.Action?
    @State private var reminderDate: Date?
    @State private var quickLookURL: URL?
    @State private var loadError: String?
    @State private var smimeStatus: SMIMEStatus?
    @State private var showSMIMEDetail = false
    @State private var showExportSheet = false
    @State private var exportError: String?
    @State private var printError: String?
    @State private var pendingExportURL: URL?
    @State private var pendingExportError: String?
    /// Why an attachment or the original of a reply could not be loaded. Not `loadError`,
    /// which only shows where the body would be.
    @State private var actionError: String?
    /// The open mail left the list while Compose covered it - see `onChange` of the list.
    @State private var leftListWhileComposing = false
    @State private var rawSources = RawSourceCache()
    /// Neighbors as of opening this mail, taken before `loadDetail()` marks it read.
    /// The fallback for when the mail is no longer in `model.displayed` and there is
    /// nothing left to take neighbors from - see `messageNeighbors`.
    @State private var neighborsAtOpen = MessageNeighbors()
    /// Edge the next mail slides in from, set right before `currentKey` changes - a
    /// plain reload was too quiet a signal that the mail underneath actually changed,
    /// easy to miss between two similarly-worded mails (#15 follow-up). `.top` mirrors
    /// scrolling up toward a newer mail, `.bottom` scrolling down toward an older one.
    /// The outgoing mail always drops away downward regardless (`messageTransition`) -
    /// having it exit upward when moving to an older mail read as the wrong mail
    /// leaving.
    @State private var incomingEdge: Edge = .bottom
    @AppStorage(MailPreferences.colorModeKey, store: MailPreferences.store) private var htmlColorMode: HTMLColorMode = .automatic
    /// Sender addresses (lowercased), newline-joined - `@AppStorage` has no native `Set<String>`
    /// support, and addresses never contain newlines so this is a safe, simple delimiter.
    /// Only consulted when `htmlColorMode == .invertedWithExceptions`.
    @AppStorage(MailPreferences.exceptionSendersKey, store: MailPreferences.store) private var exceptionSendersRaw = ""
    /// Checked here too, not just inside `SenderAvatar` itself, so hiding it
    /// actually closes up `senderHeader`'s `HStack` spacing instead of leaving it
    /// reserved around a zero-size view (#87 follow-up).
    @AppStorage(MailPreferences.hideAvatarsKey, store: MailPreferences.store) private var hideAvatars = false

    /// False when `model` isn't the one backing a currently visible message list - the
    /// reminder-notification deep link (`ReminderMessageDestination`) constructs its own
    /// standalone model that no list displays, so an address search run on it would
    /// compute results nobody sees, and `dismiss()` pops to the mailbox list rather than
    /// to any search results screen.
    private let supportsAddressSearch: Bool

    init(model: MessageListModel, emailId: String, supportsAddressSearch: Bool = true) {
        self.model = model
        self.supportsAddressSearch = supportsAddressSearch
        _currentKey = State(initialValue: MailKey(
            accountId: model.sources.first?.accountId ?? "",
            emailId: emailId
        ))
    }

    init(model: MessageListModel, key: MailKey, supportsAddressSearch: Bool = true) {
        self.model = model
        self.supportsAddressSearch = supportsAddressSearch
        _currentKey = State(initialValue: key)
    }

    /// The `detail.id` check matters while moving on to a neighbor (#15) and between
    /// the chevrons (#14): `currentKey` changes immediately, but `detail` keeps the
    /// previous mail until `.task(id: currentKey)` restarts and `loadDetail()` clears
    /// it a runloop turn later. Without the check, a tap landing in that window would
    /// act on the mail that just left the screen - deleting the one already in the
    /// trash while skipping the one on display.
    private var email: Email? {
        if let detail, detailKey == currentKey { return detail }
        return currentItem?.email
    }

    /// Bound to the mail for the same reason as `email`: right after moving on, the
    /// previous mail's body is still there.
    private var currentResolution: CIDImageResolver.Resolution? {
        guard let resolvedBody, resolvedBody.key == currentKey else { return nil }
        return resolvedBody.resolution
    }

    private var resolvedHTML: String? { currentResolution?.html }

    private var omittedImages: [EmailBodyPart] { currentResolution?.omittedImages ?? [] }

    /// The account is part of the identity because a combined inbox can contain the
    /// same JMAP mail id from several accounts.
    private var currentItem: MailItem? {
        if let detail, detailKey == currentKey {
            return MailItem(accountId: currentKey.accountId, email: detail)
        }
        return model.displayed.first { $0.id == currentKey }
    }

    private var currentIndex: Int? {
        model.displayed.firstIndex { $0.id == currentKey }
    }

    private var currentAccountId: String { currentKey.accountId }

    /// The mailbox the mail really is in. Usually the list's own, but a search across all
    /// mailboxes also opens mail from elsewhere.
    private var currentMailbox: Mailbox? {
        let listed = model.mailbox(forAccount: currentAccountId)
        let ids = Set((email?.mailboxIds ?? [:]).filter(\.value).keys)
        if let listed, ids.contains(listed.id) { return listed }
        return app.mailboxes(accountId: currentAccountId).first { ids.contains($0.id) } ?? listed
    }

    private var canShowNewerMessage: Bool {
        guard let currentIndex else { return false }
        return currentIndex > model.displayed.startIndex
    }

    private var canShowOlderMessage: Bool {
        guard let currentIndex else { return false }
        return model.displayed.indices.contains(currentIndex + 1)
            || (currentIndex == model.displayed.index(before: model.displayed.endIndex)
                && model.canLoadMore
                && !model.isLoadingMore)
    }

    private var allowsRemoteContent: Bool { remoteContentKey == currentKey }

    private var exceptionSenders: Set<String> {
        Set(MailPreferences.senderExceptions(exceptionSendersRaw))
    }

    private var senderEmailAddress: String? {
        email?.from?.first?.email?.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private var usesDesktopReader: Bool {
        #if targetEnvironment(macCatalyst)
        workspace != nil
        #else
        false
        #endif
    }

    private var senderFont: Font {
        usesDesktopReader ? .system(size: 13, weight: .semibold) : .title3.weight(.semibold)
    }

    /// Resolves the `.invertedWithExceptions` meta-mode down to a concrete mode for this
    /// specific mail (`HTMLMessageView` only needs to know one of the three real strategies) -
    /// the other modes pass through unchanged.
    private var effectiveColorMode: HTMLColorMode {
        guard htmlColorMode == .invertedWithExceptions else { return htmlColorMode }
        if let senderEmailAddress, exceptionSenders.contains(senderEmailAddress) {
            return .original
        }
        return .inverted
    }

    private func toggleSenderException() {
        guard let senderEmailAddress else { return }
        var senders = exceptionSenders
        if senders.contains(senderEmailAddress) {
            senders.remove(senderEmailAddress)
        } else {
            senders.insert(senderEmailAddress)
        }
        exceptionSendersRaw = senders.sorted().joined(separator: "\n")
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    if !usesDesktopReader { threadHeader }

                    Group {
                        if let email {
                            messageLayout(email)
                                .frame(
                                    minHeight: max(geometry.size.height - (usesDesktopReader ? 0 : 60), 0),
                                    alignment: .top
                                )
                                .padding(.bottom, 12)
                        } else if let loadError {
                            ContentUnavailableView(
                                String(localized: "Laden fehlgeschlagen"),
                                systemImage: "wifi.exclamationmark",
                                description: Text(loadError)
                            )
                            .frame(maxWidth: .infinity)
                            .padding(.top, 80)
                        } else {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.top, 120)
                        }
                    }
                    .id(currentKey)
                    .transition(messageTransition)
                }
            }
        }
        .background(Color(usesDesktopReader ? .systemBackground : .secondarySystemBackground))
        .navigationBarTitleDisplayMode(.inline)
        // This bar carries no title - just the trailing action cluster - so without an
        // explicit background the system only paints chrome directly behind those
        // buttons and leaves the rest of the bar transparent, letting the scrolled
        // message content show through underneath instead of a proper full-width bar
        // to match the other columns (#87).
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            if !usesDesktopReader { messageToolbar }
        }
        .desktopMailNavigation(visible: !usesDesktopReader)
        #if targetEnvironment(macCatalyst)
        .onChange(of: macCommands?.request) { _, request in
            // The toolbar stays clickable while Compose is open. Deleting the mail or
            // starting another reply would close that window and drop its text.
            guard usesDesktopReader, composeMode == nil, let request else { return }
            switch request.command {
            case .delete:
                guard let item = currentItem, !isAdvancing else { return }
                advanceAfterRemoving(item) { await model.delete($0) }
            case .move:
                if currentItem != nil, !isAdvancing { showMoveSheet = true }
            case .reply, .replyAll:
                composeFromOriginal { .reply($0, all: request.command == .replyAll) }
            case .forward:
                composeFromOriginal { .forward($0) }
            default:
                break
            }
        }
        #endif
        .sheet(isPresented: $showMessageActions, onDismiss: performPendingMessageAction) {
            Group {
                if let email {
                    MessageActionSheet(
                        email: email,
                        reminderDate: reminderDate,
                        showsMoveToJunk: currentMailbox?.role != "junk"
                            && app.mailbox(role: "junk", accountId: currentAccountId) != nil,
                        showsArchive: currentMailbox?.role != "archive"
                            && app.mailbox(role: "archive", accountId: currentAccountId) != nil
                    ) { action in
                        pendingMessageAction = action
                        showMessageActions = false
                    }
                } else {
                    ProgressView()
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.hidden)
            .presentationBackground(Color(.systemGroupedBackground))
        }
        .sheet(isPresented: $showReminderSheet) {
            if let email {
                MessageReminderSheet(email: email, accountId: currentAccountId) { date in
                    reminderDate = date
                }
                .presentationDetents([.medium, .large])
            }
        }
        .sheet(item: $composeMode) { mode in
            ComposeView(mode: mode, accountId: currentAccountId)
                .environmentObject(app)
        }
        .sheet(isPresented: $showMoveSheet) {
            MoveMailboxSheet(
                excludedMailboxIds: [currentAccountId: Set([currentMailbox?.id].compactMap { $0 })]
            ) { target in
                guard let item = currentItem else { return }
                advanceAfterRemoving(item) { await model.move($0, to: target) }
            }
            .environmentObject(app)
        }
        .sheet(isPresented: $showExportSheet, onDismiss: {
            // Presenting QuickLook only after this sheet has fully dismissed (rather than
            // while it's still on screen) avoids a presentation-timing conflict between the
            // two - see self-review on #33.
            if let pendingExportURL {
                quickLookURL = pendingExportURL
                self.pendingExportURL = nil
            }
            // The same goes for the alert.
            exportError = pendingExportError
            pendingExportError = nil
        }) {
            ExportDisplayProblemSheet { reason in
                await exportDisplayProblem(reason: reason)
            }
        }
        .alert(String(localized: "Export fehlgeschlagen"), isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button(String(localized: "OK")) {}
        } message: {
            Text(exportError ?? "")
        }
        .alert(String(localized: "Drucken nicht verfügbar"), isPresented: Binding(get: { printError != nil }, set: { if !$0 { printError = nil } })) {
            Button(String(localized: "OK")) {}
        } message: {
            Text(printError ?? "")
        }
        .alert(String(localized: "Fehler"), isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button(String(localized: "OK")) {}
        } message: {
            Text(actionError ?? "")
        }
        .quickLookPreview($quickLookURL)
        .task(id: currentKey) {
            // Before `loadDetail()`, which under an active "Ungelesen" filter marks
            // this mail read and would otherwise have it fall out of `displayed`
            // before the pin even takes effect (#62). Added to the set, not
            // overwriting it - stepping on to the next mail with the chevrons must
            // not unpin the ones already visited in this same browsing session.
            model.pinnedIds.insert(currentKey)
            await loadDetail()
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-autoReply"), let email {
                composeMode = .reply(email, all: false)
            }
            if ProcessInfo.processInfo.arguments.contains("-autoMessageActions"), email != nil {
                showMessageActions = true
            }
            if ProcessInfo.processInfo.arguments.contains("-autoScheduleReminder"), let email {
                let reminder = try? await MessageReminderStore.shared.schedule(
                    email: email,
                    accountId: currentAccountId,
                    at: Date().addingTimeInterval(60 * 60)
                )
                reminderDate = reminder?.scheduledAt
            }
            if ProcessInfo.processInfo.arguments.contains("-autoReminder"), email != nil {
                showReminderSheet = true
            }
            if ProcessInfo.processInfo.arguments.contains("-autoPrint"), let email {
                _ = MessagePrinter.present(
                    email: email, resolvedHTML: resolvedHTML, allowsRemoteContent: allowsRemoteContent
                )
            }
            #endif
        }
        .onChange(of: model.displayed.map(\.id)) { oldKeys, newKeys in
            // A move/delete from the list, or a new search/filter, can remove the
            // open row while the reading pane stays on screen. Detail actions
            // perform their own neighbor navigation after the write finishes.
            guard workspace?.model === model, !isAdvancing,
                  oldKeys.contains(currentKey), !newKeys.contains(currentKey) else { return }
            // Closing takes this view down and Compose with it, along with everything
            // typed so far. That has to wait until the user is done there.
            guard composeMode == nil else {
                leftListWhileComposing = true
                return
            }
            closeMessage()
        }
        .onChange(of: composeMode == nil) { _, isClosed in
            guard isClosed, leftListWhileComposing else { return }
            leftListWhileComposing = false
            if currentIndex == nil { closeMessage() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mailStoreDidChange)) { notification in
            guard let change = notification.userInfo?["change"] as? MailStoreChange,
                  change.accountId == currentAccountId else { return }
            Task { await refreshFlags() }
        }
        .onChange(of: workspace?.selectedMessage) { _, key in
            guard let key, key != currentKey, workspace?.model === model else { return }
            incomingEdge = .bottom
            currentKey = key
        }
        .onDisappear {
            // Back to the list - the filter is meant to apply again from here, only
            // reading shouldn't have dropped any mail out from under the user while
            // this view was still open.
            model.pinnedIds.removeAll()
        }
    }

    private var messageActionPlacement: ToolbarItemPlacement {
        workspace == nil ? .bottomBar : .topBarTrailing
    }

    private func closeMessage() {
        if let workspace {
            if workspace.model === model { workspace.closeMessage() }
        } else { dismiss() }
    }

    @ToolbarContentBuilder
    private var messageToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            ControlGroup {
                Button {
                    showNewerMessage()
                } label: {
                    Image(systemName: "chevron.up")
                }
                .disabled(!canShowNewerMessage)
                .accessibilityLabel(String(localized: "Neuere E-Mail"))
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button {
                    showOlderMessage()
                } label: {
                    Image(systemName: "chevron.down")
                }
                .disabled(!canShowOlderMessage)
                .accessibilityLabel(String(localized: "Ältere E-Mail"))
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            }
            .contextMenu {
                messageOptions
            }
            .accessibilityHint(String(localized: "Für Nachrichtenaktionen gedrückt halten"))
        }
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                messageOptions
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel(String(localized: "Weitere Nachrichtenaktionen"))
        }
        ToolbarItem(placement: messageActionPlacement) {
            Button {
                guard let item = currentItem else { return }
                advanceAfterRemoving(item) { await model.delete($0) }
            } label: {
                Image(systemName: "trash")
            }
            .disabled(currentItem == nil || isAdvancing)
            .accessibilityLabel("Löschen")
        }
        ToolbarItem(placement: messageActionPlacement) {
            Button {
                showMoveSheet = true
            } label: {
                Image(systemName: "folder")
            }
            .disabled(currentItem == nil || isAdvancing)
            .accessibilityLabel("Bewegen")
        }
        ToolbarItem(placement: messageActionPlacement) {
            Button {
                showMessageActions = true
            } label: {
                Image(systemName: "arrowshape.turn.up.left")
            }
            .disabled(email == nil)
            .accessibilityLabel("Antworten")
        }
        ToolbarSpacer(.flexible, placement: messageActionPlacement)
        ToolbarItem(placement: messageActionPlacement) {
            Button {
                composeMode = .new()
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .accessibilityLabel("Neue E-Mail")
            .keyboardShortcut("n", modifiers: .command)
        }
    }

    // MARK: - Subviews

    private func performPendingMessageAction() {
        guard let action = pendingMessageAction else { return }
        pendingMessageAction = nil
        guard let item = currentItem else { return }
        let email = item.email

        switch action {
        case .reply:
            composeFromOriginal { .reply($0, all: false) }
        case .replyAll:
            composeFromOriginal { .reply($0, all: true) }
        case .forward:
            composeFromOriginal { .forward($0) }
        case .delete:
            advanceAfterRemoving(item) { await model.delete($0) }
        case .toggleFlag:
            Task { await model.toggleFlag(item) }
        case .toggleSeen:
            Task { await model.setSeen(item, seen: email.isUnread) }
        case .reminder:
            showReminderSheet = true
        case .move:
            showMoveSheet = true
        case .moveToJunk:
            guard let mailbox = app.mailbox(role: "junk", accountId: currentAccountId) else { return }
            let target = MailboxRef(accountId: currentAccountId, mailbox: mailbox)
            advanceAfterRemoving(item) { await model.move($0, to: target) }
        case .archive:
            guard let mailbox = app.mailbox(role: "archive", accountId: currentAccountId) else { return }
            let target = MailboxRef(accountId: currentAccountId, mailbox: mailbox)
            advanceAfterRemoving(item) { await model.move($0, to: target) }
        case .print:
            let presented = MessagePrinter.present(
                email: email, resolvedHTML: resolvedHTML, allowsRemoteContent: allowsRemoteContent
            )
            if !presented {
                printError = String(localized: "Auf diesem Gerät kann derzeit kein Druckdialog geöffnet werden.")
            }
        }
    }

    private var threadHeader: some View {
        HStack {
            Text(String(localized: "1 E-Mail"))
                .font(.headline)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private func messageLayout(_ email: Email) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if usesDesktopReader {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(email.subjectDisplay)
                        .font(.system(size: 19, weight: .semibold))
                        .textSelection(.enabled)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    desktopReaderMenu
                }
                .padding(.horizontal, 22)
                .padding(.top, 18)
            }
            senderHeader(email)
                .padding(.horizontal, 20)
                .padding(.top, usesDesktopReader ? 12 : 18)
                .padding(.bottom, usesDesktopReader ? 12 : 16)

            Divider()
                .padding(.horizontal, 20)

            messageBody(email)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: usesDesktopReader ? 0 : 20, style: .continuous))
    }

    private var desktopReaderMenu: some View {
        Menu {
            messageOptions
            Divider()
            Button { showNewerMessage() } label: {
                Label(String(localized: "Neuere E-Mail"), systemImage: "chevron.up")
            }
            .disabled(!canShowNewerMessage)
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button { showOlderMessage() } label: {
                Label(String(localized: "Ältere E-Mail"), systemImage: "chevron.down")
            }
            .disabled(!canShowOlderMessage)
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Divider()
            Button(String(localized: "Weitere Nachrichtenaktionen")) { showMessageActions = true }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .accessibilityLabel(String(localized: "Weitere Nachrichtenaktionen"))
    }

    private func messageBody(_ email: Email) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !usesDesktopReader {
                Text(email.subjectDisplay)
                    .font(.title2.weight(.bold))
                    .textSelection(.enabled)
                    .padding(.horizontal, 20)
                    .padding(.top, 18)
            }

            // Embedded images too large for the body stay reachable as attachments.
            let attachments = email.visibleAttachments + omittedImages
            if !attachments.isEmpty {
                attachmentList(attachments)
                    .padding(.horizontal, 20)
                Divider()
                    .padding(.horizontal, 20)
            }

            bodyContent(email)
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 28)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var messageOptions: some View {
        Button {
            guard let item = currentItem else { return }
            Task { await model.setSeen(item, seen: item.email.isUnread) }
        } label: {
            if email?.isUnread == true {
                Label(String(localized: "Als gelesen markieren"), systemImage: "envelope.open")
            } else {
                Label(String(localized: "Als ungelesen markieren"), systemImage: "envelope.badge")
            }
        }
        Button {
            guard let item = currentItem else { return }
            Task { await model.toggleFlag(item) }
        } label: {
            if email?.isFlagged == true {
                Label(String(localized: "Markierung entfernen"), systemImage: "flag.slash")
            } else {
                Label(String(localized: "Markieren"), systemImage: "flag")
            }
        }
        Button {
            showExportSheet = true
        } label: {
            Label(String(localized: "Darstellungsproblem exportieren"), systemImage: "exclamationmark.bubble")
        }
        Picker(selection: $htmlColorMode) {
            ForEach(HTMLColorMode.allCases) { mode in
                Text(mode.label).tag(mode)
            }
        } label: {
            Label(String(localized: "Farben im Dark Mode"), systemImage: "paintpalette")
        }
        if htmlColorMode == .invertedWithExceptions, senderEmailAddress != nil {
            Button {
                toggleSenderException()
            } label: {
                if exceptionSenders.contains(senderEmailAddress ?? "") {
                    Label(String(localized: "Absender aus Ausnahmeliste entfernen"), systemImage: "checkmark.circle")
                } else {
                    Label(String(localized: "Absender nie invertieren"), systemImage: "circle")
                }
            }
        }
    }

    private func senderHeader(_ email: Email) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if !hideAvatars {
                SenderAvatar(email: email, size: usesDesktopReader ? 32 : 44)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let sender = email.from?.first {
                        AddressChip(
                            address: sender,
                            font: senderFont,
                            color: .primary,
                            onSearch: addressSearchHandler,
                            onCompose: { compose(to: $0) }
                        )
                    } else {
                        Text(email.fromDisplay)
                            .font(senderFont)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text(MailDates.listLabel(email.receivedAt))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                recipientLine(label: String(localized: "An"), addresses: email.to)
                if let cc = email.cc, !cc.isEmpty {
                    recipientLine(label: String(localized: "Kopie"), addresses: cc)
                }

                // Visible next to the mail itself, not just as a label inside the "..."
                // action sheet - otherwise a set reminder has no indicator of its own
                // and no way back to it short of reopening that sheet and rereading
                // "Erinnerung bearbeiten" vs. "Erinnerung erstellen" to tell whether one
                // is even set.
                if let reminderDate {
                    Button {
                        showReminderSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "bell.fill")
                                .foregroundStyle(.orange)
                            Text(String(localized: "Erinnerung: \(MailDates.detailLabel(reminderDate))"))
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.plain)
                }

                if let smimeStatus {
                    Button {
                        showSMIMEDetail = true
                    } label: {
                        HStack(spacing: 4) {
                            if case .verifying = smimeStatus {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: smimeStatus.symbolName)
                                    .foregroundStyle(smimeStatus.tintColor)
                            }
                            Text(smimeStatus.shortLabel)
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .alert(String(localized: "S/MIME-Signatur"), isPresented: $showSMIMEDetail) {
                        Button(String(localized: "OK")) {}
                    } message: {
                        Text(smimeStatus.detailText)
                    }
                }
            }
        }
    }

    private func recipientLine(label: String, addresses: [EmailAddress]?) -> some View {
        let values = addresses ?? []
        return HStack(spacing: 4) {
            Text("\(label):")
                .fontWeight(.semibold)
                .foregroundStyle(.primary)
            if values.isEmpty {
                Text(String(localized: "Unbekannt"))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                // Individually long-pressable per address (#9) - a horizontal scroll
                // rather than the previous single-line truncation keeps every recipient
                // reachable instead of hiding the ones past the ellipsis.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(values.enumerated()), id: \.offset) { index, address in
                            AddressChip(
                                address: address,
                                font: .subheadline,
                                onSearch: addressSearchHandler,
                                onCompose: { compose(to: $0) }
                            )
                            if index < values.count - 1 {
                                Text(",")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .font(.subheadline)
    }

    private var addressSearchHandler: ((String) -> Void)? {
        supportsAddressSearch ? { search(for: $0) } : nil
    }

    /// Pops back to the message list and runs a full-text search for `address` - "text"
    /// rather than a from-only field, since this same action serves sender *and*
    /// recipient chips, and the local FTS index doesn't cover recipients at all
    /// (`MailStore.search`), so only the server-side "text" search (which does) finds
    /// matches for a recipient address.
    private func search(for address: String) {
        model.searchText = address
        Task { await model.submitSearch() }
        closeMessage()
    }

    private func compose(to address: String) {
        composeMode = .new(to: address)
    }

    /// Opens Compose with the complete mail. Until the body has loaded, `email` is only the
    /// list's copy: it has no attachments, no Reply-To and no message id, and its preview
    /// would go out in place of the text.
    private func composeFromOriginal(_ mode: @escaping (Email) -> ComposeMode) {
        guard composeMode == nil else { return }
        let requestedKey = currentKey
        if let detail, detailKey == requestedKey {
            composeMode = mode(detail)
            return
        }
        Task {
            do {
                let original = try await SyncEngine.shared.body(
                    client: app.client(accountId: requestedKey.accountId),
                    accountId: requestedKey.accountId, emailId: requestedKey.emailId
                )
                guard requestedKey == currentKey, composeMode == nil else { return }
                composeMode = mode(original)
            } catch {
                guard requestedKey == currentKey else { return }
                actionError = app.isOnline
                    ? error.localizedDescription
                    : String(localized: "Diese E‑Mail wurde noch nicht für die Offline-Nutzung geladen.")
            }
        }
    }

    /// Takes over flags and mailbox from the cache. `detail` is loaded once per mail, so
    /// without this "Markieren" stays "Markieren" after flagging and can't be taken back.
    private func refreshFlags() async {
        let requestedKey = currentKey
        guard let envelope = try? await MailStore.shared.envelope(
            account: requestedKey.accountId, id: requestedKey.emailId
        ), requestedKey == currentKey, detailKey == requestedKey else { return }
        detail?.keywords = envelope.keywords
        detail?.mailboxIds = envelope.mailboxIds
    }

    private func attachmentList(_ attachments: [EmailBodyPart]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // By position: the same file attached twice has one blob id, which is what
            // `EmailBodyPart.id` goes by.
            ForEach(Array(attachments.enumerated()), id: \.offset) { _, part in
                Button {
                    openAttachment(part)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "doc.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(part.name ?? String(localized: "Anhang"))
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if let size = part.size {
                                Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Image(systemName: "arrow.down.circle")
                            .foregroundStyle(.tint)
                    }
                    .padding(10)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func bodyContent(_ email: Email) -> some View {
        if let html = resolvedHTML ?? email.bestHTML {
            VStack(alignment: .leading, spacing: 12) {
                // Checked on the original HTML, which is without the inlined image data.
                if !allowsRemoteContent, RemoteContentPolicy.hasRemoteContent(email.bestHTML ?? html) {
                    remoteContentNotice
                }
                if !omittedImages.isEmpty {
                    omittedImagesNotice
                }
                ZStack(alignment: .topTrailing) {
                    HTMLMessageView(
                        html: html, height: $webHeight, isExpanded: $htmlIsExpanded, canExpand: $htmlCanExpand,
                        colorMode: effectiveColorMode, allowsRemoteContent: allowsRemoteContent
                    )
                    .frame(height: webHeight)
                    if htmlCanExpand {
                        Button {
                            htmlIsExpanded.toggle()
                        } label: {
                            Image(systemName: htmlIsExpanded
                                ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(8)
                                .background(.thinMaterial, in: Circle())
                        }
                        .accessibilityLabel(htmlIsExpanded ? String(localized: "An Breite anpassen") : String(localized: "Originalgröße anzeigen"))
                        .padding(8)
                    }
                }
            }
        } else if let text = email.bestText {
            QuoteFormattedText(text)
        } else if detail == nil, let loadError {
            ContentUnavailableView(
                String(localized: "Laden fehlgeschlagen"),
                systemImage: "wifi.exclamationmark",
                description: Text(loadError)
            )
            .frame(maxWidth: .infinity)
        } else if detail == nil {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 24)
        } else {
            ContentUnavailableView(String(localized: "Kein Nachrichteninhalt"), systemImage: "doc.plaintext")
                .frame(maxWidth: .infinity)
        }
    }

    private var remoteContentNotice: some View {
        HStack(spacing: 8) {
            Label(String(localized: "Externe Bilder blockiert"), systemImage: "eye.slash")
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button(String(localized: "Bilder laden")) { remoteContentKey = currentKey }
                .buttonStyle(.borderless)
                .accessibilityHint(String(localized: "Der Absender kann dadurch erfahren, dass du die E-Mail geöffnet hast."))
        }
        .font(.subheadline)
        .padding(10)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 10))
    }

    private var omittedImagesNotice: some View {
        Label(
            String(localized: "Einige eingebettete Bilder sind zu groß für die Anzeige. Du findest sie bei den Anhängen."),
            systemImage: "photo"
        )
        .foregroundStyle(.secondary)
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 10))
    }

    // MARK: - Actions

    private func showNewerMessage() {
        guard let currentIndex, currentIndex > model.displayed.startIndex else { return }
        navigate(to: model.displayed[model.displayed.index(before: currentIndex)].id, from: .top)
    }

    private func showOlderMessage() {
        Task {
            guard let currentIndex else { return }
            let currentEmail = model.displayed[currentIndex]
            if !model.displayed.indices.contains(currentIndex + 1) {
                await model.loadMoreIfNeeded(current: currentEmail)
            }

            guard let updatedIndex = model.displayed.firstIndex(where: { $0.id == currentKey }),
                  model.displayed.indices.contains(updatedIndex + 1) else { return }
            navigate(to: model.displayed[updatedIndex + 1].id, from: .bottom)
        }
    }

    /// Slides the next mail in from `edge` instead of swapping it in place - see
    /// `incomingEdge`.
    private func navigate(to key: MailKey, from edge: Edge) {
        incomingEdge = edge
        withAnimation(.easeInOut(duration: 0.28)) {
            currentKey = key
            if workspace?.model === model { workspace?.open(key) }
        }
    }

    private var messageTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: incomingEdge).combined(with: .opacity),
            removal: .move(edge: .bottom).combined(with: .opacity)
        )
    }

    /// The mails on either side of the one on screen, held as ids rather than
    /// indices or copies: deleting or moving runs through `MessageListModel.mutate`,
    /// which reloads the whole list from the store, and a mail arriving in the
    /// meantime shifts every index - afterwards only an id still points at the same
    /// message. Captured *before* the mutation, since that is the last moment the
    /// current mail is still in the list to have neighbors at all.
    private struct MessageNeighbors {
        var newer: MailKey?
        var older: MailKey?
    }

    /// Falls back to `neighborsAtOpen` when the mail on screen has left the list,
    /// which is the normal case under an active "Ungelesen" filter: `loadDetail()`
    /// marks the mail read, the filter drops it, and `currentIndex` is nil from then
    /// on - exactly the triage workflow this is for. The remembered neighbors stay
    /// correct there, since removing an entry that is already filtered out doesn't
    /// move the ones around it.
    private var messageNeighbors: MessageNeighbors {
        let list = model.displayed
        guard let currentIndex else { return neighborsAtOpen }
        return MessageNeighbors(
            newer: currentIndex > list.startIndex ? list[list.index(before: currentIndex)].id : nil,
            older: list.indices.contains(currentIndex + 1) ? list[currentIndex + 1].id : nil
        )
    }

    /// Stays on the thread after deleting or moving instead of dropping back to the
    /// list: shows the newer mail while one exists, otherwise the older one, and only
    /// leaves once the mailbox has run out (#15). This holds at either edge of the
    /// list too, not just in the middle - deleting the very first mail jumps to the
    /// older one right below it (there simply is no newer one to prefer), and
    /// deleting the very last loaded mail jumps to the newer one above it. Confirmed
    /// as the intended behavior, not a bug: only deleting the *one remaining* mail in
    /// the mailbox has no neighbor left in either direction and actually returns to
    /// the list. Both neighbors are re-checked against the reloaded list - the sync
    /// running inside the same mutation can have taken one of them away too (deleted
    /// in another session), in which case the other still works.
    ///
    /// No `loadMoreIfNeeded` fallback like `showOlderMessage`: the only way to have
    /// no newer mail is being at the top of the list, where the older neighbor is
    /// loaded by definition - the unloaded tail is never the sole candidate.
    /// Shared by all five actions that remove the open mail from the list (trash
    /// button, move sheet, and delete/moveToJunk/archive from the action sheet) -
    /// runs `action`, then advances to its neighbor once the mutation has landed.
    ///
    /// `isAdvancing` blocks starting a second one while one is already in flight:
    /// before #15 the view dismissed immediately, so a double-tap on trash was
    /// harmless (a second `dismiss()` no-ops); now that the view stays open, it
    /// would otherwise enqueue the mutation twice.
    ///
    /// The `currentKey` check after `await` guards the rarer case of the user
    /// manually navigating elsewhere (the chevrons) while the mutation was still in
    /// flight - that navigation should stand, so the now-stale neighbor-jump this
    /// call captured is simply skipped rather than yanking the screen back.
    @State private var isAdvancing = false

    private func advanceAfterRemoving(
        _ item: MailItem,
        _ action: @escaping (MailItem) async -> Void
    ) {
        guard !isAdvancing else { return }
        isAdvancing = true
        let requestedKey = currentKey
        let neighbors = messageNeighbors
        Task {
            await action(item)
            isAdvancing = false
            guard requestedKey == currentKey else { return }
            showNeighbor(neighbors)
        }
    }

    private func showNeighbor(_ neighbors: MessageNeighbors) {
        let remaining = model.displayed
        if let newer = neighbors.newer, remaining.contains(where: { $0.id == newer }) {
            navigate(to: newer, from: .top)
        } else if let older = neighbors.older, remaining.contains(where: { $0.id == older }) {
            navigate(to: older, from: .bottom)
        } else {
            closeMessage()
        }
    }

    private func loadDetail() async {
        let requestedKey = currentKey
        let requestedId = requestedKey.emailId
        let accountId = requestedKey.accountId
        detail = nil
        detailKey = nil
        loadError = nil
        smimeStatus = nil
        resolvedBody = nil
        rawSources.open(requestedKey)
        htmlIsExpanded = false
        htmlCanExpand = false
        leftListWhileComposing = false
        // A page never measures shorter than its view, so a short mail after a long one
        // would keep the long one's height as blank space.
        webHeight = 60
        let reminder = await MessageReminderStore.shared.reminder(accountId: accountId, emailId: requestedId)
        guard !Task.isCancelled, requestedKey == currentKey else { return }
        reminderDate = reminder?.scheduledAt
        // Before the `setSeen` below, which under an active "Ungelesen" filter takes
        // this mail straight back out of the list (#15).
        neighborsAtOpen = messageNeighbors
        let client = app.client(accountId: accountId)
        if let listCopy = model.displayed.first(where: { $0.id == requestedKey }),
           listCopy.email.isUnread {
            // On its own: this also waits for the server, and a mail that is in the cache
            // shouldn't stay blank until a slow connection has answered.
            Task { await model.setSeen(listCopy, seen: true) }
        }
        do {
            // If the body is in the cache, it comes from there - otherwise from the server, and
            // is stored in the cache in the process (see SyncEngine.body).
            let loadedDetail = try await SyncEngine.shared.body(
                client: client, accountId: accountId, emailId: requestedId
            )
            guard !Task.isCancelled, requestedKey == currentKey else { return }
            detail = loadedDetail
            detailKey = requestedKey
            // Marking it read may have come in between.
            await refreshFlags()
        } catch {
            guard !Task.isCancelled, requestedKey == currentKey else { return }
            loadError = app.isOnline
                ? error.localizedDescription
                : String(localized: "Diese E‑Mail wurde noch nicht für die Offline-Nutzung geladen.")
            return
        }
        if let detail, let html = detail.bestHTML, let client {
            let resolution = await CIDImageResolver.resolve(
                html: html, email: detail, client: client, limits: .app
            )
            guard !Task.isCancelled, requestedKey == currentKey else { return }
            resolvedBody = (requestedKey, resolution)
        }
        if let detail, let client {
            await verifySMIMEIfNeeded(client: client, email: detail, requestedKey: requestedKey)
        }
    }

    /// A network error while reloading the raw message must not hide the mail that
    /// was already loaded successfully behind the error view - hence a separate
    /// do/catch instead of reusing `loadError`.
    private func verifySMIMEIfNeeded(
        client: JMAPClient,
        email: Email,
        requestedKey: MailKey
    ) async {
        guard let blobId = email.blobId,
              email.attachments?.contains(where: \.isSMIMESignaturePart) == true else { return }
        smimeStatus = .verifying
        do {
            let raw = try await rawSource(of: requestedKey, client: client, blobId: blobId)
            let status = await SMIMEVerifier.verify(rawMessage: raw, sender: email.from?.first?.email)
            guard !Task.isCancelled, requestedKey == currentKey else { return }
            smimeStatus = status
        } catch {
            guard !Task.isCancelled, requestedKey == currentKey else { return }
            smimeStatus = .invalid(reason: String(localized: "Signaturprüfung fehlgeschlagen: \(error.localizedDescription)"))
        }
    }

    /// Both S/MIME verification and the display-problem export need the message's raw
    /// RFC 822 source - kept for the mail on screen (`RawSourceCache`) so opening a signed
    /// message and then exporting it (or vice versa) only downloads the blob once.
    private func rawSource(of key: MailKey, client: JMAPClient, blobId: String) async throws -> Data {
        try await rawSources.data(for: key, blobId: blobId) {
            try await client.downloadBlob(blobId: blobId, name: "message.eml", type: "message/rfc822")
        }
    }

    /// Packages the raw RFC 822 source (base64, so a non-UTF-8 encoding - a common cause of
    /// display problems in the first place - doesn't get silently mangled into replacement
    /// characters) plus the user's description into a single JSON file, then hands it to the
    /// existing QuickLook flow, whose share button is the actual export step (Files, AirDrop,
    /// Mail, ...).
    private func exportDisplayProblem(reason: String) async {
        let requestedKey = currentKey
        guard let email else { return }
        do {
            guard let blobId = email.blobId,
                  let client = app.client(accountId: requestedKey.accountId) else {
                throw JMAPError.invalid(String(localized: "Rohquelle der Nachricht ist nicht verfügbar."))
            }
            let raw = try await rawSource(of: requestedKey, client: client, blobId: blobId)
            let export = DisplayProblemExport(
                reason: reason,
                exportedAt: Date(),
                subject: email.subjectDisplay,
                from: email.fromDisplay,
                to: email.toLine,
                cc: (email.cc ?? []).map(\.displayName).joined(separator: ", "),
                receivedAt: email.receivedAt,
                messageId: email.messageId,
                rawSourceBase64: raw.base64EncodedString()
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(export)
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(String(localized: "Darstellungsprobleme"), isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent("barker-export-\(email.id).json")
            try data.write(to: target, options: .atomic)
            pendingExportURL = target
        } catch {
            pendingExportError = error.localizedDescription
        }
    }

    private func openAttachment(_ part: EmailBodyPart) {
        guard let blobId = part.blobId else { return }
        let name = part.name ?? String(localized: "Anhang")
        let type = part.type ?? "application/octet-stream"
        // Capture the source before starting the task. A quick navigation to the next
        // mail may switch accounts while the attachment is still being resolved.
        let requestedKey = currentKey
        let accountId = requestedKey.accountId
        Task {
            do {
                // blobIds are immutable server-side - an attachment loaded once
                // remains valid and is served from the cache on the next open.
                let url = try await SyncEngine.shared.blob(
                    client: app.client(accountId: accountId),
                    accountId: accountId, blobId: blobId, name: name, type: type
                )
                // Not over the next mail, where it would pass for that one's attachment.
                guard requestedKey == currentKey else { return }
                quickLookURL = url
            } catch {
                guard requestedKey == currentKey else { return }
                actionError = app.isOnline
                    ? error.localizedDescription
                    : String(localized: "Dieser Anhang wurde noch nicht geladen und ist offline nicht verfügbar.")
            }
        }
    }
}

// MARK: - Mailbox selection for moving

/// Mailbox picker for moving mail, with a section per account (#11: the target no
/// longer has to be the same account the mail is currently in - moving into a
/// different one becomes a copy-then-delete under the hood, see
/// `MessageListModel.moveItems`). Mirrors `MailboxListView`'s own per-account grouping
/// rather than inventing a different way to show "a mailbox belonging to an account".
struct MoveMailboxSheet: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    /// Mailboxes to leave out, per account - normally the mailbox(es) the mail(s)
    /// being moved are already sitting in, so "move to where it already is" isn't
    /// offered as a target.
    let excludedMailboxIds: [String: Set<String>]
    let onSelect: (MailboxRef) -> Void

    var body: some View {
        NavigationStack {
            List {
                ForEach(app.accounts) { session in
                    let mailboxes = app.mailboxes(accountId: session.id).filter {
                        !(excludedMailboxIds[session.id]?.contains($0.id) ?? false)
                    }
                    Section(session.email) {
                        ForEach(mailboxes) { mailbox in
                            Button {
                                dismiss()
                                onSelect(MailboxRef(accountId: session.id, mailbox: mailbox))
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: AppState.icon(for: mailbox))
                                        .foregroundStyle(.blue)
                                        .frame(width: 28)
                                    Text(AppState.displayName(for: mailbox))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(String(localized: "Bewegen nach"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "Abbrechen")) { dismiss() }
                }
            }
        }
    }
}

// MARK: - Display problem export

/// What gets written to the exported JSON file - kept flat and self-contained (raw
/// message source included inline) so it can be handed to an AI for analysis without
/// any other context (see #33).
private struct DisplayProblemExport: Encodable {
    let reason: String
    let exportedAt: Date
    let subject: String
    let from: String
    let to: String
    let cc: String
    let receivedAt: Date?
    let messageId: [String]?
    let rawSourceBase64: String
}

struct ExportDisplayProblemSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var reason = ""
    @State private var isExporting = false
    let onExport: (String) async -> Void

    private var trimmedReason: String {
        reason.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $reason)
                        .frame(minHeight: 120)
                        .accessibilityLabel(String(localized: "Was stimmt an der Darstellung nicht?"))
                } header: {
                    Text(String(localized: "Was stimmt an der Darstellung nicht?"))
                } footer: {
                    Text(String(localized: "Die Nachricht wird zusammen mit dieser Beschreibung als Datei exportiert."))
                }
            }
            .navigationTitle(String(localized: "Darstellungsproblem"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "Abbrechen")) { dismiss() }
                        .disabled(isExporting)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if isExporting {
                        ProgressView()
                    } else {
                        Button(String(localized: "Exportieren")) {
                            isExporting = true
                            Task {
                                await onExport(trimmedReason)
                                dismiss()
                            }
                        }
                        .disabled(trimmedReason.isEmpty)
                    }
                }
            }
            .interactiveDismissDisabled(isExporting)
        }
    }
}
