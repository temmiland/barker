import Combine
import os
import SwiftUI
import UserNotifications

/// Filter criteria like in the Filter sheet of iOS Mail.
struct MailFilter: Equatable {
    var unread = true
    var flagged = false
    var toMe = false
    var ccMe = false
    var onlyAttachments = false
    var onlyToday = false

    var activeLabels: [String] {
        var labels: [String] = []
        if unread { labels.append(String(localized: "Ungelesen")) }
        if flagged { labels.append(String(localized: "Markiert")) }
        if toMe { labels.append(String(localized: "An: Mich")) }
        if ccMe { labels.append(String(localized: "Kopie: An mich")) }
        if onlyAttachments { labels.append(String(localized: "Mit Anhängen")) }
        if onlyToday { labels.append(String(localized: "Heute")) }
        return labels
    }

    var summary: String {
        let labels = activeLabels
        return labels.isEmpty ? String(localized: "Alle") : labels.joined(separator: ", ")
    }
}

enum MailSearchScope: String, CaseIterable, Identifiable {
    case allMailboxes
    case currentMailbox

    var id: Self { self }

    var title: String {
        switch self {
        case .allMailboxes: String(localized: "Alle Postfächer")
        case .currentMailbox: String(localized: "Aktuelles Postfach")
        }
    }
}

/// The list always comes from the local cache (MailStore) - the network sync writes
/// there and reports the change, whereupon it is read again here. This means the
/// list is available immediately and stays complete even without a connection.
///
/// A list is made of one or more `MailboxSource`s: an ordinary mailbox has exactly
/// one, the combined inbox has one inbox per account (#73). Everything below works
/// off that list rather than off a single account, so both cases go through the same
/// code instead of a second, parallel implementation of search, filter, selection,
/// and actions.
@MainActor
final class MessageListModel: ObservableObject {
    @Published var items: [MailItem] = []
    @Published var total: Int?
    @Published var isLoading = false
    @Published var isLoadingMore = false
    @Published var filterActive = false { didSet { fillFilteredList() } }
    @Published var criteria = MailFilter() { didSet { fillFilteredList() } }
    @Published var searchText = ""
    @Published var searchScope: MailSearchScope = .allMailboxes
    @Published var errorMessage: String?
    @Published var selectedIds: Set<MailKey> = []
    /// Current local or server search results; nil outside search mode.
    @Published private(set) var searchResults: [MailItem]?
    /// True while the Apple Mail-style top hits and typed suggestions are visible;
    /// submitting any suggestion switches the content to the final result list.
    @Published private(set) var showsSuggestions = true
    /// Mails with a set reminder, for the small bell badge on each row (#56) -
    /// refreshed on load and whenever the list reappears (see `MessageListView`'s
    /// `.onAppear`), since scheduling/removing a reminder happens in the detail view
    /// and there's no change notification wired back from there to this list.
    @Published private(set) var reminderIds: Set<MailKey> = []
    /// Mails that stay in `displayed` regardless of the filter criteria while
    /// `MessageDetailView` is open - without this, opening a mail under the
    /// "Ungelesen" filter marks it read and the filter drops it from the list
    /// *immediately*, before the user has even left it (#62). Apple leaves it in
    /// place until the list is revisited.
    ///
    /// A set, not just the one currently open mail: stepping through several mails
    /// with the chevrons stays the same browsing session by the same "until the list
    /// is revisited" rule, so a mail visited earlier in that session must stay pinned
    /// too - a single slot would otherwise unpin it the moment the user moves on,
    /// making it vanish from `displayed` and get silently skipped over on the way
    /// back. `MessageDetailView` owns adding to this as it navigates and clearing it
    /// on leaving - the model itself has no notion of what's currently open.
    @Published var pinnedIds: Set<MailKey> = []

    let app: AppState
    /// The mailboxes this list is made of, in the order the accounts are configured.
    let sources: [MailboxSource]
    /// What the navigation bar calls this list.
    let title: String
    private let store = MailStore.shared
    private let sync = SyncEngine.shared
    private let pageSize = 50
    private var loadedCount = 0
    /// How many mails the last read got out of each source, by `MailboxSource.id`.
    /// Tells `loadMore` which sources are actually short instead of asking every
    /// server again just because the merged list came up short overall.
    private var loadedPerSource: [String: Int] = [:]
    private var activeSearch: String?
    private var activeSearchField: MailSearchField = .text
    private var submittedQuery: String?
    private var searchRevision = 0
    private var didInitialLoad = false
    private var isFillingFilter = false
    /// Reads of the cache overlap (every store change starts one) and don't have to finish
    /// in order: one that started before the last applied one is outdated.
    private var readsStarted = 0
    private var lastAppliedRead = 0
    private var observer: AnyCancellable?

    init(app: AppState, sources: [MailboxSource], title: String) {
        self.app = app
        self.sources = sources
        self.title = title
        observer = NotificationCenter.default
            .publisher(for: .mailStoreDidChange)
            .compactMap { $0.userInfo?["change"] as? MailStoreChange }
            .sink { [weak self] change in
                Task { @MainActor in
                    guard let self, self.isAffected(by: change) else { return }
                    await self.reloadFromStore()
                }
            }
    }

