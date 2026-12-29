import Foundation
import os
import UserNotifications

/// What a push means, worked out on the device: which account it concerns, whether it
/// brought genuinely new mail, the badge, and which delivered notifications are stale.
/// The notification extensions need this without the app running, the app for its own
/// bookkeeping - so it lives in `Shared/`, next to the client it drives.
extension JMAPClient {
    // MARK: - Push processing (NotificationServiceExtension, NotificationContentExtension, app)
    // Both extensions need to independently (at different times - the extension on
    // delivery, the content extension only on long-press) perform the same
    // "which mail is meant" determination. Kept centralized here instead of duplicated.

    /// Confirms a PushVerification (RFC 8620 §7.2.2) on exactly the account that accepts
    /// the code, and updates its `StoredAccount` fields directly in the passed-in
    /// array. Pure account logic with no relay dependency (unsubscribing orphaned relay
    /// registrations remains the caller's responsibility) - this makes it usable both by
    /// `AppState` (which knows about the relay) and by the `NotificationServiceExtension`
    /// (which deliberately does not, see its push-privacy design). Builds a fresh
    /// `JMAPClient` for each account instead of reusing live connections - `call()`
    /// connects on demand itself (see `totalInboxUnread`/`findNewestUnread` below for
    /// the same pattern).
    ///
    /// The id from the push does **not** uniquely identify the subscription: per
    /// RFC 8620 §7.2.1 it's only assigned within a single account, and the push itself
    /// doesn't name an account. With multiple accounts on the same server, Stalwart
    /// assigns the same id more than once (observed on 28.08.2026). So all accounts are
    /// tried in turn (the one with a matching locally-remembered id first) until one
    /// accepts the code. Returns the index of the successful account, or nil if none
    /// accepted the code.
    @discardableResult
    static func confirmPushSubscription(
        in accounts: inout [StoredAccount], serverPushSubscriptionId id: String, verificationCode code: String
    ) async -> Int? {
        let ordered = accounts.indices.sorted { lhs, rhs in
            (accounts[lhs].pushSubscriptionId == id) && (accounts[rhs].pushSubscriptionId != id)
        }
        for index in ordered {
            let client = JMAPClient(account: accounts[index])
            do {
                try await client.confirmPushSubscription(id: id, verificationCode: code)
            } catch {
                // As long as the only expected error is the id collision ("Verification
                // code does not match"), moving on is correct - but without logging,
                // any other cause of failure vanishes without a trace behind the blanket
                // "no account accepted the code" line at the end.
                let email = accounts[index].email
                Logger.push.notice("Bestätigungsversuch für \(id, privacy: .private) an \(email, privacy: .private) fehlgeschlagen: \(String(describing: error), privacy: .private)")
                continue
            }
            // Accepted. If the account previously held a *different* subscription, it has
            // lost track of the server-side state (e.g. because an earlier attempt failed
            // on the wrong account and it created a new one) - the one just confirmed
            // is adopted and the account's own, unconfirmed one is discarded.
            if accounts[index].pushSubscriptionId != id {
                if let stale = accounts[index].pushSubscriptionId {
                    try? await client.destroyPushSubscription(id: stale)
                }
                accounts[index].pushSubscriptionId = id
                // Which relay registration the adopted subscription belongs to is
                // unknown (PushSubscription/get never returns the URL) - the field is
                // therefore left empty instead of pointing at the wrong one. The caller
                // can tell from the changed value that the old relay registration may
                // now be unused.
                accounts[index].pushRelaySubscriptionId = nil
            }
            accounts[index].pushSubscriptionPendingSince = nil
            return index
        }
        return nil
    }

    /// Accounts affected according to the `changedAccounts` payload (see barker-push-relay);
    /// with no match (field missing/not yet migrated), all accounts as a fallback. Either
    /// way only those with notifications enabled: a push can still arrive for a switched-off
    /// account, for example when unsubscribing failed, and must not show its mail - nor
    /// stand in for another account's.
    static func candidateAccounts(from accounts: [StoredAccount], changedAccountIds: [String]?) -> [StoredAccount] {
        let matched = accounts.filter { account in
            guard let accountId = account.accountId else { return false }
            return changedAccountIds?.contains(accountId) ?? false
        }
        return (matched.isEmpty ? accounts : matched).filter { $0.notificationsEnabled ?? true }
    }

