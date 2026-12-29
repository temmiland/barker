import os
import UserNotifications

/// Intercepts the alert placeholder push ("Barker" / "Neue Mail", see barker-push-relay)
/// before iOS displays it, and replaces it via direct JMAP access with the real
/// sender/subject/preview text of the newest unread mail. Apple and the relay
/// server never see more than the placeholder - the actual content is fetched
/// exclusively here, on the device, directly from the mail server.
///
/// Every email status change (marked read, deleted, ...) - not just new mail -
/// triggers the same StateChange push server-side. If no genuinely new, unread
/// mail is found, the push is suppressed (see `suppress()`) - however iOS does
/// not allow a 100% guaranteed, invisible suppression of an already-delivered
/// alert push, that's a platform limitation.
///
/// Since 2026-08-29 also handles the PushVerification handshake (RFC 8620
/// §7.2.2): this previously ran over a silent `content-available` push, which
/// Apple does not guarantee to deliver - especially never to an app terminated
/// by the user, which meant the handshake could get stuck permanently. The relay
/// now sends the verification over the same reliable alert-push path as real mail
/// (see `send_verification_push` in `barker-push-relay/src/relay/apns_client.py`); this extension
/// recognizes the code via the `verificationCode`/`pushSubscriptionId` payload,
/// confirms it directly via JMAP, and then suppresses the notification exactly as
/// in the "no genuinely new mail" case.
///
/// Since 2026-08-30 also tags every notification it builds with its mail and account
/// (`NotificationTag`) and cleans up previously delivered ones that
/// no longer match "unread and still in the inbox" (see #24 -
/// `JMAPClient.processPush`). Without this, a notification for mail
/// that was since read, deleted, or moved elsewhere - most commonly from another
/// session, e.g. the Mac - kept cluttering the Notification Center until the app was
/// opened; a pure status-change push (the "no genuinely new mail" branch below) is
/// exactly the moment such a foreign-session change is waiting to be reflected here.
///
/// Since 2026-08-31 "is this genuinely new mail?" is answered by the server's own
/// `Email/changes` delta (`JMAPClient.processPush`, see #2 and #6) instead of by
/// inspecting the newest unread inbox mail and second-guessing whether it's new. Only
/// mail the server reports as `created` since the last push this device processed
/// counts; `updated`/`destroyed` - which is what marking read/unread, deleting, and
/// moving to trash or junk actually produce - can't be mistaken for an arrival no
/// matter how the affected mail reshuffles the top of the inbox afterwards. Spam
/// filed straight to Junk never shows up as created-in-inbox either, so it stops
/// producing the bare "Neue Mail" placeholder (#6).
final class NotificationService: UNNotificationServiceExtension {
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?
    /// Whether iOS already got its one answer. The worker task and the timeout callback
    /// (`serviceExtensionTimeWillExpire`) run on different threads and can both try to
    /// answer at the same moment - see `claimResponse()`.
    private let didRespond = OSAllocatedUnfairLock(initialState: false)
    private var workTask: Task<Void, Never>?
    private var requestIdentifier: String?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler
        self.requestIdentifier = request.identifier
        let bestAttemptContent = (request.content.mutableCopy() as? UNMutableNotificationContent)
        self.bestAttemptContent = bestAttemptContent

        if let code = request.content.userInfo["verificationCode"] as? String,
           let subscriptionId = request.content.userInfo["pushSubscriptionId"] as? String {
            workTask = Task {
                let store = KeychainStore(accessGroup: KeychainStore.sharedAccessGroup)
                var accounts = store.loadAccounts()
                let before = accounts
                if let index = await JMAPClient.confirmPushSubscription(
                    in: &accounts, serverPushSubscriptionId: subscriptionId, verificationCode: code
                ) {
                    // Only this account's push state: `accounts` was read before the
                    // request, and the app may have removed one or changed a password
                    // since then.
                    store.recordConfirmedPushSubscription(
                        subscriptionId, replacing: before[index].pushSubscriptionId, for: before[index]
                    )
                }
                // No new mail content for this push - refresh the badge anyway,
                // a verification can coincidentally coincide with unread mail on
                // another device.
                let badgeAccounts = accounts.filter { $0.notificationsEnabled ?? true }
                suppress(badge: await JMAPClient.totalInboxUnread(accounts: badgeAccounts))
                await awaitDeliveryThenRemove()
            }
            return
        }