    convenience init(app: AppState, accountId: String, mailbox: Mailbox) {
        self.init(
            app: app,
            sources: [MailboxSource(accountId: accountId, mailbox: mailbox)],
            title: AppState.displayName(for: mailbox)
        )
    }

    private func isAffected(by change: MailStoreChange) -> Bool {
        sources.contains { source in
            // Search results can come from any mailbox of the account.
            change.affects(accountId: source.accountId, mailboxId: source.mailbox.id)
                || (activeSearch != nil && change.accountId == source.accountId)
        }
    }

    // MARK: - Sources

    /// Whether this list mixes several accounts - the combined inbox.
    var isCombined: Bool { sources.count > 1 }

    /// The mailbox a mail of this account is listed from.
    func mailbox(forAccount accountId: String) -> Mailbox? {
        sources.first { $0.accountId == accountId }?.mailbox
    }

    /// Whether deleting this mail deletes it for good rather than moving it to the
    /// trash - it is already in the trash and nowhere else, or its account has none.
    /// Decided by the mail, not by the list: a search in the trash finds mails of every
    /// mailbox, and those must not be destroyed.
    func deletesPermanently(_ item: MailItem) -> Bool {
        guard let trash = app.mailbox(role: "trash", accountId: item.accountId) else { return true }
        return currentMailboxIds(item) == [trash.id]
    }

    /// The mailboxes a mail is in; the one it is listed from if the mail doesn't say.
    private func currentMailboxIds(_ item: MailItem) -> Set<String> {
        let own = Set((item.email.mailboxIds ?? [:]).filter(\.value).keys)
        guard own.isEmpty else { return own }
        return Set([mailbox(forAccount: item.accountId)?.id].compactMap { $0 })
    }

    /// The account a new mail written from here is sent from. With several accounts in
    /// the list there is no one right answer; ComposeView lets the sender be picked per
    /// message, so the first account is a starting point, not a verdict.
    var composeAccountId: String? { sources.first?.accountId }

    /// The account named under the title - blank for the combined inbox, which has no
    /// single account to name.
    var accountLabel: String {
        guard !isCombined, let source = sources.first else { return "" }
        return app.email(accountId: source.accountId)
    }

    /// The second search scope means "the mailboxes this list is made of", which is a
    /// single mailbox in the ordinary case and every account's inbox in the combined
    /// one - where "Aktuelles Postfach" would be plainly wrong.
    func scopeTitle(_ scope: MailSearchScope) -> String {
        scope == .currentMailbox && isCombined ? title : scope.title
    }

    /// Displayed mails: results of the server search if active, otherwise the mailbox
    /// content - each additionally filtered by the filter criteria and the live search text.
    var displayed: [MailItem] {
        var result = searchResults ?? items
        if filterActive {
            result = result.filter { item in
                if pinnedIds.contains(item.id) { return true }
                let email = item.email
                if criteria.unread || criteria.flagged {
                    let match = (criteria.unread && email.isUnread) || (criteria.flagged && email.isFlagged)
                    if !match { return false }
                }
                if criteria.toMe || criteria.ccMe {
                    // Per mail, not once for the list: in the combined inbox "me" is
                    // whichever account this mail was addressed to.
                    let me = app.email(accountId: item.accountId).lowercased()
                    let inTo = (email.to ?? []).contains { $0.email?.lowercased() == me }
                    let inCc = (email.cc ?? []).contains { $0.email?.lowercased() == me }
                    let match = (criteria.toMe && inTo) || (criteria.ccMe && inCc)
                    if !match { return false }
                }
                if criteria.onlyAttachments && email.hasAttachment != true { return false }
                if criteria.onlyToday {
                    guard let date = email.receivedAt, Calendar.current.isDateInToday(date) else { return false }
                }
                return true
            }
        }
        return result
    }

    var canLoadMore: Bool {
        guard searchResults == nil, let total else { return false }
        return items.count < total
    }

    // MARK: - Loading

    /// `sync: false` skips the network round-trip and stops after the cache read -
    /// for a caller that only needs whatever is already loaded locally (the Mac
    /// context menu's "Alle als gelesen markieren", say, which only ever acts on
    /// the cached first page regardless) rather than the list UI's own first
    /// appearance, which wants a fresh server sync (#87 follow-up).
    func initialLoad(sync: Bool = true) async {
        guard !didInitialLoad else { return }
        didInitialLoad = true
        isLoading = true
        loadedCount = pageSize
        await reloadFromStore()
        isLoading = false
        guard sync else { return }
        await syncFromServer()
        await refreshReminderIds()
    }

    /// Cheap to call repeatedly (unlike `initialLoad()`) - see `MessageListView`'s
    /// `.onAppear`, which calls this every time the list becomes visible again.
    func refreshReminderIds() async {
        var keys: Set<MailKey> = []
        for accountId in accountIds {
            let ids = await MessageReminderStore.shared.reminderEmailIds(accountId: accountId)
            keys.formUnion(ids.map { MailKey(accountId: accountId, emailId: $0) })
        }
        reminderIds = keys
    }

    /// The accounts behind this list, each one once and in source order.
    private var accountIds: [String] {
        var seen = Set<String>()
        return sources.compactMap { seen.insert($0.accountId).inserted ? $0.accountId : nil }
    }

