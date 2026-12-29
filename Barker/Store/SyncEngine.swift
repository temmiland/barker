import Foundation
import os

/// Keeps the local cache in sync with the server: mailbox tree and envelopes via
/// JMAP deltas (RFC 8620 §5.2), bodies via prefetch, changes made offline from
/// the outbox. All entry points are individually guarded (single-flight) so that
/// concurrent triggers - view appears, pull-to-refresh, EventSource push - don't
/// do the same work twice.
actor SyncEngine {
    static let shared = SyncEngine()

    private let store: MailStore
    private var running: Set<String> = []
    /// Flushes asked for while one was running for the same account, with their clients.
    private var requestedFlushes: [String: (client: JMAPClient, clients: [String: JMAPClient])] = [:]
    /// First page small, so the list is up immediately; large chunks after that.
    private let firstPageSize = 50
    private let backfillPageSize = 500
    /// Upper limit per mailbox - protects against mailboxes with six-digit mail counts.
    private let maxEnvelopesPerMailbox = 20_000
    /// How many mails each further page repeats, see `backfill`.
    private let backfillOverlap = 50
    /// Mails per `Email/set`: the smallest `maxObjectsInSet` RFC 8620 §2 recommends to servers.
    static let setChunkSize = 500

    /// `store` is only ever something other than the shared cache in tests, which need
    /// a database of their own.
    init(store: MailStore = .shared) {
        self.store = store
    }

    private func withSingleFlight<T>(_ key: String, _ body: () async throws -> T) async rethrows -> T? {
        guard !running.contains(key) else { return nil }
        running.insert(key)
        defer { running.remove(key) }
        return try await body()
    }

    // MARK: - Account

    /// Refresh the mailbox tree and pull in all mail changes since the last run.
    /// Runs on every launch, on every transition to the foreground, and on every
    /// EventSource signal.
    @discardableResult
    func syncAccount(client: JMAPClient, accountId: String) async -> [Mailbox]? {
        await withSingleFlight("account:\(accountId)") {
            var boxes: [Mailbox]?
            do {
                boxes = try await syncMailboxes(client: client, accountId: accountId)
            } catch {
                Logger.sync.error("Postfach-Sync fehlgeschlagen für \(accountId, privacy: .private): \(String(describing: error), privacy: .private)")
            }
            do {
                try await syncEmailChanges(client: client, accountId: accountId)
            } catch {
                Logger.sync.error("Mail-Delta fehlgeschlagen für \(accountId, privacy: .private): \(String(describing: error), privacy: .private)")
            }
            return boxes
        } ?? nil
    }

    private func syncMailboxes(client: JMAPClient, accountId: String) async throws -> [Mailbox] {
        if var known = try await store.state(account: accountId, key: "Mailbox") {
            do {
                while true {
                    let (changes, upserted) = try await client.mailboxChanges(since: known)
                    try await store.applyMailboxChanges(
                        upserted: upserted, destroyed: changes.destroyed, account: accountId
                    )
                    try await store.setState(changes.newState, account: accountId, key: "Mailbox")
                    // A server that claims more without getting anywhere must not loop forever.
                    guard changes.hasMoreChanges, changes.newState != known else { break }
                    known = changes.newState
                }
                return try await store.mailboxes(account: accountId)
            } catch let error where JMAPClient.isUnusableChangeState(error) {
                Logger.sync.notice("Postfach-Zustand für \(accountId, privacy: .private) unbrauchbar (\(String(describing: error), privacy: .private)), lese komplett neu")
                try await store.setState(nil, account: accountId, key: "Mailbox")
            }
        }
        let (boxes, state) = try await client.fetchMailboxesWithState()
        try await store.replaceMailboxes(boxes, account: accountId)
        try await store.setState(state, account: accountId, key: "Mailbox")
        return boxes
    }

    /// Pulls in all mail changes since the remembered state. Without a remembered state,
    /// only the current one is captured - the actual reading-in is done by `syncMailbox`
    /// for the mailbox the user actually opens.
    private func syncEmailChanges(client: JMAPClient, accountId: String) async throws {
        guard var state = try await store.state(account: accountId, key: "Email") else {
            if let current = try await client.emailState() {
                try await store.setInitialState(current, account: accountId, key: "Email")
            }
            return
        }

        var rounds = 0
        while rounds < 20 {
            rounds += 1
            let changes: JMAPClient.ChangeSet
            do {
                changes = try await client.emailChanges(since: state)
            } catch let error where JMAPClient.isUnusableChangeState(error) {
                // The server can no longer build a delta from this state - the
                // local index might contain deleted mails, so read it in from scratch.
                Logger.sync.notice("Mail-Zustand für \(accountId, privacy: .private) unbrauchbar (\(String(describing: error), privacy: .private)), lese Index neu ein")
                let current = try await client.emailState()
                let mailboxIds = try await store.resetEnvelopes(account: accountId, newState: current)
                // The lists are empty now. Not awaited: this can take a while, and the
                // refresh of all accounts waits for this one.
                Task {
                    for mailboxId in mailboxIds {
                        await loadMore(client: client, accountId: accountId, mailboxId: mailboxId)
                    }
                }
                return
            }

            let upserted = changes.upsertedIds
            let envelopes = upserted.isEmpty ? [] : try await client.fetchEnvelopes(ids: upserted)
            // Ids the server no longer knows about have been deleted in the meantime.
            let returned = Set(envelopes.map(\.id))
            let missing = upserted.filter { !returned.contains($0) }
            state = changes.newState
            try await store.applyEmailChanges(
                upserted: envelopes, removed: changes.destroyed + missing, newState: state, account: accountId
            )
            if !changes.hasMoreChanges { break }
        }
    }

    // MARK: - Mailbox

    /// Ensures that the local index of this mailbox is complete, then prefetches
    /// the newest bodies. Meanwhile the view already shows what's there -
    /// the store reports a change after every page.
    func syncMailbox(client: JMAPClient, accountId: String, mailbox: Mailbox) async {
        await withSingleFlight("mailbox:\(accountId)|\(mailbox.id)") {
            do {
                try await backfill(client: client, accountId: accountId, mailboxId: mailbox.id)
            } catch {
                Logger.sync.error("Backfill fehlgeschlagen für \(mailbox.name, privacy: .private): \(String(describing: error), privacy: .private)")
            }
            do {
                try await prefetchBodies(client: client, accountId: accountId, mailbox: mailbox)
            } catch {
                Logger.sync.error("Body-Prefetch fehlgeschlagen für \(mailbox.name, privacy: .private): \(String(describing: error), privacy: .private)")
            }
        }
    }

    /// How far a mailbox has been read in: the next position and the mail right before it.
    /// Earlier versions stored the position alone.
    private struct BackfillProgress {
        static let done = "done"

        var position = 0
        var lastId: String?

        init(position: Int, lastId: String?) {
            self.position = position
            self.lastId = lastId
        }

        init(stored: String?) {
            let parts = (stored ?? "").split(separator: " ")
            position = parts.first.flatMap { Int($0) } ?? 0
            lastId = parts.count > 1 ? String(parts[1]) : nil
        }

        var stored: String { lastId.map { "\(position) \($0)" } ?? String(position) }
    }

    /// Reads the mailbox in page by page until everything is local. Progress is
    /// remembered in `sync_state`, so an interruption (app backgrounded, network gone)
    /// resumes there on the next call instead of starting over.
    ///
    /// Mails that leave the mailbox in between move all later ones up, and reading on at the
    /// old position would skip as many. No delta reports those: they haven't changed. So
    /// each page repeats the end of the previous one, and if the last known mail isn't in it,
    /// the mailbox is read again from the start.
    private func backfill(client: JMAPClient, accountId: String, mailboxId: String) async throws {
        let key = MailStore.backfillKey(mailboxId)
        guard try await store.state(account: accountId, key: key) != BackfillProgress.done else {
            // The server's count is only needed until everything is here. After that nothing
            // updates it, and lists would keep waiting for mails deleted since.
            let total = try await store.state(account: accountId, key: "total:\(mailboxId)").flatMap(Int.init)
            if let total, total <= maxEnvelopesPerMailbox {
                try await store.setState(nil, account: accountId, key: "total:\(mailboxId)")
            }
            return
        }

        // The email state must be established before reading in, otherwise changes
        // made during the read-in fall into neither of the two captures.
        if try await store.state(account: accountId, key: "Email") == nil,
           let current = try await client.emailState() {
            try await store.setInitialState(current, account: accountId, key: "Email")
        }

        // More mails per page than this the server doesn't hand out.
        var serverLimit = Int.max
        // After that the gap is accepted, so that this ends even if the server's order
        // isn't stable.
        var restartsLeft = 2
        while true {
            try Task.checkCancellation()
            // Read anew for each page: a delta or another read of the same mailbox may have
            // been stored since (see `commitBackfillPage`).
            let stored = try await store.state(account: accountId, key: key)
            guard stored != BackfillProgress.done else { return }
            let emailState = try await store.state(account: accountId, key: "Email")
            let progress = BackfillProgress(stored: stored)

            let overlap = min(backfillOverlap, progress.position, serverLimit / 2)
            let start = progress.position - overlap
            let limit = progress.position == 0 ? firstPageSize : backfillPageSize
            let page = try await client.queryEnvelopePage(mailboxId: mailboxId, position: start, limit: limit)
            let end = start + page.emails.count
            let isLast = page.emails.isEmpty || page.total.map { end >= $0 } ?? (page.emails.count < limit)
            if !isLast, page.emails.count < limit { serverLimit = min(serverLimit, page.emails.count) }

            var next = BackfillProgress(position: end, lastId: page.emails.last?.id)
            var isDone = isLast || end >= maxEnvelopesPerMailbox
            if overlap > 0, restartsLeft > 0, let lastId = progress.lastId,
               !page.emails.contains(where: { $0.id == lastId }) {
                // Didn't get as far as that mail - again with the overlap this server allows.
                if !isLast, end <= progress.position { continue }
                restartsLeft -= 1
                next = BackfillProgress(position: 0, lastId: nil)
                isDone = false
            }
            _ = try await store.commitBackfillPage(
                page.emails, total: isDone && end < maxEnvelopesPerMailbox ? nil : page.total,
                progress: isDone ? BackfillProgress.done : next.stored,
                account: accountId, mailboxId: mailboxId, ifEmailState: emailState, ifProgress: stored
            )
        }
    }

    /// Loads the bodies of the newest mails that don't have one in the cache yet. This is
    /// exactly what distinguishes "visible offline" from "readable offline": without
    /// prefetch, you'd only have the subject lines of new mail on a plane.
    private func prefetchBodies(client: JMAPClient, accountId: String, mailbox: Mailbox) async throws {
        let policy = CachePolicy.active
        let wanted = policy.bodyPrefetch(forRole: mailbox.role)
        guard wanted > 0 else { return }

        let ids = try await store.idsMissingBody(account: accountId, mailboxId: mailbox.id, limit: wanted)
        guard !ids.isEmpty else { return }

        for chunk in stride(from: 0, to: ids.count, by: JMAPClient.bodyChunkSize) {
            try Task.checkCancellation()
            let slice = Array(ids[chunk..<min(chunk + JMAPClient.bodyChunkSize, ids.count)])
            let details = try await client.fetchEmailDetails(ids: slice)
            for email in details {
                try await store.storeBody(email, account: accountId)
            }
        }
        try await store.enforceBudget(
            bodyBytes: policy.bodyBudgetBytes, blobBytes: policy.blobBudgetBytes
        )
    }

    /// Fetches another page on explicit request (user scrolls to the end of a
    /// mailbox whose backfill is still running).
    func loadMore(client: JMAPClient, accountId: String, mailboxId: String) async {
        await withSingleFlight("more:\(accountId)|\(mailboxId)") {
            do {
                try await backfill(client: client, accountId: accountId, mailboxId: mailboxId)
            } catch {
                Logger.sync.error("Nachladen fehlgeschlagen: \(String(describing: error), privacy: .private)")
            }
        }
    }

    // MARK: - Body of a single mail

    /// Body from the cache, otherwise from the server (and then into the cache). Only
    /// throws when both fail - offline, the cache hit counts.
    func body(client: JMAPClient?, accountId: String, emailId: String) async throws -> Email {
        if let cached = try? await store.body(account: accountId, id: emailId) {
            // Refreshing in the background would be possible here; but the body of a
            // mail doesn't change - only flags do, and those come from the envelope
            // (see MailStore.body).
            return cached
        }
        guard let client else { throw JMAPError.invalid(String(localized: "Nicht verbunden und nicht im Cache.")) }
        let email = try await client.fetchEmail(id: emailId)
        try? await store.storeBody(email, account: accountId)
        return email
    }

    // MARK: - Attachments

    func blob(
        client: JMAPClient?, accountId: String, blobId: String, name: String, type: String
    ) async throws -> URL {
        if let cached = (try? await store.blobURL(account: accountId, blobId: blobId)) ?? nil {
            return cached
        }
        guard let client else { throw JMAPError.invalid(String(localized: "Anhang ist offline nicht verfügbar.")) }
        let data = try await client.downloadBlob(blobId: blobId, name: name, type: type)
        guard CachePolicy.active.cacheAttachmentsOnOpen else {
            // Not into the cache: into a temporary directory that the system cleans up.
            // One directory per open, so two attachments that end up with the same file
            // name can't overwrite each other while the first is still on screen.
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("Anhaenge", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent(
                AttachmentFilename.make(name: name, type: type)
            )
            try data.write(to: target, options: .atomic)
            return target
        }
        return try await store.storeBlob(data, account: accountId, blobId: blobId, name: name, type: type)
    }

    // MARK: - Outbox

    /// Plays changes made offline back to the server in insertion order.
    ///
    /// - A transient failure (network, 5xx, `serverUnavailable`, …, see
    ///   `JMAPError.isPermanent`) leaves the operation queued and stops this round, so
    ///   later changes never overtake it.
    /// - Changes queued while this runs are played back as well, if their own flush was
    ///   turned away because of it.
    /// - A permanent refusal drops the operation - otherwise it would block every change
    ///   queued behind it, forever - and re-reads the mails it touched, so the cache
    ///   shows what the server really has instead of the refused optimistic change.
    ///
    /// `clients` is every other configured account's client, keyed by its local
    /// account id - only needed by `.copyToAccount` (#11), which has to reach a
    /// *second* account (the copy's destination) while replaying the outbox of the
    /// first (the copy's source). Every other kind ignores it.
    @discardableResult
    func flushOutbox(client: JMAPClient, accountId: String, clients: [String: JMAPClient] = [:]) async -> Int {
        let key = "outbox:\(accountId)"
        guard !running.contains(key) else {
            requestedFlushes[key] = (client, clients)
            return 0
        }
        return await withSingleFlight(key) {
            defer { requestedFlushes[key] = nil }
            var (client, clients) = (client, clients)
            let limit = 200
            var flushed = 0
            while true {
                guard let operations = try? await store.pendingOperations(account: accountId, limit: limit) else {
                    return flushed
                }
                for operation in operations {
                    guard await play(operation, client: client, clients: clients, flushed: &flushed) else {
                        return flushed
                    }
                }
                if let requested = requestedFlushes.removeValue(forKey: key) {
                    (client, clients) = requested
                } else if operations.count < limit {
                    return flushed
                }
            }
        } ?? 0
    }

    /// Plays back one change. Returns whether the round may go on to the next one.
    private func play(
        _ operation: OutboxOperation, client: JMAPClient, clients: [String: JMAPClient], flushed: inout Int
    ) async -> Bool {
        let accountId = operation.accountId
        do {
            try await apply(operation, client: client, clients: clients)
        } catch let error as JMAPError where error.isPermanent {
            // Gone from the queue first - the re-read below would apply it to the cache again.
            guard await finished(operation) else { return false }
            if operation.kind == .copyToAccount, operation.payload["importedEmailId"] != nil,
               error.methodErrorType == "notFound" {
                // The copy is in the target account and the source is already gone
                // (deleted elsewhere) - the move is complete, not failed (#11).
                try? await store.deleteEmails(ids: operation.emailIds, account: accountId)
                flushed += 1
                return true
            }
            // A cross-account copy whose source can't be removed stays in both
            // accounts - nothing is lost, and re-reading shows it where it is.
            Logger.sync.notice("Outbox-Eintrag \(operation.id) vom Server endgültig abgelehnt, verworfen: \(String(describing: error), privacy: .private)")
            await resync(emailIds: operation.emailIds, client: client, accountId: accountId)
            return true
        } catch {
            // Network error or similar: leave it pending, continue on the next attempt.
            try? await store.markOperationFailed(id: operation.id, error: error.localizedDescription)
            return false
        }
        guard await finished(operation) else { return false }
        flushed += 1
        return true
    }

    /// Takes a played back change off the queue. If that fails, the round has to end, or it
    /// would come up again right away.
    private func finished(_ operation: OutboxOperation) async -> Bool {
        (try? await store.removeOperation(id: operation.id)) != nil
    }

    /// Puts the server's current state of these mails into the cache: re-read envelopes
    /// replace the local ones, mails the server no longer has are removed. Best effort -
    /// if even this fails, the next `Email/changes` delta or a full re-read heals it.
    private func resync(emailIds: [String], client: JMAPClient, accountId: String) async {
        guard !emailIds.isEmpty else { return }
        // Again if a delta was stored in between: the answer could be older than that.
        for _ in 1...3 {
            let state = try? await store.state(account: accountId, key: "Email")
            guard let envelopes = try? await client.fetchEnvelopes(ids: emailIds),
                  let stored = try? await store.replaceEnvelopes(
                      ids: emailIds, with: envelopes, account: accountId, ifEmailState: state
                  ), !stored else { return }
        }
    }

    /// `Email/set` in portions the server accepts. One that is refused for good doesn't keep
    /// the others from being sent: the change is dropped afterwards, and they'd be lost.
    private func inChunks(_ ids: [String], _ send: ([String]) async throws -> Void) async throws {
        var refusal: JMAPError?
        for start in stride(from: 0, to: ids.count, by: Self.setChunkSize) {
            do {
                try await send(Array(ids[start..<min(start + Self.setChunkSize, ids.count)]))
            } catch let error as JMAPError where error.isPermanent {
                refusal = error
            }
        }
        if let refusal { throw refusal }
    }

    private func apply(_ operation: OutboxOperation, client: JMAPClient, clients: [String: JMAPClient]) async throws {
        switch operation.kind {
        case .setKeyword:
            guard let keyword = operation.payload["keyword"] as? String else { return }
            let value = operation.payload["value"] as? Bool ?? false
            try await inChunks(operation.emailIds) {
                try await client.updateEmails(ids: $0, patch: ["keywords/\(keyword)": value ? true : NSNull()])
            }
        case .move, .trash:
            guard let mailboxId = operation.payload["mailboxId"] as? String else { return }
            try await inChunks(operation.emailIds) {
                try await client.updateEmails(ids: $0, patch: ["mailboxIds": [mailboxId: true]])
            }
        case .destroy:
            try await inChunks(operation.emailIds) { try await client.destroyEmails(ids: $0) }
        case .copyToAccount:
            try await applyCopyToAccount(operation, sourceClient: client, clients: clients)
        }
    }

    /// Cross-account move (#11): a mail id from one JMAP account means nothing in
    /// another, so "moving" across accounts is really copy-then-delete - upload the
    /// raw message into the target account and `Email/import` it there (RFC 8621
    /// §4.8), then remove the original. Deliberately two separate remote steps rather
    /// than one: the import must be confirmed to have actually landed before anything
    /// is touched at the source, or a failed import would silently lose the mail.
    ///
    /// Two markers in the payload keep a retry from importing a second copy:
    /// `importStarted` is set before the import, so a retry that doesn't know how the
    /// import went (answer lost, app killed, outcome not saved) first looks for the copy
    /// in the target mailbox. `importedEmailId` is set once the copy is confirmed; from
    /// then on a retry goes straight to removing the source.
    private func applyCopyToAccount(
        _ operation: OutboxOperation, sourceClient: JMAPClient, clients: [String: JMAPClient]
    ) async throws {
        guard let emailId = operation.emailIds.first,
              let targetAccountId = operation.payload["targetAccountId"] as? String,
              let targetMailboxId = operation.payload["targetMailboxId"] as? String else { return }

        if operation.payload["importedEmailId"] == nil {
            guard let blobId = operation.payload["blobId"] as? String, !blobId.isEmpty else {
                throw JMAPError.invalid(String(localized: "Quell-E-Mail hat keine blobId."))
            }
            guard let targetClient = clients[targetAccountId] else {
                // The target account is no longer configured - nothing sensible to
                // retry. The source hasn't been touched yet either, so nothing is lost,
                // just abandoned like any other permanently-rejected outbox entry.
                throw JMAPError.method(
                    type: "targetAccountGone",
                    description: String(localized: "Zielkonto nicht mehr eingerichtet.")
                )
            }
            let raw: Data
            do {
                raw = try await sourceClient.downloadBlob(
                    blobId: blobId, name: "message.eml", type: "message/rfc822"
                )
            } catch JMAPError.http(404) {
                // By itself no reason to give up (see `JMAPError.isPermanent`), but a mail
                // deleted elsewhere would hold up the queue forever.
                guard try await sourceClient.fetchEnvelopes(ids: [emailId]).isEmpty else { throw JMAPError.http(404) }
                throw JMAPError.method(type: "notFound", description: nil)
            }
            let newId: String
            if operation.payload["importStarted"] != nil,
               let existing = try await targetClient.findEmail(inMailbox: targetMailboxId, raw: raw) {
                newId = existing
            } else {
                // Has to be on disk before the import: if it can't be written, neither could
                // the outcome be, and nothing has happened yet that a retry could repeat.
                try await store.updateOperationPayload(id: operation.id, merging: ["importStarted": true])
                newId = try await importCopy(
                    of: raw, operation: operation, targetClient: targetClient, targetMailboxId: targetMailboxId
                )
            }
            // Written before the source is touched, so that a retry after this point
            // resumes at the delete. Failing to write it doesn't stop the move: the copy
            // exists, and a retry finds it through `importStarted`.
            do {
                try await store.updateOperationPayload(id: operation.id, merging: ["importedEmailId": newId])
            } catch {
                Logger.sync.error("Import-Vermerk für Outbox-Eintrag \(operation.id) nicht gespeichert: \(String(describing: error), privacy: .private)")
            }
            // Best-effort: gets the copy into the target account's own list right away
            // instead of waiting for its next sync. Not required for correctness - the
            // ordinary Email/changes delta picks it up on its own regardless.
            if let fetched = try? await targetClient.fetchEnvelopes(ids: [newId]) {
                try? await store.upsertEnvelopes(fetched, account: targetAccountId)
            }
        }

        // The copy is confirmed to exist - now safe to remove the source, the same way
        // an ordinary delete would (trash if the account has one and this mail isn't
        // already in it, otherwise destroy outright).
        if let sourceTrashMailboxId = operation.payload["sourceTrashMailboxId"] as? String {
            try await sourceClient.updateEmails(ids: [emailId], patch: ["mailboxIds": [sourceTrashMailboxId: true]])
            try? await store.moveEmails(ids: [emailId], toMailbox: sourceTrashMailboxId, account: operation.accountId)
        } else {
            try await sourceClient.destroyEmails(ids: [emailId])
            try? await store.deleteEmails(ids: [emailId], account: operation.accountId)
        }
    }

    /// Uploads the raw message to the target account and imports it there. Returns the id
    /// of the new mail.
    private func importCopy(
        of raw: Data, operation: OutboxOperation, targetClient: JMAPClient, targetMailboxId: String
    ) async throws -> String {
        let uploadedBlobId = try await targetClient.uploadBlob(raw, type: "message/rfc822")
        var fields: [String: Any] = [
            "blobId": uploadedBlobId,
            "mailboxIds": [targetMailboxId: true],
        ]
        // Preserved from the source so the copy keeps its read/flagged state and
        // sorts where it originally belonged rather than at "now" - Email/import
        // (unlike Email/set create from scratch) lets both be set explicitly.
        if let keywords = operation.payload["keywords"] as? [String: Bool], !keywords.isEmpty {
            fields["keywords"] = keywords
        }
        if let receivedAt = operation.payload["receivedAt"] as? Double {
            fields["receivedAt"] = JMAPClient.iso8601.string(from: Date(timeIntervalSince1970: receivedAt))
        }
        let targetAccount = try await targetClient.connectedAccountId()
        let responses = try await targetClient.call([
            ["Email/import", ["accountId": targetAccount, "emails": ["1": fields]], "c"],
        ])
        let importResult = try targetClient.response(responses, "Email/import")
        try targetClient.throwIfRejected(importResult, key: "notCreated", id: "1")
        guard let created = (importResult.args["created"] as? [String: Any])?["1"] as? [String: Any],
              let newId = created["id"] as? String else {
            throw JMAPError.invalid(String(localized: "Import wurde vom Server nicht bestätigt."))
        }
        return newId
    }

    func pendingOperationCount() async -> Int {
        (try? await store.pendingOperationCount()) ?? 0
    }

    /// Cross-account moves whose copy already landed in the target account but whose
    /// source side hasn't been removed yet - see `applyCopyToAccount`. Surfaced via
    /// `AppState.duplicateMailCount` so a mail that's temporarily in two places is
    /// visible instead of silently sitting in the outbox indefinitely. Called on every
    /// outbox count refresh (i.e. after every mutation, not just outbox flushes), so
    /// this forwards to a kind-filtered store query rather than decoding every
    /// pending operation of every kind each time.
    func duplicatePendingCount() async -> Int {
        (try? await store.duplicatePendingCount()) ?? 0
    }

    // MARK: - Cleanup

    func housekeeping() async {
        let policy = CachePolicy.active
        await store.finishPendingRemovals()
        _ = try? await store.removeUnlistedBlobs()
        try? await store.enforceBudget(
            bodyBytes: policy.bodyBudgetBytes, blobBytes: policy.blobBudgetBytes
        )
    }
}