        let changedAccountIds = request.content.userInfo["changedAccounts"] as? [String]

        workTask = Task {
            await removeLingeringSuppressed()
            let store = KeychainStore(accessGroup: KeychainStore.sharedAccessGroup)
            let allAccounts = store.loadAccounts()
            let candidates = JMAPClient.candidateAccounts(
                from: allAccounts, changedAccountIds: changedAccountIds
            )
            // Badge across *all* accounts, not just the ones affected by the push -
            // otherwise the icon would only show the unread count of one account
            // when a mail arrives.
            let badgeAccounts = allAccounts.filter { $0.notificationsEnabled ?? true }
            // Badge, new-mail delta and notification-center cleanup (#24) all share a
            // single connection per account now - see JMAPClient.processPush. Three
            // separate connect()s merely overlapped via `async let` overran the ~30s
            // budget once the new-mail lookup became a real delta, and an overrun is
            // exactly what surfaces the raw "Neue Mail" placeholder (#6).
            let work = await JMAPClient.processPush(
                badgeAccounts: badgeAccounts, candidates: candidates
            )
            let match = work.checks.first(where: { $0.email != nil })
            // Accounts that turned out to have no new mail can be written back right
            // away - there's nothing their advanced state could cause to be missed.
            // The one account being notified about is deliberately *not* included
            // here: it can still exit without notifying (the duplicate guard below),
            // or lose the race to the timeout path, and consuming its delta before the
            // notification is actually handed to iOS would lose the mail for good.
            persistPushStates(work.checks.filter { $0.email == nil }, store: store)
            guard let match, let newest = match.email else {
                // No candidate had genuinely new, unread mail - the push presumably
                // came from a pure status change (marked read, deleted, ...), not
                // from new mail arriving. iOS does not allow complete suppression
                // of an already-delivered alert push; best possible approximation:
                // mute it and immediately remove it from the notification center
                // again. The badge is still set - this is exactly how the number
                // disappears when mail was read on another device.
                //
                // Cleanup runs *after* suppress(), not before: it's the actual
                // notification-center bookkeeping this branch exists for, but it must
                // never delay the response itself past the time budget - matching
                // suppress()'s own removeDeliveredNotifications(withIdentifiers:) call,
                // which already runs after handler(content) for the same reason.
                suppress(badge: work.badge)
                removeStale(work.staleNotificationIds)
                await awaitDeliveryThenRemove()
                return
            }
            let account = match.account
            let content = (bestAttemptContent?.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
            content.title = newest.from?.first?.displayName ?? account.email
            content.subtitle = newest.subject ?? ""
            // Never "Neue Mail" as a last resort: that exact string is the relay's
            // placeholder, and seeing it is the user's signal that the push shouldn't
            // have been sent at all (#6) - a real, genuinely new but empty mail must
            // not be indistinguishable from that.
            content.body = newest.preview ?? newest.subject ?? String(localized: "(Kein Inhalt)")
            // Enables the HTML preview (NotificationContentExtension) on long-press -
            // it loads the full body itself afterward (same changedAccounts lookup).
            content.categoryIdentifier = KeychainStore.mailPreviewCategory
            if let badge = work.badge { content.badge = NSNumber(value: badge) }
            // Tags this notification so it can be found again later - by this same
            // cleanup on a future push, or by the app right after a local mutation
            // (see MessageListModel) - and groups per account, which on its own
            // already reduces clutter when several accounts are notifying at once.
            NotificationTag(emailId: newest.id, account: account).write(to: content)
            content.threadIdentifier = account.key
            // The same mail can reach this point twice: iOS runs a separate extension
            // process per push and doesn't serialize them, so two pushes close
            // together (the relay demonstrably emits more than one per change - see
            // the double delete push reported on #6) can have both instances diff
            // from the same stored baseline and pick the same created mail. Checking
            // what's actually on screen right before responding is the tightest point
            // to catch that; it can't fully close the window - neither could the id
            // set this replaced, which was read a full round trip earlier - but a
            // notification already showing for this exact mail is never one to repeat.
            // Deliberately doesn't persist: the instance that won the race does that.
            if await alreadyNotified(emailId: newest.id, account: account) {
                suppress(badge: work.badge)
                removeStale(work.staleNotificationIds)
                await awaitDeliveryThenRemove()
                return
            }
            // Consume this account's delta only once the notification has genuinely
            // been handed to iOS - `respond` reports false when the timeout path
            // already answered, and advancing the state anyway would retire mail that
            // was never announced. The remaining risk is the mirror image and much
            // milder: if iOS suspends the process between the two statements the write
            // is lost, the mail is reported again next push, and `alreadyNotified`
            // catches it if the first notification is still on screen.
            if respond(with: content) {
                persistPushStates([match], store: store)
            }
            // Cleanup runs afterwards, not before - it's bookkeeping for the *next*
            // push, not something the freshly personalized notification being sent
            // right now depends on, so it must never delay handing that back to iOS
            // (see the "no genuinely new mail" branch above for the same reasoning).
            removeStale(work.staleNotificationIds)
        }
    }