    /// Reads the current state from the cache. Also called on every store change
    /// (sync, own action, push).
    private func reloadFromStore() async {
        guard activeSearch == nil else { return await refreshSearchResults() }
        readsStarted += 1
        let read = readsStarted
        let limit = max(loadedCount, pageSize)
        do {
            var merged: [MailItem] = []
            var counts: [String: Int] = [:]
            var reportedTotal = 0
            for source in sources {
                let rows = try await store.envelopes(
                    account: source.accountId, mailboxId: source.mailbox.id, limit: limit
                )
                counts[source.id] = rows.count
                merged += rows.map { MailItem(accountId: source.accountId, email: $0) }
                let cached = try await store.envelopeCount(
                    account: source.accountId, mailboxId: source.mailbox.id
                )
                // The server's total count is in sync_state while the backfill is
                // running; once it's done, the local count is authoritative. The total
                // stays behind there and would promise more mails after every deletion.
                let isComplete = try await store.state(
                    account: source.accountId, key: "backfill:\(source.mailbox.id)"
                ) == "done"
                let reported = try await store.state(
                    account: source.accountId, key: "total:\(source.mailbox.id)"
                ).flatMap(Int.init)
                reportedTotal += isComplete ? cached : max(cached, reported ?? 0)
            }
            guard read > lastAppliedRead else { return }
            lastAppliedRead = read
            // Every source contributed its own newest `limit` mails, so the newest
            // `limit` of the merged list is exactly what a single query across all of
            // them would have returned.
            merged.sort(by: MailItem.isBefore)
            items = Array(merged.prefix(limit))
            loadedPerSource = counts
            total = reportedTotal
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Brings the search results on screen up to date after a change: new flags and
    /// mailboxes, without mails that are gone or no longer in the searched mailbox. Doesn't
    /// search again, which would lose the hits only the server can find.
    private func refreshSearchResults() async {
        guard let shown = searchResults else { return }
        readsStarted += 1
        let read = readsStarted
        let revision = searchRevision
        var current: [MailKey: Email] = [:]
        do {
            for item in shown {
                current[item.id] = try await store.envelope(account: item.accountId, id: item.email.id)
            }
        } catch {
            return
        }
        guard revision == searchRevision, read > lastAppliedRead else { return }
        lastAppliedRead = read
        // Goes by what is shown now: a deletion can have taken mails out meanwhile.
        searchResults = searchResults?.compactMap { item in
            guard let email = current[item.id] else { return nil }
            if searchScope == .currentMailbox, let mailboxIds = email.mailboxIds,
               !sources.contains(where: { $0.accountId == item.accountId && mailboxIds[$0.mailbox.id] == true }) {
                return nil
            }
            return MailItem(accountId: item.accountId, email: email)
        }
    }

    /// Triggers the network sync for every source. It writes to the store, which
    /// arrives back here via the change notification.
    private func syncFromServer() async {
        guard app.isOnline else { return }
        // In parallel: the combined inbox would otherwise make the last account wait
        // for every backfill before it - and each one writes to the store as it goes,
        // so the list fills in as the pages arrive either way.
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                guard let client = app.client(accountId: source.accountId) else { continue }
                group.addTask { [sync, accountId = source.accountId, mailbox = source.mailbox] in
                    await sync.syncMailbox(client: client, accountId: accountId, mailbox: mailbox)
                }
            }
        }
    }

    func load(reset: Bool) async {
        if reset { loadedCount = max(loadedCount, pageSize) }
        await reloadFromStore()
        await syncFromServer()
    }

    func loadMoreIfNeeded(current item: MailItem) async {
        guard item.id == displayed.last?.id, canLoadMore, !isLoadingMore else { return }
        await loadMore()
    }

    /// Loads further pages while the filter leaves less than one page to show. The list
    /// asks for more when its last row appears, which never happens without a row.
    private func fillFilteredList() {
        guard filterActive, !isFillingFilter else { return }
        isFillingFilter = true
        Task {
            defer { isFillingFilter = false }
            while filterActive, displayed.count < pageSize, canLoadMore, !isLoadingMore {
                let before = items.count
                // Doubling: every step reads the list from the start again.
                await loadMore(max(pageSize, loadedCount))
                guard items.count > before else { return }
            }
        }
    }

    private func loadMore(_ count: Int? = nil) async {
        guard canLoadMore else { return }
        isLoadingMore = true
        loadedCount += count ?? pageSize
        await reloadFromStore()
        // If the cache isn't enough, keep pulling more from the server - only from the
        // sources that actually came up short. A source whose backfill is finished
        // costs nothing to ask (SyncEngine.backfill returns at once), but a source that
        // simply has fewer mails than the others shouldn't drag every server into it.
        if app.isOnline {
            var pulled = false
            for source in sources where (loadedPerSource[source.id] ?? 0) < loadedCount {
                guard let client = app.client(accountId: source.accountId) else { continue }
                await sync.loadMore(
                    client: client, accountId: source.accountId, mailboxId: source.mailbox.id
                )
                pulled = true
            }
            if pulled { await reloadFromStore() }
        }
        isLoadingMore = false
    }

    // MARK: - Search

    var searchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var topSearchResults: [MailItem] {
        Array((searchResults ?? []).prefix(3))
    }