    /// The accounts that may hold the mail a delivered notification is about - normally the
    /// one its tag names, or none if that account has been removed since. Notifications from
    /// before `NotificationTag.accountKey` only name a JMAP `accountId`, which accounts on
    /// different servers can share; the caller then tries each until one has the mail. With
    /// no account in the tag at all, or only a JMAP id nobody has anymore, the push's
    /// `changedAccounts` candidates stand in.
    static func notificationAccounts(
        tag: NotificationTag, changedAccountIds: [String]?, in accounts: [StoredAccount]
    ) -> [StoredAccount] {
        let tagged = accounts.filter(tag.belongs(to:))
        if tag.accountKey != nil || !tagged.isEmpty { return tagged }
        return candidateAccounts(from: accounts, changedAccountIds: changedAccountIds)
    }

    /// Sum of unread inbox mails across all given accounts - the same computation as
    /// `AppState.totalUnreadCount()`, just without requiring the app to be running.
    /// The NotificationServiceExtension uses this to set the app icon badge on delivery;
    /// otherwise it would stay stuck until the next app launch while the app is closed.
    /// The accounts are queried concurrently to stay within the tight time budget;
    /// an account that doesn't respond in time counts as 0 instead of blocking the whole
    /// badge. nil if none did - a 0 would then clear a badge that may well be right.
    static func totalInboxUnread(
        accounts: [StoredAccount], timeout: Duration = pushBadgeTimeout
    ) async -> Int? {
        let counts = await withTaskGroup(of: Int?.self) { group -> [Int?] in
            for account in accounts {
                group.addTask {
                    await firstResult(within: timeout, otherwise: nil) {
                        guard let boxes = try? await JMAPClient(account: account).fetchMailboxes() else { return nil }
                        return boxes.first(where: { $0.role == "inbox" })?.unreadEmails ?? 0
                    }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        return badgeSum(counts)
    }

    private static func badgeSum(_ counts: [Int?]) -> Int? {
        let known = counts.compactMap { $0 }
        return known.isEmpty && !counts.isEmpty ? nil : known.reduce(0, +)
    }

    /// How long a push waits for an account it only needs for the badge, and for one that
    /// may have the new mail. A request to a server that swallows packets otherwise only
    /// ends after 30 seconds - about the extension's whole budget, so that one dead server
    /// would keep the mail of every other account from being announced.
    static let pushBadgeTimeout: Duration = .seconds(8)
    static let pushCandidateTimeout: Duration = .seconds(20)

    /// Returns `fallback` once `timeout` has passed. Doesn't wait for `work` to notice its
    /// cancellation, unlike a task group: a shared `connect()` runs to its own end.
    private static func firstResult<Value: Sendable>(
        within timeout: Duration, otherwise fallback: Value, _ work: @escaping @Sendable () async -> Value
    ) async -> Value {
        await withCheckedContinuation { continuation in
            let isAnswered = OSAllocatedUnfairLock(initialState: false)
            @Sendable func answer(_ value: Value) {
                let isFirst = isAnswered.withLock { answered in
                    defer { answered = true }
                    return !answered
                }
                if isFirst { continuation.resume(returning: value) }
            }
            let worker = Task { answer(await work()) }
            Task {
                try? await Task.sleep(for: timeout)
                worker.cancel()
                answer(fallback)
            }
        }
    }

    /// Current single newest unread mail in the inbox - nil if it's already read or
    /// none of the candidates answer in time. Used exclusively by
    /// `NotificationViewController.didReceive` (the long-press HTML preview) to
    /// re-derive which mail an *already-delivered* notification was about - not for
    /// deciding whether to fire a *new* one, that's `processPush`'s job (#2, #6).
    /// Uses the cached `inboxMailboxId` if present - saves a roundtrip
    /// (`fetchMailboxes()`) given the tight NSE time budget; if it's missing (freshly
    /// created account, old device predating the cache field), it's fetched once.
    static func findNewestUnread(candidates: [StoredAccount]) async -> (account: StoredAccount, email: Email)? {
        for account in candidates {
            let client = JMAPClient(account: account)
            do {
                try await client.connect()
                let inboxId: String
                if let cached = account.inboxMailboxId {
                    inboxId = cached
                } else {
                    let mailboxes = try await client.fetchMailboxes()
                    guard let inbox = mailboxes.first(where: { $0.role == "inbox" }) else { continue }
                    inboxId = inbox.id
                }
                let top = try await client.queryEmails(mailboxId: inboxId, search: nil, position: 0, limit: 1)
                if let newest = top.emails.first, newest.keywords?["$seen"] != true {
                    return (account, newest)
                }
            } catch {
                continue
            }
        }
        return nil
    }

    /// Deliberately smaller than `SyncEngine`'s 500: the NSE only needs to know
    /// *whether* new mail arrived, and every id in the page is paid for again by
    /// `fetchEnvelopes` afterwards.
    private static let pushChangePageSize = 100
    /// At most this many `Email/changes` pages per account per push - see the loop
    /// in `checkAccountForNewMail`.
    private static let pushChangePageLimit = 3

    /// Outcome of checking one account for genuinely new mail (see `processPush`).
    /// A `newState` is only ever set for a round whose result can be acted on, so
    /// persisting it to `StoredAccount.pushEmailState` never consumes a delta whose
    /// mail went unreported - see `NotificationService.persistPushStates` for the
    /// one remaining case (a runner-up account) that still has to be held back.
    struct AccountMailCheck {
        var account: StoredAccount
        var newState: String?
        var email: Email?
    }

    /// Checks every candidate for mail *created* in the inbox since the last push
    /// this device successfully processed for that account (#2, #6) - replaces the
    /// former "newest unread mail, unless recently notified about" heuristic, which
    /// kept resurfacing false positives: any foreign-session change that only
    /// touches an *existing* mail (marked read/unread, moved to trash, filed to
    /// junk, ...) produces an `updated`/`destroyed` JMAP change, never `created`, so
    /// it can't be mistaken for new mail arriving no matter how many times or how
    /// long after the fact it resurfaces as the newest inbox entry. This also
    /// answers #6 for free: spam the server delivers straight to Junk, or moves
    /// there before this device ever sees it, simply never appears as `created`
    /// while a member of the inbox - no separate junk-mailbox tracking needed.
    ///
    /// Every checked account gets a result even when it has no new mail - its fresh
    /// `newState` must still be persisted so the next push diffs from an accurate
    /// baseline instead of an increasingly stale one (see `AccountMailCheck`).
    /// A round that couldn't be completed reports `newState: nil` instead, leaving
    /// the stored baseline in place so nothing is skipped past unseen.
    private static func checkAccountForNewMail(
        client: JMAPClient, account: StoredAccount, inboxId knownInboxId: String?
    ) async -> AccountMailCheck {
        var inboxIdIsFresh = knownInboxId != nil
        do {
            // Before resolving the inbox id: bootstrapping doesn't look at any
            // mailbox, so an account still missing the cached id shouldn't pay for
            // `fetchMailboxes()` on the one push that can't use it anyway.
            guard let sinceState = account.pushEmailState else {
                return await bootstrapPushState(client: client, account: account)
            }
            var inboxId: String
            if let known = knownInboxId ?? account.inboxMailboxId {
                inboxId = known
            } else {
                guard let inbox = try await client.fetchMailboxes().first(where: { $0.role == "inbox" }) else {
                    return AccountMailCheck(account: account, newState: nil, email: nil)
                }
                inboxId = inbox.id
                inboxIdIsFresh = true
            }

            var state = sinceState
            var createdIds: [String] = []
            do {
                // `Email/changes` paginates (RFC 8620 §5.2). One page is the normal
                // case - a push usually reflects a single change - but an account
                // that hasn't been pushed to in a long while can have accumulated
                // more, and the created ids aren't guaranteed to land in the first
                // page. Bounded rather than looped to exhaustion: the NSE's ~30s
                // budget matters more than resolving a months-long backlog in one
                // round, and whatever is left over is simply picked up from the
                // advanced state on the next push.
                for _ in 0..<pushChangePageLimit {
                    let changes = try await client.emailChanges(since: state, maxChanges: pushChangePageSize)
                    createdIds.append(contentsOf: changes.created)
                    state = changes.newState
                    if !changes.hasMoreChanges { break }
                }
            } catch {
                // Scoped to the `/changes` calls alone, deliberately not wrapped
                // around the `Email/get` below: `isUnusableChangeState` is generous
                // on purpose (see its doc comment), so letting it also see a failed
                // envelope fetch would throw away a perfectly valid `sinceState`
                // over an unrelated error. `SyncEngine` scopes it the same way.
                guard isUnusableChangeState(error) else {
                    return AccountMailCheck(account: account, newState: nil, email: nil)
                }
                // Stored state no longer usable (server state reset, account moved
                // servers, ...) - re-baseline exactly like the no-stored-state case.
                return await bootstrapPushState(client: client, account: account)
            }

            guard !createdIds.isEmpty else {
                return AccountMailCheck(account: account, newState: state, email: nil)
            }
            do {
                let created = try await client.fetchEnvelopes(ids: createdIds)
                func newestInInbox(_ id: String) -> Email? {
                    created
                        .filter { $0.mailboxIds?[id] == true && $0.keywords?["$seen"] != true }
                        .max { ($0.receivedAt ?? .distantPast) < ($1.receivedAt ?? .distantPast) }
                }
                var match = newestInInbox(inboxId)
                // Mail was created but none of it landed in what we believe is the
                // inbox, using an id that was only ever read from the cache. That's the
                // expected answer for junk or a filed-away folder (#6) - but it's also
                // exactly what a stale `inboxMailboxId` looks like, and here the two
                // are not interchangeable: retiring the delta on a stale id would drop
                // real mail permanently, with no later sync to heal it. Cheap enough to
                // settle rather than assume, and only in this one narrow case.
                if match == nil, !inboxIdIsFresh,
                   let inbox = try? await client.fetchMailboxes().first(where: { $0.role == "inbox" }),
                   inbox.id != inboxId {
                    inboxId = inbox.id
                    match = newestInInbox(inboxId)
                }
                return AccountMailCheck(account: account, newState: state, email: match)
            } catch {
                // The delta itself was read successfully, only the envelopes for it
                // weren't - report no mail *and* no new state, so the very same
                // created ids come back from the unchanged `sinceState` next push
                // rather than being consumed by a round that couldn't act on them.
                return AccountMailCheck(account: account, newState: nil, email: nil)
            }
        } catch {
            return AccountMailCheck(account: account, newState: nil, email: nil)
        }
    }

    /// No usable `Email/changes` baseline yet - either the very first push this
    /// device processes for the account, or the previously stored state was just
    /// rejected as unusable. Establishes the baseline and deliberately reports *no*
    /// mail, so this push produces no notification.
    ///
    /// The alternative - falling back to the pre-#2/#6 "newest unread inbox mail,
    /// unconditionally new" guess for this one round - is exactly the heuristic #2
    /// was filed against: with no baseline there is nothing distinguishing a mail
    /// that just arrived from one that has sat unread for weeks and only now floated
    /// to the top because something above it was read elsewhere. Announcing it would
    /// reproduce the reported bug on the first push after every install. The cost of
    /// failing closed is at most one missed notification per account, once ever; the
    /// mail is still on the server, still counted in the badge, and every push after
    /// this one runs the real delta.
    private static func bootstrapPushState(client: JMAPClient, account: StoredAccount) async -> AccountMailCheck {
        let state = try? await client.emailState()
        return AccountMailCheck(account: account, newState: state, email: nil)
    }

    /// Everything one StateChange push needs, over a single connection per account.
    ///
    /// Previously the badge sum, the new-mail lookup and the notification-center
    /// cleanup each built their own `JMAPClient` and ran their own `connect()`, three
    /// separate auth round trips per account, merely overlapped via `async let`. With
    /// several accounts that reliably overran the extension's ~30s budget once the
    /// new-mail lookup became a real `Email/changes` delta rather than a single query -
    /// and an overrun means iOS shows the relay's raw "Neue Mail" placeholder, which
    /// is the very symptom #6 is about. Connecting once per account and reusing that
    /// session for all three is point 2 of the plan on #6, including the
    /// notification-cleanup addendum noted there from #24.
    ///
    /// Accounts run concurrently; within an account the calls are sequential on the
    /// shared session. `checks` comes back in `candidates` order, so the caller still
    /// picks the first candidate with a match.
    ///
    /// The badge deliberately spans `badgeAccounts` (all notifying accounts) while
    /// the mail lookup only covers `candidates` (those the push named) - an account
    /// in both is still only connected to once.
    ///
    /// An account that takes longer than its timeout is left out: it doesn't count towards
    /// the badge, and its stored state stays put, so its mail is reported on the next push.
    static func processPush(
        badgeAccounts: [StoredAccount], candidates: [StoredAccount],
        badgeTimeout: Duration = pushBadgeTimeout, candidateTimeout: Duration = pushCandidateTimeout
    ) async -> PushWork {
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
            .compactMap { notification in
                NotificationTag(userInfo: notification.request.content.userInfo)
                    .map { (identifier: notification.request.identifier, tag: $0) }
            }

        // One entry per distinct account, remembering which of the two roles it has.
        // Keyed by host+email rather than accountId: the latter is nil until an
        // account's first successful connect, which would collapse several such
        // accounts into one.
        var jobs: [(account: StoredAccount, needsBadge: Bool, candidateIndex: Int?)] = []
        var indexByKey: [String: Int] = [:]
        func key(_ account: StoredAccount) -> String { "\(account.host)|\(account.email)" }
        for account in badgeAccounts where indexByKey[key(account)] == nil {
            indexByKey[key(account)] = jobs.count
            jobs.append((account, true, nil))
        }
        for (candidateIndex, account) in candidates.enumerated() {
            if let existing = indexByKey[key(account)] {
                jobs[existing].candidateIndex = candidateIndex
            } else {
                indexByKey[key(account)] = jobs.count
                jobs.append((account, false, candidateIndex))
            }
        }

        let results = await withTaskGroup(of: AccountPushResult.self) { group -> [AccountPushResult] in
            for job in jobs {
                let notifications = delivered
                    .filter { $0.tag.belongs(to: job.account) }
                    .map { (identifier: $0.identifier, emailId: $0.tag.emailId) }
                group.addTask {
                    await firstResult(
                        within: job.candidateIndex == nil ? badgeTimeout : candidateTimeout,
                        otherwise: AccountPushResult()
                    ) {
                        await Self.processAccountPush(
                            account: job.account,
                            needsBadge: job.needsBadge,
                            candidateIndex: job.candidateIndex,
                            notifications: notifications
                        )
                    }
                }
            }
            var collected: [AccountPushResult] = []
            for await result in group { collected.append(result) }
            return collected
        }

        let checks = results
            .compactMap { result in result.check.map { (result.candidateIndex ?? 0, $0) } }
            .sorted { $0.0 < $1.0 }
            .map(\.1)
        return PushWork(
            // One result per badge account, plus nil for candidates that aren't one.
            badge: badgeAccounts.isEmpty ? 0 : badgeSum(results.map(\.unread)),
            checks: checks,
            staleNotificationIds: results.flatMap(\.staleNotificationIds)
        )
    }

    struct PushWork {
        /// nil if no account answered - then the current badge is the best there is.
        var badge: Int?
        var checks: [AccountMailCheck]
        /// Delivered notifications that no longer match "unread and still in the
        /// inbox" (see #24) - the caller removes them once it has responded, so the
        /// bookkeeping never delays handing the notification back to iOS.
        var staleNotificationIds: [String]
    }

    private struct AccountPushResult {
        var unread: Int?
        var check: AccountMailCheck?
        var candidateIndex: Int?
        var staleNotificationIds: [String] = []
    }

    private static func processAccountPush(
        account: StoredAccount,
        needsBadge: Bool,
        candidateIndex: Int?,
        notifications: [(identifier: String, emailId: String)]
    ) async -> AccountPushResult {
        var result = AccountPushResult()
        result.candidateIndex = candidateIndex
        let client = JMAPClient(account: account)
        do {
            try await client.connect()
        } catch {
            // Unreachable account counts as 0 unread rather than blocking the whole
            // badge, and reports no check - so its stored state stays put.
            return result
        }

        // Fetched once and shared: the badge needs the unread count, the delta needs
        // the inbox id, and a stale cached id would otherwise silently mis-scope the
        // cleanup below.
        var inboxId: String?
        if needsBadge {
            if let inbox = try? await client.fetchMailboxes().first(where: { $0.role == "inbox" }) {
                result.unread = inbox.unreadEmails ?? 0
                inboxId = inbox.id
            }
        }

        if candidateIndex != nil {
            result.check = await checkAccountForNewMail(
                client: client, account: account, inboxId: inboxId
            )
        }

        // Only pays for an `Email/get` when this account actually has notifications
        // pending - on the common "nothing to clean up" push this costs nothing.
        if !notifications.isEmpty, let status = try? await client.emailStatus(ids: notifications.map(\.emailId)) {
            let inbox = inboxId ?? account.inboxMailboxId
            result.staleNotificationIds = notifications.filter { entry in
                // Missing from the response = destroyed in the meantime.
                guard let state = status[entry.emailId] else { return true }
                if state.seen { return true }
                // Same known trade-off as the doc comment on `inboxMailboxId`: if the
                // inbox got recreated server-side since it was cached, a still-relevant
                // notification could be cleared too early - self-heals on the next
                // `refreshMailboxes()`, deliberately no special case.
                if let inbox { return !state.mailboxIds.contains(inbox) }
                return false
            }.map(\.identifier)
        }
        return result
    }
}