    /// Drops notifications whose mail is no longer unread-and-in-the-inbox (#24).
    private func removeStale(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    /// Whether a notification for this exact mail is already on screen.
    private func alreadyNotified(emailId: String, account: StoredAccount) async -> Bool {
        await UNUserNotificationCenter.current().deliveredNotifications().contains {
            guard let tag = NotificationTag(userInfo: $0.request.content.userInfo) else { return false }
            return tag.emailId == emailId && tag.belongs(to: account)
        }
    }

    /// Writes back the given accounts' fresh `Email` states so the next push diffs
    /// from an accurate baseline (see `JMAPClient.AccountMailCheck`). A check with no
    /// `newState` - its round failed - is skipped, leaving the older state so the
    /// mail it may have missed is still reported as created next time.
    ///
    /// Called with a deliberately partial set at each of its two call sites: which
    /// accounts are safe to advance depends on how far `didReceive` has got, so the
    /// caller decides, not this function. Anything found to have new mail but not
    /// notified about - a runner-up account, only one notification goes out per push -
    /// must keep its old state, or its mail would be dropped permanently.
    ///
    /// Within the one notified account, several mails arriving in the same delta do
    /// collapse into a single notification, since one opaque state token can't be
    /// advanced past some of them and not others - the badge still counts them all,
    /// and they're all sitting in the inbox.
    ///
    /// Touches nothing but these accounts' states, see `KeychainStore.recordPushEmailState`.
    /// Two extension processes writing at the same moment can still lose one of the two
    /// states; that account then diffs from its older baseline on the next push.
    private func persistPushStates(_ checks: [JMAPClient.AccountMailCheck], store: KeychainStore) {
        for check in checks {
            guard let newState = check.newState else { continue }
            store.recordPushEmailState(newState, for: check.account)
        }
    }

    /// `badge: nil` leaves the app icon's current count alone - used when no account
    /// answered, and by the timeout path, which never got far enough to compute a fresh one
    /// and would otherwise have to guess (0 would wrongly clear a legitimately unread count).
    ///
    /// Two things have to be true at once here, and getting either wrong puts the
    /// relay's "Barker" / "Neue Mail" placeholder back on screen - the actual symptom
    /// behind #6, which measurement on-device finally pinned down:
    ///
    /// 1. **The title must not be empty.** Content handed back with an empty title is
    ///    treated by iOS as "the extension didn't modify anything", and the original
    ///    payload is displayed instead. A blank-looking body doesn't help; the title
    ///    is what's checked. Hence the placeholder character rather than "".
    /// 2. **The banner has to be prevented, not emptied.** iOS offers no way to
    ///    withdraw an already-delivered alert push (see the note at the top of this
    ///    file), but `.passive` keeps it from ever becoming one: no banner, no sound,
    ///    no screen wake - it goes straight into the notification list, where the
    ///    removal below (and `removeLingeringSuppressed` on a later push) takes it
    ///    away again. That combination, not an empty content, is what makes a
    ///    status-change push effectively invisible.
    private func suppress(badge: Int?) {
        guard let handler = contentHandler, claimResponse() else { return }
        let content = (bestAttemptContent?.mutableCopy() as? UNMutableNotificationContent)
            ?? UNMutableNotificationContent()
        content.title = "·"
        content.subtitle = ""
        content.body = ""
        content.sound = nil
        content.interruptionLevel = .passive
        content.userInfo["suppressed"] = true
        if let badge { content.badge = NSNumber(value: badge) }
        handler(content)
        // Best-effort immediate attempt. iOS only delivers the notification once the
        // handler returns, so this usually finds nothing to remove yet - the real
        // removal is `awaitDeliveryThenRemove()` on the async paths.
        if let requestIdentifier {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [requestIdentifier])
        }
    }