    var senderSuggestions: [EmailAddress] {
        let query = searchQuery
        guard !query.isEmpty else { return [] }
        var seen = Set<String>()
        return (searchResults ?? []).compactMap { item in
            guard let sender = item.email.from?.first else { return nil }
            let key = (sender.email ?? sender.displayName).lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { return nil }
            let searchable = [sender.name, sender.email].compactMap { $0 }.joined(separator: " ")
            return searchable.localizedCaseInsensitiveContains(query) ? sender : nil
        }.prefix(3).map { $0 }
    }

    /// What to search, per account. One entry per *account*, not per source, once the
    /// scope drops the mailbox from the query: two sources of the same account would
    /// otherwise return the same hits twice.
    private var searchTargets: [(accountId: String, mailboxId: String?)] {
        if searchScope == .currentMailbox {
            return sources.map { ($0.accountId, $0.mailbox.id) }
        }
        return accountIds.map { ($0, nil) }
    }

    private func localSearch(_ query: String, field: MailSearchField, limit: Int) async -> [MailItem] {
        var merged: [MailItem] = []
        for target in searchTargets {
            let rows = (try? await store.search(
                account: target.accountId, mailboxId: target.mailboxId,
                query: query, field: field, limit: limit
            )) ?? []
            merged += rows.map { MailItem(accountId: target.accountId, email: $0) }
        }
        merged.sort(by: MailItem.isBefore)
        return Array(merged.prefix(limit))
    }

    /// While typing, query the local FTS index so top hits appear immediately and offline.
    /// A monotonically increasing revision prevents any older actor or network response
    /// from replacing the state created by a newer keystroke, scope change, or submission.
    func updateLocalSearch() async {
        let query = searchQuery
        // An on-change task can start after the user has already submitted the same
        // text. In that ordering it must not reopen suggestions or supersede the final
        // search revision. Editing to different text clears the submitted marker.
        guard submittedQuery != query else { return }
        submittedQuery = nil
        searchRevision += 1
        let revision = searchRevision
        showsSuggestions = true
        guard !query.isEmpty else {
            activeSearch = nil
            searchResults = nil
            await reloadFromStore()
            return
        }
        activeSearch = query
        activeSearchField = .text
        let results = await localSearch(query, field: .text, limit: 200)
        guard searchRevision == revision else { return }
        searchResults = results
    }

    /// On submit, additionally search server-side - the server also searches the
    /// full message text, whereas the local index only covers subject, sender, and preview.
    ///
    /// Once submitted, suggestions disappear and the matching local results remain visible
    /// while the broader server-side search completes. The revision guard prevents that
    /// response from overwriting a newer query or scope selection.
    func submitSearch(field: MailSearchField = .text) async {
        searchRevision += 1
        let revision = searchRevision
        let query = searchQuery
        guard !query.isEmpty else {
            await clearSearchIfNeeded()
            return
        }
        activeSearch = query
        activeSearchField = field
        submittedQuery = query
        showsSuggestions = false
        let localResults = await localSearch(query, field: field, limit: 200)
        guard searchRevision == revision else { return }
        searchResults = localResults
        guard app.isOnline else { return }
        var merged: [MailItem] = []
        for target in searchTargets {
            if let client = app.client(accountId: target.accountId) {
                do {
                    let found = try await client.searchEnvelopes(
                        mailboxId: target.mailboxId, text: query, field: field, limit: 200
                    )
                    // Take results straight into the index - next time they'll be there offline.
                    try? await store.upsertEnvelopes(found, account: target.accountId)
                    merged += found.map { MailItem(accountId: target.accountId, email: $0) }
                    continue
                } catch {
                    Logger.sync.error("Serversuche fehlgeschlagen für \(target.accountId, privacy: .private): \(String(describing: error), privacy: .private)")
                }
            }
            // Server search failed, or this account isn't connected at all: its local
            // results stay. Dropping them would make one unreachable account empty out
            // the hits of every other one.
            merged += localResults.filter { $0.accountId == target.accountId }
        }
        guard searchRevision == revision else { return }
        merged.sort(by: MailItem.isBefore)
        // Each account may return up to the requested limit. Apply the limit again
        // after merging so adding accounts does not silently multiply the size of a
        // single result list.
        searchResults = Array(merged.prefix(200))
    }

    func refreshSearchScope() async {
        guard !searchQuery.isEmpty else { return }
        if showsSuggestions {
            await updateLocalSearch()
        } else {
            await submitSearch(field: activeSearchField)
        }
    }

    func clearSearchIfNeeded() async {
        guard searchText.isEmpty else { return }
        searchRevision += 1
        showsSuggestions = true
        activeSearch = nil
        activeSearchField = .text
        submittedQuery = nil
        searchResults = nil
        await reloadFromStore()
    }

    // MARK: - Actions

    /// Every change is first applied locally and placed in the outbox, then immediately
    /// sent to the server. Without a connection it stays in the outbox and goes out
    /// as soon as the network is back (see AppState.flushOutbox).
    func setSeen(_ item: MailItem, seen: Bool) async {
        // Read before the write, recorded after it: an undo must restore the value
        // the mail really had, and must not be offered for a change that failed.
        let previous = [item.id: !item.email.isUnread]
        let ids = [item.email.id]
        let accountId = item.accountId
        await mutate(accounts: [accountId]) {
            try await self.store.applyAndEnqueue(.setKeyword("$seen", value: seen), ids: ids, account: accountId)
        } applied: {
            self.recordUndo(
                keys: [item.id], inverse: .setKeyword("$seen", previous: previous),
                title: seen ? String(localized: "Als gelesen markiert") : String(localized: "Als ungelesen markiert")
            )
            // Only marking as *read* makes an open notification stale - marking unread
            // again shouldn't make one reappear, and it can't anyway (see #24).
            if seen { await self.clearDeliveredNotifications([item]) }
        }
    }

    func toggleFlag(_ item: MailItem) async {
        let flagged = !item.email.isFlagged
        let previous = [item.id: item.email.isFlagged]
        let ids = [item.email.id]
        let accountId = item.accountId
        await mutate(accounts: [accountId]) {
            try await self.store.applyAndEnqueue(.setKeyword("$flagged", value: flagged), ids: ids, account: accountId)
        } applied: {
            self.recordUndo(
                keys: [item.id], inverse: .setKeyword("$flagged", previous: previous),
                title: flagged ? String(localized: "Markierung gesetzt") : String(localized: "Markierung entfernt")
            )
        }
    }

    /// Delete like in Mail: move to trash, delete permanently if already in trash.
    func delete(_ item: MailItem) async {
        await deleteItems([item])
    }

    func move(_ item: MailItem, to target: MailboxRef) async {
        await moveItems([item], to: target)
    }

    private func deleteItems(_ items: [MailItem]) async {
        // Per account, because each brings its own trash - and in the combined inbox
        // one account can have one to move to while another has none and can only
        // destroy outright.
        let destroyed = items.filter(deletesPermanently)
        let trashed = items.filter { !deletesPermanently($0) }
        // Read before the write: the move takes these mails out of the list, and
        // afterwards there is nothing left to read their previous mailbox from.
        let previous = sourceMailboxes(trashed)
        let accounts = Set(items.map(\.accountId))
        await mutate(accounts: accounts) {
            for (accountId, group) in Dictionary(grouping: trashed, by: \.accountId) {
                guard let trash = self.app.mailbox(role: "trash", accountId: accountId) else { continue }
                let ids = group.map(\.email.id)
                try await self.store.applyAndEnqueue(.move(toMailbox: trash.id, toTrash: true), ids: ids, account: accountId)
            }
            for (accountId, group) in Dictionary(grouping: destroyed, by: \.accountId) {
                let ids = group.map(\.email.id)
                try await self.store.applyAndEnqueue(.destroy, ids: ids, account: accountId)
            }
        }
        applied: {
            if destroyed.isEmpty {
                self.recordUndo(
                    keys: trashed.map(\.id), inverse: .move(previous: previous),
                    title: UndoableAction.title(String(localized: "E-Mail gelöscht"), String(localized: "E-Mails gelöscht"), count: trashed.count)
                )
            } else {
                // Nothing to restore the destroyed ones from. The previous action is
                // dropped rather than left standing: a shake right after a permanent
                // delete has to do nothing, not quietly take back whatever came before it.
                // That covers the mixed batch too - an undo that silently restores only
                // half of what was deleted is worse than offering none.
                self.app.discardUndoable()
            }
            // A search across all mailboxes covers the trash and would keep showing them.
            let deleted = Set(items.map(\.id))
            self.searchResults?.removeAll { deleted.contains($0.id) }
            // Deleted (or moved to trash) either way - a notification for this mail is
            // now stale (see #24).
            await self.clearDeliveredNotifications(items)
            for (accountId, group) in Dictionary(grouping: destroyed, by: \.accountId) {
                await MessageReminderStore.shared.removeAll(
                    accountId: accountId, emailIds: group.map(\.email.id)
                )
            }
        }
    }