    /// Waits out the gap between handing content back and iOS actually delivering the
    /// notification, then removes it - the removal inside `suppress` runs before there
    /// is anything to remove, so without this the placeholder stays in the notification
    /// list until some later push happens to sweep it (#58).
    ///
    /// Only called from the async paths, never from `serviceExtensionTimeWillExpire()`:
    /// there the process is already out of time and would most likely be killed
    /// mid-wait, and blocking that path is what the previous attempt got wrong. Purely
    /// best-effort either way - iOS may suspend the extension the moment the handler
    /// returns, which is what `removeLingeringSuppressed` and the app-side sweep are
    /// for.
    private func awaitDeliveryThenRemove() async {
        guard let requestIdentifier else { return }
        try? await Task.sleep(nanoseconds: 400_000_000)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [requestIdentifier])
    }

    /// Clears blank notifications a previous push left behind - see `suppress`, whose
    /// own removal can lose the race against iOS delivering the notification. Costs
    /// nothing on the common push where there are none, and unlike the per-mail
    /// cleanup in `processPush` needs no network at all.
    private func removeLingeringSuppressed() async {
        await UNUserNotificationCenter.current().removeSuppressedNotifications()
    }

    /// Returns whether this call is the one that actually answered - false means the
    /// timeout path got there first, and the caller must not treat its work as
    /// delivered.
    @discardableResult
    private func respond(with content: UNNotificationContent?) -> Bool {
        guard let handler = contentHandler, claimResponse() else { return false }
        handler(content ?? UNMutableNotificationContent())
        return true
    }

    /// Takes the one answer iOS allows - true for exactly one caller. Checking and setting
    /// happen under one lock, so the worker and the timeout path can never both answer, and
    /// the worker never mistakes a lost race for a delivered notification (which would
    /// consume the account's `Email/changes` delta for mail that was never announced).
    private func claimResponse() -> Bool {
        didRespond.withLock { responded in
            defer { responded = true }
            return !responded
        }
    }

    override func serviceExtensionTimeWillExpire() {
        // Time budget exhausted before this extension could tell whether the push
        // even carries new mail. Previously this handed the relay's raw placeholder
        // straight through, which is where the bare "Barker / Neue Mail" the user
        // kept seeing actually came from (#6) - and since most pushes are pure status
        // changes, that placeholder was far more often about mail that had just been
        // read or deleted elsewhere than about anything new. Suppressing instead
        // trades a rare missed notification for never again announcing "Neue Mail"
        // about mail that isn't new; a genuinely new mail suppressed this way is
        // still on the server and surfaces on the next push or app launch, and its
        // unread count still reaches the badge through the app's own refresh.
        workTask?.cancel()
        suppress(badge: nil)
    }
}