    /// Moves mail to `target`. Same-account items go through the ordinary JMAP move
    /// (`mailboxIds` replace); items whose account differs from the target's can't -
    /// a mail id only means anything inside its own JMAP account - and instead go
    /// through the cross-account copy-then-delete pipeline (#11, see
    /// `SyncEngine.applyCopyToAccount`). A selection can contain both at once (the
    /// combined inbox, or a mixed-account multi-select), so both run in the same call.
    private func moveItems(_ items: [MailItem], to target: MailboxRef) async {
        let sameAccount = items.filter { $0.accountId == target.accountId }
        // blobId is part of the envelope-level properties JMAP already returns for
        // every list (see JMAPClient.listProperties), so this should never actually
        // drop anything in practice - the guard is here because a mail with no blobId
        // to copy is unrecoverable for this path, not because it's expected to fire.
        let crossAccount = items.filter { $0.accountId != target.accountId && $0.email.blobId != nil }
        let skippedCount = items.count - sameAccount.count - crossAccount.count
        // Reported regardless of whether anything else in the batch still goes
        // through - a partial skip silently dropping one mail with no feedback at all
        // would be just as easy to miss as a total one.
        if skippedCount > 0 {
            errorMessage = String(localized: "E-Mail kann nicht kopiert werden (fehlende Blob-Referenz).")
        }
        guard !sameAccount.isEmpty || !crossAccount.isEmpty else { return }

        // Only mail from the inbox is ever notified about (see
        // JMAPClient.findNewestUnread), but the check to only clear notifications
        // when actually leaving the inbox would cost more than the harmless no-op of
        // just always trying - `clearDeliveredNotifications` is a no-op if nothing
        // matches.
        let previous = sourceMailboxes(sameAccount)
        let accounts = Set(sameAccount.map(\.accountId)).union(crossAccount.map(\.accountId))
        await mutate(accounts: accounts) {
            let byAccount = Dictionary(grouping: sameAccount, by: \.accountId)
            for (accountId, group) in byAccount {
                let ids = group.map(\.email.id)
                try await self.store.applyAndEnqueue(.move(toMailbox: target.mailbox.id), ids: ids, account: accountId)
            }
            // Deliberately no local store write here (unlike every other mutation in
            // this file, which applies optimistically before the network call even
            // starts): removing a cross-account mail from the source before the copy
            // is actually confirmed on the server would risk losing it outright if the
            // import then fails - the one failure mode #11 exists to rule out. It
            // disappears from this list only once SyncEngine.applyCopyToAccount has
            // confirmed the copy and removed the source for real; until then it stays
            // visible here, same as before the move was requested.
            for item in crossAccount {
                var payload: [String: Any] = [
                    "targetAccountId": target.accountId,
                    "targetMailboxId": target.mailbox.id,
                    "blobId": item.email.blobId ?? "",
                    "keywords": item.email.keywords ?? [:],
                ]
                if let receivedAt = item.email.receivedAt {
                    payload["receivedAt"] = receivedAt.timeIntervalSince1970
                }
                // Same rule as an ordinary delete: trash if this account has one and
                // the mail isn't sitting in it already, otherwise destroy outright.
                if !self.deletesPermanently(item),
                   let trash = self.app.mailbox(role: "trash", accountId: item.accountId) {
                    payload["sourceTrashMailboxId"] = trash.id
                }
                _ = try await self.store.enqueue(
                    kind: .copyToAccount, emailIds: [item.email.id], payload: payload, account: item.accountId
                )
            }
        }
        applied: {
            if crossAccount.isEmpty {
                self.recordUndo(
                    keys: sameAccount.map(\.id), inverse: .move(previous: previous),
                    title: UndoableAction.title(String(localized: "E-Mail verschoben"), String(localized: "E-Mails verschoben"), count: sameAccount.count)
                )
            } else {
                // Cross-account items are present (alone or mixed in with same-account
                // ones): no undo path exists for those yet (it would itself have to be a
                // copy in the opposite direction - left for a follow-up, see the #11 PR).
                // A mixed batch doesn't get a partial undo of just the same-account part
                // either - same reasoning as the mixed trash/destroy case in deleteItems
                // above: an undo that silently restores only some of what was moved is
                // worse than offering none. Discarded rather than left standing, so a
                // shake doesn't silently take back whatever action came before this one.
                self.app.discardUndoable()
            }
            await self.clearDeliveredNotifications(sameAccount)
        }
    }

    /// Shared flow: apply locally + enqueue, update the list, then - if
    /// online - play it to the server immediately.
    ///
    /// `applied` runs once the local change is in, and only then: what a shake takes back
    /// and which notifications are stale is settled at that point. Waiting for the server
    /// would leave the *previous* action up for undo for as long as that takes.
    ///
    /// `accounts` are the accounts the change touched: each has its own outbox and its
    /// own connection, so each has to be flushed on its own.
    private func mutate(
        accounts: Set<String>, _ localChange: () async throws -> Void, applied: () async -> Void
    ) async {
        do {
            try await localChange()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        await applied()
        await reloadFromStore()
        await app.updateOutboxCount()
        guard app.isOnline else { return }
        let clients = app.accountClients
        for accountId in accounts {
            guard let client = app.client(accountId: accountId) else { continue }
            await sync.flushOutbox(client: client, accountId: accountId, clients: clients)
        }
        await app.updateOutboxCount()
        // Update the counters in the mailbox tree.
        await app.refreshMailboxes(includingLatestChanges: true)
    }

    /// Removes any locally delivered notification for these mails - counterpart to
    /// `NotificationService` tagging each notification with its mail and account on
    /// delivery (see `NotificationTag`, #24). Also covers the case where the mail was
    /// found and handled purely from the local cache while offline - it wasn't a
    /// foreign-session change, but the notification is just as stale.
    private func clearDeliveredNotifications(_ items: [MailItem]) async {
        for (accountId, group) in Dictionary(grouping: items, by: \.accountId) {
            guard let account = app.account(id: accountId)?.stored else { continue }
            await UNUserNotificationCenter.current().removeDeliveredNotifications(
                forEmailIds: Set(group.map(\.email.id)), of: account
            )
        }
    }

    /// Hands the action a shake would take back to `AppState`, which outlives this
    /// model - see UndoableAction.
    private func recordUndo(keys: [MailKey], inverse: UndoableAction.Inverse, title: String) {
        app.recordUndoable(UndoableAction(keys: keys, inverse: inverse, title: title))
    }

    /// The keyword values the given mails carry *right now*, so an undo can put each
    /// one back where it was instead of assigning them all one value. Mails no longer
    /// on screen are left out; there is nothing to read a previous value from, and
    /// writing a guessed one is worse than skipping it.
    private func previousValues(_ items: [MailItem], of value: (Email) -> Bool) -> [MailKey: Bool] {
        items.reduce(into: [:]) { result, item in result[item.id] = value(item.email) }
    }

    /// Where each mail sits right now, so a move can be taken back. Usually that is
    /// the mailbox being looked at - except in a search across all mailboxes (or in
    /// the combined inbox), whose rows come from several at once, so the mail's own
    /// membership decides.
    private func sourceMailboxes(_ items: [MailItem]) -> [MailKey: String] {
        items.reduce(into: [:]) { result, item in
            let boxes = (item.email.mailboxIds ?? [:]).filter(\.value).keys
            let listed = mailbox(forAccount: item.accountId)?.id
            // Assigning nil removes the key, which is what should happen for a mail
            // with no known mailbox - there is nowhere to put it back.
            result[item.id] = boxes.contains(where: { $0 == listed }) ? listed : boxes.sorted().first
        }
    }

    // MARK: - Multi-Selection

    private var displayedIds: Set<MailKey> {
        Set(displayed.map(\.id))
    }

    private var selectedItems: [MailItem] {
        displayed.filter { selectedIds.contains($0.id) }
    }

    var selectedDisplayedCount: Int {
        selectedItems.count
    }

    var allDisplayedSelected: Bool {
        let ids = displayedIds
        return !ids.isEmpty && selectedIds.intersection(ids) == ids
    }

    /// Mailboxes the move sheet should leave out per account, for the current
    /// selection - those *all* of its mails are already sitting in, so "move to
    /// where it already is" isn't offered as a target (#11: a selection spanning
    /// several source accounts is fine now - each mail takes whichever of the two
    /// paths in `moveItems` fits once a target is picked). Search results can come from
    /// other mailboxes than the one the list shows.
    var moveExclusions: [String: Set<String>] {
        selectedItems.reduce(into: [:]) { result, item in
            let current = currentMailboxIds(item)
            result[item.accountId] = result[item.accountId]?.intersection(current) ?? current
        }
    }

    func pruneSelectionToDisplayed() {
        selectedIds.formIntersection(displayedIds)
    }

    func selectAll() {
        selectedIds = displayedIds
    }

    func clearSelection() {
        selectedIds.removeAll()
    }

    /// Deselects what a batch action was about - the next selection may have been started
    /// while it was still being sent.
    private func deselect(_ items: [MailItem]) {
        selectedIds.subtract(items.map(\.id))
    }

    func batchSetSeen(_ seen: Bool) async {
        let items = selectedItems
        guard !items.isEmpty else { return }
        let previous = previousValues(items) { !$0.isUnread }
        let byAccount = Dictionary(grouping: items, by: \.accountId)
        deselect(items)
        await mutate(accounts: Set(byAccount.keys)) {
            for (accountId, group) in byAccount {
                let ids = group.map(\.email.id)
                try await self.store.applyAndEnqueue(.setKeyword("$seen", value: seen), ids: ids, account: accountId)
            }
        } applied: {
            self.recordUndo(
                keys: items.map(\.id), inverse: .setKeyword("$seen", previous: previous),
                title: UndoableAction.title(
                    seen ? String(localized: "Als gelesen markiert") : String(localized: "Als ungelesen markiert"),
                    seen ? String(localized: "E-Mails als gelesen markiert") : String(localized: "E-Mails als ungelesen markiert"),
                    count: items.count
                )
            )
            if seen { await self.clearDeliveredNotifications(items) }
        }
    }

    func batchSetFlagged(_ flagged: Bool) async {
        let items = selectedItems
        guard !items.isEmpty else { return }
        let previous = previousValues(items) { $0.isFlagged }
        let byAccount = Dictionary(grouping: items, by: \.accountId)
        deselect(items)
        await mutate(accounts: Set(byAccount.keys)) {
            for (accountId, group) in byAccount {
                let ids = group.map(\.email.id)
                try await self.store.applyAndEnqueue(.setKeyword("$flagged", value: flagged), ids: ids, account: accountId)
            }
        } applied: {
            self.recordUndo(
                keys: items.map(\.id), inverse: .setKeyword("$flagged", previous: previous),
                title: UndoableAction.title(
                    flagged ? String(localized: "Markierung gesetzt") : String(localized: "Markierung entfernt"),
                    flagged ? String(localized: "E-Mails markiert") : String(localized: "Markierungen entfernt"),
                    count: items.count
                )
            )
        }
    }

    func batchDelete() async {
        let items = selectedItems
        guard !items.isEmpty else { return }
        deselect(items)
        await deleteItems(items)
    }

    func batchMove(to target: MailboxRef) async {
        let items = selectedItems
        guard !items.isEmpty else { return }
        deselect(items)
        await moveItems(items, to: target)
    }

    /// What a selection is shared as (#86): the files that came with the mails, or the
    /// mails themselves as printed PDFs.
    enum ShareFormat {
        case attachments
        case pdf
    }

    /// The files of a selection, ready to hand to a share sheet (#84). Unlike moving,
    /// this works across accounts: a file is a file, no matter which account it
    /// arrived in.
    ///
    /// Attachments and mails are counted separately because they are not the same
    /// unit: a mail whose body never arrived might have held one attachment or ten,
    /// and claiming a number there would be made up. A PDF export only ever counts
    /// mails - one selected mail is one file.
    struct SelectionExport {
        var urls: [URL] = []
        var failedAttachments = 0
        var failedMails = 0

        var hasFailures: Bool { failedAttachments > 0 || failedMails > 0 }
    }

    func collectSelection(as format: ShareFormat) async -> SelectionExport {
        switch format {
        case .attachments: await collectSelectedAttachments()
        case .pdf: await collectSelectedPDFs()
        }
    }

    private func collectSelectedAttachments() async -> SelectionExport {
        var export = SelectionExport()
        // The same blob can hang on several selected mails (a forwarded thread, say),
        // and the cache hands out one URL per blob - without this the share sheet
        // would get the identical file two or three times.
        var seen: Set<String> = []

        for item in selectedItems {
            let source = await attachmentSource(for: item)
            guard let detail = source.body else {
                if source.isFailure { export.failedMails += 1 }
                continue
            }
            for part in detail.visibleAttachments {
                guard let blobId = part.blobId,
                      seen.insert("\(item.accountId)|\(blobId)").inserted else { continue }
                do {
                    export.urls.append(try await SyncEngine.shared.blob(
                        client: app.client(accountId: item.accountId),
                        accountId: item.accountId,
                        blobId: blobId,
                        name: part.name ?? String(localized: "Anhang"),
                        type: part.type ?? "application/octet-stream"
                    ))
                } catch {
                    export.failedAttachments += 1
                }
            }
        }
        return export
    }

    /// Every selected mail as a printed PDF file (#86), one file per mail: the file
    /// name then carries the subject, and a mail that can't be loaded costs only
    /// itself instead of a whole combined document.
    ///
    /// Same "the body has to be there first" problem as the attachments - only here it
    /// applies to *every* selected mail, not just to those whose envelope claims an
    /// attachment, so the shortcut in `attachmentSource(for:)` doesn't apply and the
    /// body is always asked for (from the cache, and only then from the server).
    ///
    /// Mails are still rendered one at a time on the main actor, like every other
    /// batch operation in this section (`batchSetSeen`, `collectSelectedAttachments`,
    /// …) - not changed here to run PDF rendering off it: `UIPrintPageRenderer` and
    /// `UIMarkupTextPrintFormatter` are UIKit, and moving them to a background thread
    /// is unsupported, not just untested. The `Task.yield()` below at least keeps the
    /// run loop breathing between mails, so a large selection's spinner stays
    /// responsive instead of the export becoming one long uninterruptible stretch.
    private func collectSelectedPDFs() async -> SelectionExport {
        var export = SelectionExport()
        let items = selectedItems
        guard let directory = try? MessagePDFRenderer.makeExportDirectory() else {
            export.failedMails = items.count
            return export
        }

        for item in items {
            guard let detail = try? await SyncEngine.shared.body(
                client: app.client(accountId: item.accountId),
                accountId: item.accountId,
                emailId: item.email.id
            ) else {
                export.failedMails += 1
                continue
            }
            // Inline images are referenced as `cid:`, which nothing outside the mail
            // can resolve. Turned into data URIs here exactly as the detail view does
            // before handing „Drucken" its HTML (#57), so the PDF is rendered from the
            // same input a printout is. `UIMarkupTextPrintFormatter` lays such an image
            // out but leaves it blank either way - the day it draws them, it then draws
            // the picture rather than an unresolvable reference.
            var resolvedHTML: String?
            if let html = detail.bestHTML, let client = app.client(accountId: item.accountId) {
                resolvedHTML = await CIDImageResolver.resolve(
                    html: html, email: detail, client: client, limits: .app
                ).html
            }
            guard let url = MessagePDFRenderer.write(
                email: detail, resolvedHTML: resolvedHTML, into: directory
            ) else {
                export.failedMails += 1
                continue
            }
            export.urls.append(url)
            // `write` above is synchronous, CPU-bound work with no suspension point
            // of its own - without this, a large selection would render start to
            // finish as one uninterrupted stretch on the main actor.
            await Task.yield()
        }
        return export
    }

    /// The body an export reads its attachment parts from.
    ///
    /// `isFailure` separates "there was nothing to fetch" from "the fetch didn't come
    /// back": only the latter is worth telling the user about. A mail the server
    /// reports as attachment-free and whose body isn't cached is simply nothing to
    /// export, not a loss.
    ///
    /// `hasAttachment` is the server's notion of an attachment and need not match
    /// ours (`Email.visibleAttachments`) - an inline part without a `cid` counts for
    /// us but may not for the server. It also arrives as a plain `false` when the
    /// server said nothing at all, since `MailStore` stores the column NOT NULL. So
    /// the flag only decides whether the *network* is worth the trip: a body already
    /// in the cache is read either way, which keeps the export showing what the
    /// detail view shows, at no extra cost.
    private func attachmentSource(
        for item: MailItem
    ) async -> (body: Email?, isFailure: Bool) {
        if item.email.hasAttachment == false {
            return (try? await store.body(account: item.accountId, id: item.email.id), false)
        }
        guard let body = try? await SyncEngine.shared.body(
            client: app.client(accountId: item.accountId),
            accountId: item.accountId,
            emailId: item.email.id
        ) else {
            return (nil, true)
        }
        return (body, false)
    }
}
