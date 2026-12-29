import Combine
import os
import UIKit
import SwiftUI
import UserNotifications

/// Reference to a mailbox of a particular account (navigation target).
struct MailboxRef: Hashable {
    let accountId: String
    let mailbox: Mailbox
}

/// Navigation target for the combined inbox (#73).
///
/// Carries no payload on purpose: which accounts it covers is decided when the list
/// is built, so it can't go stale against an account added or removed in the meantime.
struct UnifiedInboxRef: Hashable {}

struct MessageReminderNavigation: Hashable {
    let accountId: String
    let mailbox: Mailbox
    let emailId: String
}

@MainActor
final class AppState: ObservableObject {
    enum Phase {
        case loading
        case loggedOut
        case loggedIn
    }

    /// A connected account including its client and loaded mailboxes.
    struct AccountSession: Identifiable {
        let id: String
        var stored: StoredAccount
        let client: JMAPClient
        var mailboxes: [Mailbox] = []

        var email: String { stored.email }
    }

    /// Servers an account's mail server refers to, which may only get the password once
    /// the user agrees (see `JMAPClient.unapprovedOrigins`).
    struct OriginApprovalRequest: Equatable {
        let accountId: String
        let origins: [CredentialOrigin]
    }

    /// Weak reference for the AppDelegate (APNs callbacks run outside of SwiftUI).
    static private(set) weak var shared: AppState?

    @Published var phase: Phase = .loading
    @Published var accounts: [AccountSession] = []
    @Published var lastRefresh: Date?
    @Published var navPath = NavigationPath()
    @Published var splitReminderNavigation: MessageReminderNavigation?
    /// Compose windows on screen. Navigating elsewhere takes down the view that presents
    /// one, and with it the text - see `openPendingMessageReminder`.
    @Published var openComposers: Set<UUID> = []
    /// Compose windows that were open when the app ended, waiting to be opened again.
    @Published private(set) var restorableDrafts: [RestoredCompose] = []
    /// Whether the next one can be opened. Never on top of a mail the user has started since.
    var canRestoreDraft: Bool { !restorableDrafts.isEmpty && openComposers.isEmpty }
    /// Connection status, mirrored from NetworkMonitor - views use this to show
    /// "Offline" instead of a network error.
    @Published var isOnline = true
    /// Number of offline changes not yet replayed to the server (see MailStore.outbox).
    @Published var pendingOutboxCount = 0
    /// Cross-account moves (#11) whose copy already exists in the target account but
    /// whose source side hasn't been removed yet - see
    /// `SyncEngine.applyCopyToAccount`. A subset of `pendingOutboxCount`, called out on
    /// its own in `refreshStatus` because "waiting to send" and "temporarily exists
    /// twice" aren't the same thing to a user.
    @Published var duplicateMailCount = 0
    @Published var reminderNavigationError: String?
    /// The last action a shake can take back, or nil when there is nothing to undo
    /// (see UndoableAction). Only the most recent one is kept.
    @Published private(set) var undoableAction: UndoableAction?
    @Published var undoError: String?
    @Published private(set) var pushRelay: PushRelaySettings
    @Published private(set) var isChangingPushRelay = false
    @Published private(set) var originApprovalRequest: OriginApprovalRequest?

    private var identities: [String: [Identity]] = [:]
    private let keychain = KeychainStore(accessGroup: KeychainStore.sharedAccessGroup)
    /// False while the DEBUG automatic login (`-jmapHost …`) drives the app: it starts
    /// from an empty `accounts` instead of the stored list, so persisting would replace
    /// the real, iCloud-synced account list with the test account on every device.
    /// Decided at launch rather than in `bootstrap()`, because a `persist()` can fire
    /// before bootstrap gets there (#104).
    /// Never while hosting unit tests either: their accounts are made up, and a signed
    /// test run would otherwise write them over the real list.
    private let persistsAccounts: Bool = {
        guard !AppRuntime.isHostingTests else { return false }
        #if DEBUG
        return !ProcessInfo.processInfo.arguments.contains("-jmapHost")
        #else
        return true
        #endif
    }()
    private var didBootstrap = false
    /// The account list as last read from or written to the Keychain (see `AccountListMerge`).
    private var savedAccounts: [StoredAccount] = []
    /// Whether `accounts` has its mailboxes from the cache. Before that, a mail's mailbox
    /// can't be told from one that no longer exists.
    private var hasLoadedMailboxes = false
    /// Origins the user was already asked about since launch, per account - declined ones
    /// don't come up again with every refresh, but stay available in the account's settings.
    private var askedOrigins: [String: Set<CredentialOrigin>] = [:]
    private var liveUpdateTasks: [String: Task<Void, Never>] = [:]
    private var liveUpdatesActive = false
    private var lastDeviceToken: String?
    private var refreshTask: Task<Void, Never>?
    private var ensurePushTask: Task<Void, Never>?
    private let pushRegistrations: PushRegistrationStore
    private let store = MailStore.shared
    private let sync = SyncEngine.shared

    /// The parameters are for tests; the app uses the saved relay and the standard store.
    init(pushRelay: PushRelaySettings? = nil, pushRegistrations: PushRegistrationStore = .standard) {
        self.pushRelay = pushRelay ?? (AppRuntime.isHostingTests ? .disabled : PushRelaySettings.load())
        self.pushRegistrations = pushRegistrations
        AppState.shared = self
        let monitor = NetworkMonitor.shared
        isOnline = monitor.isOnline
        monitor.$isOnline.assign(to: &$isOnline)
        monitor.onReconnect = { [weak self] in
            // Network is back: first send off the changes made offline,
            // then pull in the server state - otherwise the sync would overwrite them
            // again with the old server state.
            Task { [weak self] in
                await self?.flushOutbox()
                await self?.refreshMailboxes(includingLatestChanges: true)
                // Registering or renewing may have failed for lack of a connection.
                self?.renewPushSubscriptionsIfNeeded()
            }
        }
        monitor.start()
    }

    /// Canonical definition now lives on `KeychainStore` (see #1) - it needs the same identity
    /// to link an account's synced fields to its separate local-device Keychain item.
    #if DEBUG
    /// Attached by the automatic test sends, so they cover the attachment path too.
    private static let debugAttachment: JMAPClient.OutgoingAttachment = {
        let data = Data("Anhang aus dem automatischen Testversand.\n".utf8)
        return .init(name: "Testanhang Übersicht.txt", type: "text/plain", size: data.count, content: .data(data))
    }()
    #endif

    private static func accountKey(host: String, email: String) -> String {
        KeychainStore.accountKey(host: host, email: email)
    }

    // MARK: - Lifecycle

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true

        #if DEBUG
        // Automatic login for UI tests:
        // -jmapHost 127.0.0.1:8099 -jmapEmail x -jmapPass y [-jmapHost2 … -jmapEmail2 … -jmapPass2 …]
        // These accounts live in memory only and are never written to the Keychain
        // (see `persistsAccounts`).
        let args = ProcessInfo.processInfo.arguments
        if let host = value(after: "-jmapHost", in: args),
           let email = value(after: "-jmapEmail", in: args),
           let pass = value(after: "-jmapPass", in: args) {
            do {
                try await addAccount(host: host, email: email, password: pass)
                if let host2 = value(after: "-jmapHost2", in: args),
                   let email2 = value(after: "-jmapEmail2", in: args),
                   let pass2 = value(after: "-jmapPass2", in: args) {
                    try? await addAccount(host: host2, email: email2, password: pass2)
                }
                await loadRestorableDrafts()
                if args.contains("-autoSendTest"), let session = accounts.first {
                    let identity = try await identity(accountId: session.id)
                    let mail = JMAPClient.OutgoingMail(
                        to: [EmailAddress(name: "Anna Schmidt", email: "anna.schmidt@beispielpost.de")],
                        subject: "Automatischer Testversand",
                        body: "Diese Mail wurde von Barker über JMAP verschickt.",
                        attachments: [Self.debugAttachment]
                    )
                    try await session.client.send(
                        mail,
                        identity: identity,
                        draftsMailboxId: mailbox(role: "drafts", accountId: session.id)?.id ?? "",
                        sentMailboxId: mailbox(role: "sent", accountId: session.id)?.id ?? ""
                    )
                    Logger.accounts.debug("Testversand erfolgreich")
                    await refreshMailboxes()
                }
                if args.contains("-autoSendSignedTest"), let session = accounts.first,
                   let p12Path = value(after: "-p12Path", in: args),
                   let p12Pass = value(after: "-p12Pass", in: args) {
                    let p12Data = try Data(contentsOf: URL(fileURLWithPath: p12Path))
                    try importSMIMECert(accountId: session.id, p12Data: p12Data, passphrase: p12Pass)
                    Logger.smime.debug("S/MIME-Zertifikat importiert: \(self.smimeCert(accountId: session.id)?.commonName ?? "?", privacy: .private)")
                    let identity = try await identity(accountId: session.id)
                    let mail = JMAPClient.OutgoingMail(
                        to: [EmailAddress(name: "Anna Schmidt", email: "anna.schmidt@beispielpost.de")],
                        subject: "Signierter Testversand mit Umlauten äöüß",
                        body: "Diese Mail wurde signiert von Barker über JMAP verschickt.\n\nGrüße",
                        attachments: [Self.debugAttachment]
                    )
                    guard let cert = smimeCert(accountId: session.id) else {
                        throw JMAPError.invalid(String(localized: "Zertifikat nicht gefunden"))
                    }
                    try await session.client.sendSigned(
                        mail, identity: identity, cert: cert,
                        draftsMailboxId: mailbox(role: "drafts", accountId: session.id)?.id ?? "",
                        sentMailboxId: mailbox(role: "sent", accountId: session.id)?.id ?? ""
                    )
                    Logger.accounts.debug("Signierter Testversand erfolgreich")
                    await refreshMailboxes()
                }
                return
            } catch {
                Logger.accounts.error("Debug-Login/Test fehlgeschlagen: \(String(describing: error), privacy: .private)")
                phase = .loggedOut
                return
            }
        }
        #endif

        // Sorted by `sortOrder` (see ManageAccountsView) - legacy accounts without a value
        // (nil) fall back to Int.max and thereby keep their previous load order
        // relative to each other (Array.sorted is stable).
        let stored = keychain.loadAccounts().sorted { ($0.sortOrder ?? Int.max) < ($1.sortOrder ?? Int.max) }
        // Before the guard: the push relay can be configured without any account.
        keychain.isolateSecrets(accountIds: stored.map(\.key))
        savedAccounts = stored
        guard !stored.isEmpty else {
            phase = .loggedOut
            await finishPendingRemovals()
            return
        }
        accounts = stored.map { account in
            AccountSession(
                id: Self.accountKey(host: account.host, email: account.email),
                stored: account,
                client: JMAPClient(account: account)
            )
        }
        phase = .loggedIn
        // Accounts removed on another device, see `markAbandonedAccounts`.
        try? await store.markAbandonedAccounts(configured: Set(accounts.map(\.id)))
        await finishPendingRemovals()
        // Local state first: the mailbox list is available immediately, even without network.
        // The network sync below then updates it.
        await loadMailboxesFromStore()
        hasLoadedMailboxes = true
        // The app can become active before the accounts are loaded.
        if liveUpdatesActive { startLiveUpdates() }
        // Not only after the sync, which takes minutes on a bad connection and would then
        // pull the user away from whatever they are reading by that time.
        Task {
            await loadRestorableDrafts()
            await openPendingMessageReminder()
        }
        await updateOutboxCount()
        await refreshMailboxes()
        // accountId is only known after the implicit connect() in refreshMailboxes() -
        // it's used to map incoming pushes (changedAccounts) to a local account, see
        // NotificationServiceExtension.
        // Not just filling in, but also correcting: for accounts that were created before the fix
        // in `JMAPClient.mailAccountId(in:login:)`, this held a wrong, foreign accountId
        // (on a Stalwart server, simply "a" for four accounts). That would otherwise stay in
        // the Keychain forever and would keep mapping incoming pushes to the
        // wrong account (see JMAPClient.candidateAccounts).
        var accountIdsChanged = false
        for index in accounts.indices {
            let current = accounts[index].client.accountId
            guard !current.isEmpty, accounts[index].stored.accountId != current else { continue }
            if let previous = accounts[index].stored.accountId {
                Logger.accounts.notice("accountId für \(self.accounts[index].email, privacy: .private) korrigiert: \(previous, privacy: .private) -> \(current, privacy: .private)")
            }
            accounts[index].stored.accountId = current
            accountIdsChanged = true
        }
        // Normalize sortOrder to gapless indices, so later addAccount() calls
        // can reliably append to the end.
        var sortOrderChanged = false
        for index in accounts.indices where accounts[index].stored.sortOrder != index {
            accounts[index].stored.sortOrder = index
            sortOrderChanged = true
        }
        if accountIdsChanged || sortOrderChanged { persist() }
        await retryUnconfirmedPushSubscriptions()
        await ensurePushSubscriptions()
    }

    private func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }

    // MARK: - Account Management

    /// Throws `JMAPError.unapprovedOrigins` when the server refers to others that aren't
    /// in `approvedOrigins` - the caller asks the user and tries again with them.
    func addAccount(
        host: String, email: String, password: String, approvedOrigins: Set<CredentialOrigin> = []
    ) async throws {
        let client = JMAPClient(host: host, email: email, password: password, approvedOrigins: approvedOrigins)
        try await client.connect()
        let unapproved = client.unapprovedOrigins
        guard unapproved.isEmpty else { throw JMAPError.unapprovedOrigins(unapproved) }
        let boxes = Self.ordered(try await client.fetchMailboxes())
        let key = Self.accountKey(host: client.host, email: client.email)
        // Cancelled while signing in: the account must not turn up afterwards.
        try Task.checkCancellation()
        // Before the account is listed: its old data has to be gone before new data arrives.
        try await store.readmit(account: key)
        guard !accounts.contains(where: { $0.id == key }) else {
            throw JMAPError.invalid(String(localized: "Dieses Konto ist bereits eingerichtet."))
        }
        var session = AccountSession(
            id: key,
            stored: StoredAccount(
                host: client.host, email: client.email, password: password,
                accountId: client.accountId.isEmpty ? nil : client.accountId,
                inboxMailboxId: boxes.first(where: { $0.role == "inbox" })?.id,
                sortOrder: accounts.count,
                approvedOrigins: approvedOrigins.isEmpty ? nil : approvedOrigins.map(\.description).sorted()
            ),
            client: client
        )
        session.mailboxes = boxes
        accounts.append(session)
        hasLoadedMailboxes = true
        persist()
        try? await store.replaceMailboxes(boxes, account: key)
        lastRefresh = Date()
        phase = .loggedIn
        if liveUpdatesActive { startLiveUpdates() }
        await ensurePushSubscriptions()
    }

    func removeAccount(id: String) {
        // First, so that the data is deleted even if the app ends at any point after this.
        store.beginRemoval(account: id)
        let removed = accounts.first(where: { $0.id == id })
        accounts.removeAll { $0.id == id }
        if let removed {
            // Only after removing from `accounts`, so releaseRelaySubscription() only
            // unsubscribes the registration if no other account is using it anymore.
            Task { [weak self, pushRelay] in
                if let subId = removed.stored.pushSubscriptionId {
                    try? await removed.client.destroyPushSubscription(id: subId)
                }
                await self?.releaseRelaySubscription(removed.stored.pushRelaySubscriptionId, using: pushRelay)
            }
        }
        restorableDrafts.removeAll { $0.draft.accountId == id || $0.draft.senderAccountId == id }
        // Its cache refuses writes from here on, so there is nothing left to take back.
        if undoableAction?.keys.contains(where: { $0.accountId == id }) == true { undoableAction = nil }
        identities[id] = nil
        askedOrigins[id] = nil
        if originApprovalRequest?.accountId == id { originApprovalRequest = nil }
        // The certificate's private key and passphrase belong to the account - they must
        // not stay behind, nor quietly come back when the same account is added again.
        keychain.deleteSMIMECert(accountId: id)
        forgetPushRegistration(accountId: id)
        liveUpdateTasks[id]?.cancel()
        liveUpdateTasks[id] = nil
        Task { [store] in
            await MessageReminderStore.shared.removeAll(accountId: id)
            await UNUserNotificationCenter.current().removeDeliveredNotifications(ofAccount: id)
            // Without any account left no refresh would ever take its unread mails off.
            await updateAppBadge()
            do {
                try await store.finishRemoval(account: id)
            } catch {
                // Stays marked - tried again by `housekeeping()` and at the next launch.
                Logger.accounts.error("Maildaten des entfernten Kontos noch nicht gelöscht: \(String(describing: error), privacy: .private)")
            }
        }
        for index in accounts.indices { accounts[index].stored.sortOrder = index }
        persist(removing: id)
        if accounts.isEmpty {
            navPath = NavigationPath()
            phase = .loggedOut
        }
    }

    /// Allows or forbids sending an account's password to `origins`, besides its own server.
    func setOrigins(_ origins: [CredentialOrigin], approved: Bool, accountId: String) {
        guard let index = accounts.firstIndex(where: { $0.id == accountId }) else { return }
        var allowed = accounts[index].stored.approvedCredentialOrigins
        if approved { allowed.formUnion(origins) } else { allowed.subtract(origins) }
        // A decision made by hand is not followed by the question about it.
        askedOrigins[accountId, default: []].formUnion(origins)
        accounts[index].client.setApprovedOrigins(allowed)
        accounts[index].stored.approvedOrigins = allowed.isEmpty ? nil : allowed.map(\.description).sorted()
        persist()
        if approved { Task { await refreshMailboxes(includingLatestChanges: true) } }
    }

    func answerOriginApproval(_ request: OriginApprovalRequest, approved: Bool) {
        originApprovalRequest = nil
        if approved { setOrigins(request.origins, approved: true, accountId: request.accountId) }
    }

    /// Asks about the next account that can't reach part of its server's addresses.
    private func askForOriginApproval() {
        guard originApprovalRequest == nil else { return }
        for session in accounts {
            let origins = session.client.unapprovedOrigins
            guard !askedOrigins[session.id, default: []].isSuperset(of: origins) else { continue }
            askedOrigins[session.id, default: []].formUnion(origins)
            originApprovalRequest = OriginApprovalRequest(accountId: session.id, origins: origins)
            return
        }
    }

    /// Manual reordering of the account list by dragging (see ManageAccountsView, `.onMove`).
    func moveAccounts(fromOffsets: IndexSet, toOffset: Int) {
        accounts.move(fromOffsets: fromOffsets, toOffset: toOffset)
        for index in accounts.indices { accounts[index].stored.sortOrder = index }
        persist()
    }

    /// Deletes what is left of removed accounts because the app ended before, or because
    /// deleting it failed.
    private func finishPendingRemovals() async {
        for id in store.pendingRemovals() {
            await MessageReminderStore.shared.removeAll(accountId: id)
        }
        await store.finishPendingRemovals(configured: Set(accounts.map(\.id)))
    }

    /// `KeychainStore.saveAccounts` replaces the synced Keychain item wholesale, so
    /// writing a *shorter* list than what's already stored quietly deletes real
    /// accounts - and since that item is `kSecAttrSynchronizable`, the loss reaches
    /// every one of the user's other devices before anyone notices. That happened
    /// for real once: a stray `persist()` call while `accounts` briefly held an
    /// incomplete/test state overwrote a real, five-account list with it.
    ///
    /// `removedKey` is the one intentional exception, for `removeAccount(id:)`, and only
    /// covers that account. What other devices changed in the meantime is kept, see
    /// `AccountListMerge`.
    private func persist(removing removedKey: String? = nil) {
        guard persistsAccounts else { return }
        adoptPushConfirmations()
        let stored = keychain.loadAccounts()
        guard let merge = AccountListMerge(
            memory: accounts.map(\.stored), base: savedAccounts, stored: stored, removing: removedKey
        ) else {
            Logger.accounts.fault("persist() abgebrochen: \(self.accounts.count) Konten im Speicher, \(stored.count) im Schlüsselbund - sieht nach einem unvollständigen Zustand statt einer echten Entfernung aus. Falls ein Konto absichtlich entfernt wurde, muss das über removeAccount(id:) laufen.")
            return
        }
        for account in merge.accounts {
            guard let index = accounts.firstIndex(where: { $0.stored.key == account.key }),
                  accounts[index].stored != account else { continue }
            accounts[index].stored = account
            accounts[index].client.setApprovedOrigins(account.approvedCredentialOrigins)
        }
        keychain.saveAccounts(merge.accounts)
        savedAccounts = merge.base
    }

    /// The notification service extension confirms a PushSubscription without the app
    /// noticing. Its result is taken over before the app writes or judges its own copy,
    /// which would otherwise turn a confirmed subscription back into a pending one and
    /// replace it after the grace period, again and again while the app stays in memory.
    private func adoptPushConfirmations() {
        guard persistsAccounts, accounts.contains(where: { $0.stored.pushSubscriptionPendingSince != nil }) else { return }
        for saved in keychain.loadAccounts() where saved.pushSubscriptionPendingSince == nil {
            let key = Self.accountKey(host: saved.host, email: saved.email)
            guard let id = saved.pushSubscriptionId,
                  let index = accounts.firstIndex(where: { $0.id == key }),
                  accounts[index].stored.pushSubscriptionId == id else { continue }
            accounts[index].stored.pushSubscriptionPendingSince = nil
        }
    }

    // MARK: - Push (PushSubscription + APNs, see Push/)

    func updatePushRelay(address: String, token: String) async throws {
        let next = try PushRelaySettings(address: address, token: token)
        guard next != pushRelay, !isChangingPushRelay else { return }
        isChangingPushRelay = true
        defer { isChangingPushRelay = false }
        await ensurePushTask?.value
        try next.save()
        let previous = pushRelay
        pushRelay = next

        if previous.url != next.url {
            let oldAccounts = accounts
            var relayIds: Set<String> = []
            for session in oldAccounts {
                if let id = session.stored.pushRelaySubscriptionId { relayIds.insert(id) }
                if let id = session.stored.pushSubscriptionId {
                    _ = forgetPushSubscription(accountId: session.id, ifStill: id)
                }
            }
            persist()
            await withTaskGroup(of: Void.self) { group in
                for id in relayIds {
                    group.addTask { await PushRelayService(settings: previous).unsubscribe(subscriptionId: id) }
                }
                for session in oldAccounts {
                    guard let id = session.stored.pushSubscriptionId else { continue }
                    group.addTask { try? await session.client.destroyPushSubscription(id: id) }
                }
            }
        }

        if next.url != nil {
            AppDelegate.requestPushRegistration()
            Task { await ensurePushSubscriptions() }
        }
    }

    /// After successful APNs registration: fetches a web push URL from the relay and
    /// registers it with every account that has notifications enabled, as a
    /// JMAP PushSubscription (RFC 8620 §7.2) - independent of the respective mail server.
    func registerPush(deviceToken: String) async {
        lastDeviceToken = deviceToken
        await ensurePushSubscriptions()
    }

    /// Registers all accounts that don't have a working PushSubscription, provided the device
    /// token is already known: none yet, one for an earlier device token, or one whose relay
    /// registration is gone. The mail server can't tell the latter two from a working one
    /// and would keep renewing them. Called both after APNs registration (accounts may not be
    /// loaded yet) and after bootstrap() (device token may already be there) - the device
    /// token from didRegisterForRemoteNotificationsWithDeviceToken and the loading of accounts
    /// from the Keychain run independently of each other and in arbitrary order.
    /// Single-flight like with `refreshMailboxes()`: the method is triggered from three
    /// independent directions (bootstrap(), the APNs callback registerPush(deviceToken:), and
    /// the scenePhase hook renewPushSubscriptionsIfNeeded()), which can easily run
    /// simultaneously at startup. Without this lock, two runs would see the same
    /// accounts as "has no subscription yet", each create one - and the second
    /// would overwrite the remembered id of the first. `pruneServerPushSubscriptions()` would
    /// then discard the first as orphaned, of all things the one for which the server already
    /// had a PushVerification in flight. Its code then no longer matched any known
    /// subscription ("no account accepted the code for b"), the handshake never
    /// reached completion, and there was permanently no push (observed 28.08.2026).
    ///
    /// A run already under way may have started before the account or device token this
    /// call is about, so one more follows it - shared by everyone who waited.
    private func ensurePushSubscriptions() async {
        if let running = ensurePushTask {
            await running.value
            if let next = ensurePushTask {
                await next.value
                return
            }
        }
        guard !isChangingPushRelay, pushRelay.url != nil else { return }
        let task = Task {
            defer { ensurePushTask = nil }
            await performEnsurePushSubscriptions()
        }
        ensurePushTask = task
        await task.value
    }

    private func performEnsurePushSubscriptions() async {
        guard let token = lastDeviceToken else { return }
        let relay = pushRelay
        let service = PushRelayService(settings: relay)
        let environment = PushConfig.apnsEnvironment
        let registrations: [String: PushRegistration]
        do {
            registrations = try pushRegistrations.load()
        } catch {
            Logger.push.error("Push-Registrierungen nicht lesbar: \(String(describing: error), privacy: .private)")
            return
        }

        let enabled = accounts.filter { $0.stored.notificationsEnabled ?? true }
        var pending = Set(enabled.filter {
            PushRegistration.isOutdated(
                registrations[$0.id], account: $0.stored, deviceToken: token, apnsEnvironment: environment
            )
        }.map(\.id))
        let relayIds = Set(enabled.filter { !pending.contains($0.id) }.compactMap(\.stored.pushRelaySubscriptionId))
        for relayId in relayIds {
            guard await service.isRegistered(subscriptionId: relayId, deviceToken: token) == false else { continue }
            Logger.push.notice("Push-Relay kennt die Registrierung nicht mehr, lege neue an")
            pending.formUnion(enabled.filter { $0.stored.pushRelaySubscriptionId == relayId }.map(\.id))
        }

        guard !pending.isEmpty,
              let subscription = try? await service.subscribe(deviceToken: token, apnsEnvironment: environment)
        else { return }
        var replacedRelayIds: Set<String> = []
        for session in enabled where pending.contains(session.id) {
            // Without a completed registration of this installation, the old ids may have
            // come from another device's backup, and that device still depends on them.
            let isOwn = registrations[session.id]?.deviceToken != nil
            let replaced = await registerPushSubscription(
                accountId: session.id, replacing: session.stored.pushSubscriptionId, isOwn: isOwn,
                url: subscription.url, relayId: subscription.subscriptionId,
                deviceToken: token, apnsEnvironment: environment
            )
            guard let replaced else { continue }
            var mayRelease = isOwn
            if !mayRelease {
                mayRelease = await service.isRegistered(subscriptionId: replaced, deviceToken: token) == true
            }
            if mayRelease { replacedRelayIds.insert(replaced) }
        }
        for relayId in replacedRelayIds.union([subscription.subscriptionId]) {
            await releaseRelaySubscription(relayId, using: relay)
        }
        await pruneServerPushSubscriptions()
    }

    // Every push step below awaits the mail server between reading an account and
    // writing it back. While it is suspended, `removeAccount`/`moveAccounts` can run on
    // the main actor and shift or shrink `accounts` - an index taken before the request
    // would then point at another account, or past the end. So each step keeps the
    // account's id and looks the account up again after every `await`.

    /// Creates a subscription for the account in place of `oldId` (nil: it has none). The
    /// old one is only given up once the new one exists, so a mail server that is
    /// unreachable right now doesn't cost a subscription that may still work. If it isn't
    /// known to be this installation's (`isOwn`), destroying it is left to
    /// `pruneServerPushSubscriptions()`, which goes by its `deviceClientId`. Returns the
    /// relay registration the old one used, to be released by the caller.
    private func registerPushSubscription(
        accountId: String, replacing oldId: String?, isOwn: Bool, url: String, relayId: String,
        deviceToken: String, apnsEnvironment: String
    ) async -> String? {
        guard let session = account(id: accountId),
              session.stored.notificationsEnabled ?? true,
              session.stored.pushSubscriptionId == oldId else { return nil }
        let result: (id: String, expires: Date?)
        do {
            result = try await session.client.createPushSubscription(
                deviceClientId: try deviceClientId(for: accountId), url: url, types: ["Email"]
            )
        } catch {
            Logger.push.error("PushSubscription anlegen fehlgeschlagen für \(session.email, privacy: .private): \(String(describing: error), privacy: .private)")
            return nil
        }
        guard let index = accounts.firstIndex(where: { $0.id == accountId }),
              accounts[index].stored.notificationsEnabled ?? true,
              accounts[index].stored.pushSubscriptionId == oldId else {
            // Removed, switched off or subscribed another way while this was out - the
            // new subscription has no owner and must not keep pushing to the relay.
            try? await session.client.destroyPushSubscription(id: result.id)
            return nil
        }
        let oldRelayId = accounts[index].stored.pushRelaySubscriptionId
        accounts[index].stored.pushSubscriptionId = result.id
        accounts[index].stored.pushSubscriptionExpires = result.expires
        accounts[index].stored.pushSubscriptionPendingSince = Date()
        accounts[index].stored.pushRelaySubscriptionId = relayId
        // Right away, not after the remaining accounts: the extension looks the id up here
        // as soon as the verification push arrives.
        persist()
        rememberPushRegistration(accountId: accountId, deviceToken: deviceToken, apnsEnvironment: apnsEnvironment)
        Logger.push.notice("PushSubscription angelegt: \(result.id, privacy: .private) für \(session.email, privacy: .private) (\(apnsEnvironment))")
        if isOwn, let oldId, oldId != result.id {
            try? await session.client.destroyPushSubscription(id: oldId)
        }
        return oldRelayId
    }

    /// Forgets the account's push subscription - but only if it is still `subscriptionId`:
    /// one created while the caller was awaiting the server stays. Returns whether it was
    /// forgotten, and the relay registration it used (to be released by the caller).
    private func forgetPushSubscription(
        accountId: String, ifStill subscriptionId: String
    ) -> (forgotten: Bool, relayId: String?) {
        guard let index = accounts.firstIndex(where: { $0.id == accountId }),
              accounts[index].stored.pushSubscriptionId == subscriptionId else { return (false, nil) }
        let relayId = accounts[index].stored.pushRelaySubscriptionId
        accounts[index].stored.pushSubscriptionId = nil
        accounts[index].stored.pushSubscriptionExpires = nil
        accounts[index].stored.pushSubscriptionPendingSince = nil
        accounts[index].stored.pushRelaySubscriptionId = nil
        return (true, relayId)
    }

    /// `deviceClientId` tells this installation's subscriptions apart from those of other
    /// devices on the same account, so the cleanup below leaves theirs alone. RFC 8620
    /// §7.2.1 forbids an unobfuscated device id in it; this one is random per account.
    /// Saved before it is first used - a subscription under an id that was lost again
    /// could not be cleaned up.
    private func deviceClientId(for accountKey: String) throws -> String {
        var registrations = try pushRegistrations.load()
        if let known = registrations[accountKey] { return known.deviceClientId }
        let created = PushRegistration()
        registrations[accountKey] = created
        try pushRegistrations.save(registrations)
        return created.deviceClientId
    }

    /// Ids earlier versions registered under: the account key alone, later with the raw
    /// `identifierForVendor`. Only compared with what the server lists, never sent.
    private static func legacyDeviceClientIds(for accountKey: String) -> [String] {
        [accountKey] + (UIDevice.current.identifierForVendor.map { ["\(accountKey)|\($0.uuidString)"] } ?? [])
    }

    private func rememberPushRegistration(accountId: String, deviceToken: String, apnsEnvironment: String) {
        do {
            var registrations = try pushRegistrations.load()
            registrations[accountId]?.deviceToken = deviceToken
            registrations[accountId]?.apnsEnvironment = apnsEnvironment
            try pushRegistrations.save(registrations)
        } catch {
            Logger.push.error("Push-Registrierung nicht gespeichert: \(String(describing: error), privacy: .private)")
        }
    }

    private func forgetPushRegistration(accountId: String) {
        guard var registrations = try? pushRegistrations.load(),
              registrations.removeValue(forKey: accountId) != nil else { return }
        try? pushRegistrations.save(registrations)
    }

    /// Cleans up our own, no-longer-used PushSubscriptions on the server side.
    /// Without this, orphaned subscriptions stick around forever: the mail server then
    /// keeps trying indefinitely to verify them, or to push to dead relay endpoints
    /// (hundreds can accumulate this way). Only subscriptions with
    /// *our* deviceClientId are touched, other devices remain untouched. If the server
    /// doesn't support `PushSubscription/get`, nothing happens.
    private func pruneServerPushSubscriptions() async {
        for session in accounts {
            let known = (try? pushRegistrations.load())?[session.id]?.deviceClientId
            let ours = Self.legacyDeviceClientIds(for: session.id) + (known.map { [$0] } ?? [])
            guard let existing = try? await session.client.fetchPushSubscriptions(),
                  // Read after the request: the account may be gone, or hold a newer id.
                  let current = account(id: session.id) else { continue }
            let keep = current.stored.pushSubscriptionId
            for subscription in existing
            where subscription.deviceClientId.map(ours.contains) == true && subscription.id != keep {
                Logger.push.notice("verwaiste PushSubscription \(subscription.id, privacy: .private) verworfen (\(session.email, privacy: .private))")
                try? await session.client.destroyPushSubscription(id: subscription.id)
            }
        }
    }

    /// Unsubscribes a relay registration as soon as no account is using it anymore.
    /// Several accounts share the same registration (one device token, one endpoint) -
    /// hence the check first, otherwise the push would be taken away from the other accounts.
    private func releaseRelaySubscription(_ relayId: String?, using relay: PushRelaySettings) async {
        guard let relayId,
              relay.url != pushRelay.url || !accounts.contains(where: { $0.stored.pushRelaySubscriptionId == relayId })
        else { return }
        await PushRelayService(settings: relay).unsubscribe(subscriptionId: relayId)
    }

    /// The PushVerification handshake (RFC 8620 §7.2.2) has been running over the reliable
    /// alert-push path since 2026-08-29 (see NotificationServiceExtension), but even so,
    /// Apple's delivery is itself only best-effort, not guaranteed. If a freshly created
    /// subscription remains unconfirmed for too long, the push was probably lost, or the
    /// relay/server was briefly disrupted: the subscription then stays inactive forever and
    /// the server never sends a real alert push for new mail again. It is therefore
    /// discarded, so `ensurePushSubscriptions()` creates a new one (retry).
    ///
    /// The grace period was originally 2 minutes - far too short. The server doesn't
    /// necessarily send the verification right away, but in batches; on 28.08.2026 the
    /// relay log showed the app creating subscriptions every two minutes and discarding
    /// them again, while Stalwart was still verifying the previous generation - the
    /// handshake could thus never reach completion. 10 minutes gives it time while still
    /// preserving the self-healing for an actually lost push.
    private static let pushVerificationGracePeriod: TimeInterval = 10 * 60

    @discardableResult
    private func retryUnconfirmedPushSubscriptions() async -> Bool {
        guard !isChangingPushRelay, pushRelay.url != nil else { return false }
        adoptPushConfirmations()
        let relay = pushRelay
        var changed = false
        for session in accounts {
            guard let pendingSince = session.stored.pushSubscriptionPendingSince,
                  Date().timeIntervalSince(pendingSince) > Self.pushVerificationGracePeriod,
                  let subId = session.stored.pushSubscriptionId else { continue }
            Logger.push.notice("PushSubscription \(subId, privacy: .private) unbestätigt seit \(Int(Date().timeIntervalSince(pendingSince) / 60)) Min, lege neue an für \(session.email, privacy: .private)")
            try? await session.client.destroyPushSubscription(id: subId)
            let (forgotten, relayId) = forgetPushSubscription(accountId: session.id, ifStill: subId)
            guard forgotten else { continue }
            await releaseRelaySubscription(relayId, using: relay)
            changed = true
        }
        if changed { persist() }
        return changed
    }

    /// Remembers per account whether the mailbox section in MailboxListView is collapsed.
    func setMailboxSectionCollapsed(_ collapsed: Bool, accountId: String) {
        guard let index = accounts.firstIndex(where: { $0.id == accountId }) else { return }
        accounts[index].stored.mailboxSectionCollapsed = collapsed
        persist()
    }

    /// Mailboxes whose children are folded away, for one account (#4).
    func collapsedMailboxIds(accountId: String) -> Set<String> {
        Set(account(id: accountId)?.stored.collapsedMailboxIds ?? [])
    }

    func setMailboxCollapsed(_ collapsed: Bool, mailboxId: String, accountId: String) {
        guard let index = accounts.firstIndex(where: { $0.id == accountId }) else { return }
        var ids = Set(accounts[index].stored.collapsedMailboxIds ?? [])
        if collapsed { ids.insert(mailboxId) } else { ids.remove(mailboxId) }
        // Sorted, so the encoded form is stable: `saveAccounts` skips the write - and with
        // it the iCloud Keychain sync - when the bytes are unchanged, which a Set's
        // arbitrary order would defeat.
        accounts[index].stored.collapsedMailboxIds = ids.sorted()
        persist()
    }

    /// On/off switch per account (see ManageAccountsView).
    func setNotifications(enabled: Bool, accountId: String) async {
        guard let index = accounts.firstIndex(where: { $0.id == accountId }) else { return }
        accounts[index].stored.notificationsEnabled = enabled
        // Before the server is asked: the extension goes by the saved setting, and the app
        // may be ended while the request is out.
        persist()
        await updateAppBadge()
        guard let session = account(id: accountId) else { return }
        let relay = pushRelay
        if !enabled, let subId = session.stored.pushSubscriptionId {
            try? await session.client.destroyPushSubscription(id: subId)
            let (forgotten, relayId) = forgetPushSubscription(accountId: accountId, ifStill: subId)
            if forgotten { await releaseRelaySubscription(relayId, using: relay) }
        }
        persist()
        // Asked again rather than going by `enabled`: switched back on while the old
        // subscription was being destroyed, the account now has none.
        if account(id: accountId)?.stored.notificationsEnabled ?? false { await ensurePushSubscriptions() }
    }

    /// Coupled to the scenePhase hook: renews subscriptions that are about to expire.
    /// If the server refuses the renewal (e.g. because the subscription has already
    /// expired/been deleted server-side), the dead id is discarded and a new one is
    /// immediately created via `ensurePushSubscriptions()` - otherwise the account would
    /// silently stay stuck without push forever. A server that merely can't be reached is no
    /// reason for that: the subscription may still be valid, and the next call tries again.
    /// `ensurePushSubscriptions()` runs in any case, since only it notices a relay that no
    /// longer knows this device.
    @discardableResult
    func renewPushSubscriptionsIfNeeded() -> Task<Void, Never> {
        Task {
            guard !isChangingPushRelay, pushRelay.url != nil else { return }
            let relay = pushRelay
            await retryUnconfirmedPushSubscriptions()
            for session in accounts {
                guard let subId = session.stored.pushSubscriptionId else { continue }
                let expires = session.stored.pushSubscriptionExpires
                if let expires, expires.timeIntervalSinceNow > 24 * 60 * 60 { continue }
                let newExpires = Date().addingTimeInterval(7 * 24 * 60 * 60)
                do {
                    let granted = try await session.client.renewPushSubscription(id: subId, expires: newExpires)
                    if let index = accounts.firstIndex(where: { $0.id == session.id }),
                       accounts[index].stored.pushSubscriptionId == subId {
                        accounts[index].stored.pushSubscriptionExpires = granted
                    }
                } catch {
                    guard (error as? JMAPError)?.isPermanent == true else {
                        Logger.push.notice("PushSubscription-Verlängerung für \(session.email, privacy: .private) nicht möglich: \(String(describing: error), privacy: .private)")
                        continue
                    }
                    Logger.push.notice("PushSubscription-Verlängerung fehlgeschlagen für \(session.email, privacy: .private), lege neue an")
                    let (forgotten, relayId) = forgetPushSubscription(accountId: session.id, ifStill: subId)
                    guard forgotten else { continue }
                    await releaseRelaySubscription(relayId, using: relay)
                }
            }
            persist()
            await ensurePushSubscriptions()
        }
    }

    /// Reaction to an alert push that additionally arrives here alongside the
    /// NotificationServiceExtension (app already in foreground/background): only update
    /// mailboxes/badge. The visible notification for new mail is now built directly by the
    /// extension from the alert push - don't create a notification of our own here anymore,
    /// otherwise it would show up twice.
    ///
    /// `skipBadgeOnPartialSyncFailure: true` (see #27): this is the one refresh trigger
    /// that races the extension's own, independent badge computation for the exact
    /// same push - every other trigger (pull-to-refresh, view appear, scenePhase
    /// active, EventSource, ...) has no such concurrent write to guard against, so
    /// they keep the unconditional update.
    func refreshOnRemoteWake() async {
        await refreshMailboxes(skipBadgeOnPartialSyncFailure: true)
    }

    // MARK: - Live Updates (JMAP EventSource, RFC 8620 §7.1)

    /// Opens an EventSource connection per account; as long as the app is in the
    /// foreground, changes come from the server instead of via manual pull-to-refresh. If a
    /// server doesn't support push, the stream aborts once and it stays at pull-to-refresh.
    func startLiveUpdates() {
        liveUpdatesActive = true
        for session in accounts {
            guard liveUpdateTasks[session.id] == nil else { continue }
            let client = session.client
            let id = session.id
            liveUpdateTasks[id] = Task { [weak self] in
                var isReconnect = false
                while !Task.isCancelled {
                    // The server doesn't repeat what happened while the stream was down.
                    // Delayed, so that the new one is up by then and a server that keeps
                    // refusing it isn't asked for a full refresh every few seconds.
                    let catchUp = isReconnect ? Task { [weak self] in
                        try await Task.sleep(nanoseconds: 3_000_000_000)
                        await self?.refreshMailboxes(includingLatestChanges: true)
                    } : nil
                    defer { catchUp?.cancel() }
                    isReconnect = true
                    do {
                        for try await change in client.streamStateChanges() {
                            guard !Task.isCancelled else { return }
                            if change.changed[client.accountId]?["Email"] != nil {
                                await self?.refreshMailboxes(includingLatestChanges: true)
                            }
                        }
                    } catch let error as JMAPError {
                        if case .invalid = error { return }
                    } catch {
                        // Network error or similar - wait briefly and reconnect
                    }
                    catchUp?.cancel()
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    func stopLiveUpdates() {
        liveUpdatesActive = false
        for task in liveUpdateTasks.values { task.cancel() }
        liveUpdateTasks.removeAll()
    }

    // MARK: - Data

    /// Triggered independently from several places (bootstrap(), MailboxListView on
    /// appear, scenePhase == .active, EventSource updates, pull-to-refresh) - without
    /// this single-flight, two or three of these calls regularly ran at the same time
    /// at startup and in the process accessed the same JMAPClient. `JMAPClient.connect()`
    /// sets `session`/`accountId` without protection, so concurrent calls would get in
    /// each other's way during connection setup; a failing request was swallowed with
    /// `try?` (no retry), and the mailbox stayed empty until the next manual reload. A
    /// later call now attaches itself to the already-running refresh instead of starting
    /// a second one.
    /// `skipBadgeOnPartialSyncFailure` only takes effect for the caller that actually
    /// starts a new refresh - a concurrent caller that instead attaches to an
    /// already-running one (the single-flight below) gets whatever the first caller
    /// requested. Given how rarely a remote-wake refresh and some other trigger land
    /// in the same instant, that's an acceptable imprecision, not a correctness gap.
    ///
    /// `includingLatestChanges` is for callers that know of a change: a refresh already
    /// under way may have asked the server before it, so theirs follows after that one -
    /// a single one for everybody who waited.
    func refreshMailboxes(
        skipBadgeOnPartialSyncFailure: Bool = false, includingLatestChanges: Bool = false
    ) async {
        if let running = refreshTask {
            await running.value
            guard includingLatestChanges else { return }
            if let next = refreshTask {
                await next.value
                return
            }
        }
        let task = Task {
            // In here, so that nobody who waited still finds the finished one.
            defer { refreshTask = nil }
            await performRefreshMailboxes(skipBadgeOnPartialSyncFailure: skipBadgeOnPartialSyncFailure)
        }
        refreshTask = task
        await task.value
    }

    private func performRefreshMailboxes(skipBadgeOnPartialSyncFailure: Bool) async {
        guard !accounts.isEmpty else { return }

        // Before pulling in the server state: send off changes made offline first,
        // otherwise the sync would fetch back the old state and the local change would
        // appear to be undone.
        await flushOutbox()

        var updated: [String: [Mailbox]] = [:]
        // Whether every account's live sync actually succeeded this round - not the
        // same as `updated` being non-empty for it (see below). Only consulted when
        // `skipBadgeOnPartialSyncFailure` is set (see #27); tracking it unconditionally
        // is cheap either way, so it isn't worth branching the loop itself over it.
        var allSynced = true
        await withTaskGroup(of: (id: String, boxes: [Mailbox]?, synced: Bool).self) { group in
            for session in accounts {
                group.addTask { [client = session.client, id = session.id, email = session.email, sync, store] in
                    // Connect first, then synchronize. `JMAPClient.call()` does fetch a
                    // missing session itself - but only after the caller has already
                    // written the `accountId` into its methodCalls. With a fresh client
                    // (cold start), an empty value would otherwise go out there, because
                    // `connect()` only sets it afterwards.
                    try? await client.connect()
                    // The first request after a cold start occasionally fails transiently
                    // (connection setup, DNS, redirect handling). Up to three attempts with
                    // a short pause.
                    var synced = false
                    for attempt in 1...3 {
                        if await sync.syncAccount(client: client, accountId: id) != nil { synced = true; break }
                        Logger.sync.notice("Konto-Sync ohne Ergebnis für \(email, privacy: .private) (Versuch \(attempt)/3)")
                        if attempt < 3 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                    }
                    // Always the local state: the sync writes there, and if it
                    // failed (offline), the last known list remains in place
                    // instead of disappearing - `boxes` here reflects "the store has
                    // something to show", independent of whether `synced` is true.
                    guard let boxes = try? await store.mailboxes(account: id), !boxes.isEmpty else {
                        return (id, nil, synced)
                    }
                    return (id, AppState.ordered(boxes), synced)
                }
            }
            for await result in group {
                if let boxes = result.boxes { updated[result.id] = boxes }
                if !result.synced { allSynced = false }
            }
        }
        var inboxIdsChanged = false
        for index in accounts.indices {
            if let boxes = updated[accounts[index].id] {
                accounts[index].mailboxes = boxes
                if let inboxId = boxes.first(where: { $0.role == "inbox" })?.id,
                   accounts[index].stored.inboxMailboxId != inboxId {
                    accounts[index].stored.inboxMailboxId = inboxId
                    inboxIdsChanged = true
                }
            }
        }
        if inboxIdsChanged { persist() }
        lastRefresh = Date()
        askForOriginApproval()
        await updateOutboxCount()
        // skipBadgeOnPartialSyncFailure (#27): set only by refreshOnRemoteWake(),
        // which runs concurrently with, and independently of, the
        // NotificationServiceExtension's own badge computation for the exact same
        // alert push. `totalUnreadCount()` otherwise mixes fresh per-account counts
        // with whatever was last cached for an account whose sync just failed, and
        // unconditionally overwriting the badge with that mix can clobber a value the
        // extension already set correctly for this exact push. Skipping the update
        // entirely just leaves the current badge as-is, never worse than overwriting
        // it with a partially stale one - deliberately scoped to just this one
        // trigger: every other caller of refreshMailboxes() has no concurrent badge
        // write to guard against, so blocking their update too on one broken account
        // among several would trade a transient race for a badge that can no longer
        // update at all via pull-to-refresh, view appear, etc.
        if !skipBadgeOnPartialSyncFailure || allSynced {
            await updateAppBadge()
        }
        Task.detached(priority: .utility) { await SyncEngine.shared.housekeeping() }
    }

    /// Mailbox tree from the local cache - without any network access.
    private func loadMailboxesFromStore() async {
        for session in accounts {
            guard let boxes = try? await store.mailboxes(account: session.id), !boxes.isEmpty,
                  let index = accounts.firstIndex(where: { $0.id == session.id }) else { continue }
            accounts[index].mailboxes = Self.ordered(boxes)
        }
    }

    /// Plays back the outbox for all accounts (see SyncEngine.flushOutbox).
    func flushOutbox() async {
        guard isOnline else { return }
        for session in accounts {
            await sync.flushOutbox(client: session.client, accountId: session.id, clients: accountClients)
        }
        await updateOutboxCount()
    }

    func updateOutboxCount() async {
        pendingOutboxCount = await sync.pendingOperationCount()
        duplicateMailCount = await sync.duplicatePendingCount()
    }

    /// Every configured account's client, keyed by its local account id - for outbox
    /// replay steps that need to reach an account other than the one whose queue is
    /// being flushed (cross-account move, #11; see SyncEngine.flushOutbox).
    var accountClients: [String: JMAPClient] {
        Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.client) })
    }

    // MARK: - Undo (#70)

    /// Remembers what a shake would take back. Lives here rather than in
    /// `MessageListModel` because that one is rebuilt per mailbox - going back to the
    /// mailbox list would drop the action the user is about to reach for.
    func recordUndoable(_ action: UndoableAction) {
        undoableAction = action
    }

    /// Forgets the pending action. Called when something happens that cannot be taken
    /// back: leaving the action in place would mean the next shake silently undoes the
    /// one *before* it, which is worse than offering nothing.
    func discardUndoable() {
        undoableAction = nil
    }

    /// Takes the last action back the way it was made: locally first, queued for the
    /// server, played out at once when there is a connection. Open lists need no
    /// telling - `MailStore` posts `mailStoreDidChange` after each committed change.
    func performUndo() async {
        guard let action = undoableAction else { return }
        // Cleared up front: whether this succeeds or fails, the recorded state no
        // longer describes the mails, so a second shake must not run it again.
        undoableAction = nil
        // One account's write must not be undone against another's store rows or sent
        // through another's connection, so every group below is per account first
        // (#73) - with a single account in play this is exactly one group.
        var accounts: Set<String> = []
        do {
            switch action.inverse {
            case let .setKeyword(keyword, previous):
                // One write per distinct previous value, not per mail - the mails that
                // were already read and the ones that weren't need opposite values.
                let groups = Dictionary(grouping: previous.keys) {
                    UndoGroup(accountId: $0.accountId, value: String(previous[$0] ?? false))
                }
                for (group, keys) in groups {
                    let ids = keys.map(\.emailId)
                    let value = group.value == "true"
                    accounts.insert(group.accountId)
                    try await store.applyAndEnqueue(
                        .setKeyword(keyword, value: value), ids: ids, account: group.accountId
                    )
                }
            case let .move(previous):
                // One write per destination mailbox, for the same reason as above:
                // the mails in one action need not have come from the same place.
                let groups = Dictionary(grouping: previous.keys) {
                    UndoGroup(accountId: $0.accountId, value: previous[$0] ?? "")
                }
                for (group, keys) in groups where !group.value.isEmpty {
                    let ids = keys.map(\.emailId)
                    accounts.insert(group.accountId)
                    try await store.applyAndEnqueue(
                        .move(toMailbox: group.value), ids: ids, account: group.accountId
                    )
                }
            }
        } catch {
            undoError = error.localizedDescription
            return
        }
        await updateOutboxCount()
        if isOnline {
            let clients = accountClients
            for accountId in accounts {
                guard let client = client(accountId: accountId) else { continue }
                await sync.flushOutbox(client: client, accountId: accountId, clients: clients)
            }
            await updateOutboxCount()
        }
        await refreshMailboxes(includingLatestChanges: true)
    }

    /// What one undo write covers: the mails of one account that all go back to the
    /// same value or the same mailbox. `value` is a string for both cases so the two
    /// branches above can share it - a keyword's Bool has exactly two spellings here,
    /// and both are produced and read in the same place.
    private struct UndoGroup: Hashable {
        let accountId: String
        let value: String
    }

    /// Sum of unread mails in the inbox of all accounts with notifications
    /// enabled - basis for the app icon badge.
    private func totalUnreadCount() -> Int {
        accounts
            .filter { $0.stored.notificationsEnabled ?? true }
            .compactMap { $0.mailboxes.first(where: { $0.role == "inbox" })?.unreadEmails }
            .reduce(0, +)
    }

    private func updateAppBadge() async {
        try? await UNUserNotificationCenter.current().setBadgeCount(totalUnreadCount())
    }

    func account(id: String) -> AccountSession? {
        accounts.first { $0.id == id }
    }

    func client(accountId: String) -> JMAPClient? {
        account(id: accountId)?.client
    }

    func email(accountId: String) -> String {
        account(id: accountId)?.email ?? ""
    }

    func mailboxes(accountId: String) -> [Mailbox] {
        account(id: accountId)?.mailboxes ?? []
    }

    /// The name of the combined inbox, everywhere it is shown (#73).
    static let unifiedInboxTitle = String(localized: "Alle Posteingänge")

    /// The inbox of every account, in the order the accounts are configured - the
    /// sources of the combined inbox. An account whose mailbox tree hasn't loaded yet,
    /// or that genuinely has no mailbox with the inbox role, simply doesn't contribute.
    var unifiedInboxSources: [MailboxSource] {
        accounts.compactMap { session in
            session.mailboxes.first { $0.role == "inbox" }
                .map { MailboxSource(accountId: session.id, mailbox: $0) }
        }
    }

    /// Whether the combined inbox is worth offering at all - with a single inbox it
    /// would be a second door into a list that is already there.
    var showsUnifiedInbox: Bool {
        unifiedInboxSources.count > 1
    }

    /// Unread mails across all inboxes, for the count on the combined row. Nil rather
    /// than 0 when no inbox reports a count at all, so the row stays as quiet as a
    /// mailbox row whose server sends none.
    var unifiedInboxUnread: Int? {
        let counts = unifiedInboxSources.compactMap { $0.mailbox.unreadEmails }
        return counts.isEmpty ? nil : counts.reduce(0, +)
    }

    func mailbox(role: String, accountId: String) -> Mailbox? {
        account(id: accountId)?.mailboxes.first { $0.role == role }
    }

    func mailbox(id: String, accountId: String) -> Mailbox? {
        account(id: accountId)?.mailboxes.first { $0.id == id }
    }

    func openPendingMessageReminder() async {
        // Stays pending: ComposeView asks again when it closes.
        guard case .loggedIn = phase, hasLoadedMailboxes, openComposers.isEmpty,
              let target = await MessageReminderStore.shared.pendingNavigationTarget() else { return }
        guard let session = account(id: target.accountId) else {
            reminderNavigationError = String(localized: "Das Konto für diese Erinnerung ist nicht mehr eingerichtet.")
            await MessageReminderStore.shared.clearPendingNavigationTarget()
            return
        }

        var email = try? await MailStore.shared.envelope(account: target.accountId, id: target.emailId)
        if email == nil, isOnline {
            do {
                let fetched = try await session.client.fetchEmail(id: target.emailId)
                try? await MailStore.shared.upsertEnvelopes([fetched], account: target.accountId)
                email = fetched
            } catch {
                email = nil
            }
        }
        // Opened by a second call meanwhile, or replaced by another reminder.
        guard await MessageReminderStore.shared.pendingNavigationTarget() == target else { return }

        guard let email,
              let mailboxIds = email.mailboxIds,
              let mailbox = session.mailboxes.first(where: { mailboxIds[$0.id] == true }) else {
            reminderNavigationError = String(localized: "Diese E‑Mail wurde gelöscht oder ist nicht mehr verfügbar.")
            await MessageReminderStore.shared.clearPendingNavigationTarget()
            return
        }

        // Loading the mail took a moment - Compose may have been opened since.
        guard openComposers.isEmpty else { return }
        navPath = NavigationPath()
        let route = MessageReminderNavigation(
            accountId: target.accountId, mailbox: mailbox, emailId: target.emailId
        )
        if PlatformLayout.usesColumns {
            splitReminderNavigation = route
        } else {
            navPath.append(route)
        }
        await MessageReminderStore.shared.clearPendingNavigationTarget()
    }

    // MARK: - Mails being written when the app ended

    /// Reads the saved compose windows. One whose mail turns out to have been sent or saved
    /// just before the app ended is done and doesn't come back. Without a connection that
    /// can't be found out - it opens again then, and asks before it sends (`OutgoingSend`).
    func loadRestorableDrafts(from store: MailStore = .shared) async {
        let saved: [RestoredCompose]
        do {
            saved = try await store.composeDrafts(accounts: Set(accounts.map(\.id)))
        } catch {
            Logger.accounts.error("Gesicherte Entwürfe nicht lesbar: \(String(describing: error), privacy: .private)")
            return
        }
        for var compose in saved {
            if !compose.draft.sending.isEmpty {
                let sending = OutgoingSend(record: compose.draft.sending, clients: clientsById)
                switch await sending.outcome(isCurrent: compose.draft.matches) {
                case .done:
                    try? await store.deleteComposeDraft(id: compose.id)
                    continue
                case .open:
                    compose.draft.sending = sending.record
                }
            }
            // Removed while the server was asked, or a window opened since the launch.
            guard account(id: compose.draft.accountId) != nil, !openComposers.contains(compose.id) else { continue }
            restorableDrafts.append(compose)
        }
    }

    /// Hands out the next window to open again, each to one caller only.
    func takeRestorableDraft() -> RestoredCompose? {
        guard canRestoreDraft else { return nil }
        return restorableDrafts.removeFirst()
    }

    var clientsById: [String: JMAPClient] {
        Dictionary(accounts.map { ($0.id, $0.client) }, uniquingKeysWith: { first, _ in first })
    }

    /// Creates a new mailbox (see NewMailboxSheet) and then reloads the account's
    /// mailbox list, instead of optimistically inserting the result.
    func createMailbox(accountId: String, name: String, parentId: String?) async throws {
        guard isOnline else { throw JMAPError.invalid(String(localized: "Postfächer können nur mit Internetverbindung geändert werden.")) }
        guard let client = client(accountId: accountId) else { throw JMAPError.unauthorized }
        try await client.createMailbox(name: name, parentId: parentId)
        await refreshMailboxes(includingLatestChanges: true)
    }

    func editMailbox(accountId: String, mailboxId: String, name: String, parentId: String?) async throws {
        let box = try editableMailbox(accountId: accountId, mailboxId: mailboxId)
        guard box.canRename else { throw JMAPError.invalid(String(localized: "Dieses Postfach kann nicht bearbeitet werden.")) }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw JMAPError.invalid(String(localized: "Bitte einen Postfachnamen eingeben.")) }
        let boxes = mailboxes(accountId: accountId)
        if let parentId, parentId != box.parentId {
            guard Mailbox.parentChoices(boxes, excluding: mailboxId).contains(where: { $0.id == parentId }) else {
                throw JMAPError.invalid(String(localized: "Dieses übergeordnete Postfach ist nicht verfügbar."))
            }
        }
        var patch: [String: Any] = ["name": trimmed]
        if box.parentId != parentId { patch["parentId"] = parentId ?? NSNull() }
        try await client(accountId: accountId)!.updateMailbox(id: mailboxId, patch: patch)
        var updated = box
        updated.name = trimmed
        updated.parentId = parentId
        await didChangeMailbox(updated, accountId: accountId)
    }

    func setMailboxSubscribed(_ subscribed: Bool, accountId: String, mailboxId: String) async throws {
        var box = try editableMailbox(accountId: accountId, mailboxId: mailboxId)
        try await client(accountId: accountId)!.updateMailbox(id: mailboxId, patch: ["isSubscribed": subscribed])
        box.isSubscribed = subscribed
        await didChangeMailbox(box, accountId: accountId)
    }

    func deleteMailbox(accountId: String, mailboxId: String) async throws {
        let box = try editableMailbox(accountId: accountId, mailboxId: mailboxId)
        guard box.canDelete else { throw JMAPError.invalid(String(localized: "Dieses Postfach kann nicht gelöscht werden.")) }
        guard !mailboxes(accountId: accountId).contains(where: { $0.parentId == mailboxId }) else {
            throw JMAPError.invalid(String(localized: "Bitte zuerst die Unterpostfächer verschieben oder löschen."))
        }
        try await client(accountId: accountId)!.deleteMailbox(id: mailboxId)
        try? await store.applyMailboxChanges(upserted: [], destroyed: [mailboxId], account: accountId)
        if let index = accounts.firstIndex(where: { $0.id == accountId }) {
            accounts[index].mailboxes.removeAll { $0.id == mailboxId }
        }
        await refreshMailboxes(includingLatestChanges: true)
    }

    private func editableMailbox(accountId: String, mailboxId: String) throws -> Mailbox {
        guard isOnline else { throw JMAPError.invalid(String(localized: "Postfächer können nur mit Internetverbindung geändert werden.")) }
        guard client(accountId: accountId) != nil else { throw JMAPError.unauthorized }
        guard let box = mailboxes(accountId: accountId).first(where: { $0.id == mailboxId }) else {
            throw JMAPError.invalid(String(localized: "Das Postfach ist nicht mehr verfügbar."))
        }
        return box
    }

    private func didChangeMailbox(_ box: Mailbox, accountId: String) async {
        try? await store.applyMailboxChanges(upserted: [box], destroyed: [], account: accountId)
        if let index = accounts.firstIndex(where: { $0.id == accountId }),
           let boxIndex = accounts[index].mailboxes.firstIndex(where: { $0.id == box.id }) {
            accounts[index].mailboxes[boxIndex] = box
        }
        await refreshMailboxes(includingLatestChanges: true)
    }

    /// All sender identities (including server-side configured aliases) of an account.
    func identities(accountId: String) async throws -> [Identity] {
        guard let session = account(id: accountId) else { throw JMAPError.unauthorized }
        if identities[accountId, default: []].isEmpty {
            identities[accountId] = try await session.client.fetchIdentities()
        }
        return identities[accountId] ?? []
    }

    func identity(accountId: String) async throws -> Identity {
        let list = try await identities(accountId: accountId)
        if let match = list.first(where: { $0.email.lowercased() == email(accountId: accountId).lowercased() }) {
            return match
        }
        if let first = list.first { return first }
        throw JMAPError.invalid(String(localized: "Keine Absender-Identität auf dem Server gefunden."))
    }

    // MARK: - S/MIME (signing outgoing mail, see SMIMEOutgoingSigner)

    func smimeCert(accountId: String) -> SMIMECertRecord? {
        keychain.loadSMIMECert(accountId: accountId)
    }

    /// Parses and validates the certificate (throws on wrong password/invalid file),
    /// before it is stored permanently.
    func importSMIMECert(accountId: String, p12Data: Data, passphrase: String) throws {
        let info = try SMIMEOutgoingSigner.inspect(p12Data: p12Data, passphrase: passphrase)
        let record = SMIMECertRecord(
            p12Data: p12Data, passphrase: passphrase,
            commonName: info.commonName, email: info.email, notAfter: info.notAfter
        )
        guard keychain.saveSMIMECert(record, accountId: accountId) else {
            throw JMAPError.invalid(String(localized: "Das Zertifikat konnte nicht im Schlüsselbund gespeichert werden."))
        }
    }

    func removeSMIMECert(accountId: String) {
        keychain.deleteSMIMECert(accountId: accountId)
    }

    var refreshStatus: String {
        // Ahead of everything else: a mail that's temporarily in two accounts at once
        // (#11) is more worth a user's attention than "offline" or "sending", and
        // doesn't depend on either - it's already landed in the target, only the
        // cleanup at the source is still pending.
        if duplicateMailCount > 0 {
            return String(localized: "\(duplicateMailCount) E-Mails liegen vorübergehend doppelt vor")
        }
        // As in Mail, connection status takes priority over the refresh timestamp.
        if !isOnline {
            return pendingOutboxCount > 0
                ? String(localized: "Offline – \(pendingOutboxCount) Änderungen warten")
                : String(localized: "Offline")
        }
        if pendingOutboxCount > 0 {
            return String(localized: "\(pendingOutboxCount) Änderungen werden gesendet")
        }
        guard let lastRefresh else { return "" }
        if Date().timeIntervalSince(lastRefresh) < 90 { return String(localized: "Gerade aktualisiert") }
        let formatter = DateFormatter()
        formatter.locale = MailDates.locale
        formatter.timeStyle = .short
        return String(localized: "Aktualisiert um \(formatter.string(from: lastRefresh))")
    }

    // MARK: - Display

    nonisolated private static let roleOrder: [String: Int] = [
        "inbox": 0, "drafts": 1, "sent": 2, "junk": 3, "trash": 4, "archive": 5,
    ]

    nonisolated static func ordered(_ mailboxes: [Mailbox]) -> [Mailbox] {
        mailboxes.sorted { a, b in
            let ra = a.role.flatMap { roleOrder[$0] } ?? 100
            let rb = b.role.flatMap { roleOrder[$0] } ?? 100
            if ra != rb { return ra < rb }
            if (a.sortOrder ?? 0) != (b.sortOrder ?? 0) { return (a.sortOrder ?? 0) < (b.sortOrder ?? 0) }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// A row in the mailbox tree structure prepared for display (see `mailboxTree(_:)`).
    struct MailboxTreeRow: Identifiable, Hashable {
        let mailbox: Mailbox
        let depth: Int
        /// Whether this mailbox has children at all - the row needs to know before it can
        /// decide to offer a chevron, and the tree builder knows it anyway (#4).
        let hasChildren: Bool
        var id: String { mailbox.id }
    }

    /// Builds an indented tree structure for display from the flat, `ordered(_:)`-sorted
    /// mailbox list, following `Mailbox.parentId` (RFC 8621 §2). Purely display-related -
    /// `accounts[].mailboxes` stays flat, since several other places (moving a mailbox,
    /// `mailbox(role:)`/`mailbox(id:)`, badge sum) expect a flat list.
    /// Mailboxes with a `parentId` that doesn't point to a known mailbox (e.g. due to
    /// server-side filtering) are defensively treated as root instead of disappearing.
    /// - Parameter collapsed: Ids whose children are folded away (#4). The default keeps
    ///   the whole tree, which is what the parent picker in `NewMailboxSheet` wants - a
    ///   mailbox folded away in the list is still a legitimate parent to file under.
    nonisolated static func mailboxTree(
        _ mailboxes: [Mailbox], collapsed: Set<String> = []
    ) -> [MailboxTreeRow] {
        let byId = Dictionary(uniqueKeysWithValues: mailboxes.map { ($0.id, $0) })
        var childrenOf: [String: [Mailbox]] = [:]
        var roots: [Mailbox] = []
        for mailbox in mailboxes {
            if let parentId = mailbox.parentId, byId[parentId] != nil {
                childrenOf[parentId, default: []].append(mailbox)
            } else {
                roots.append(mailbox)
            }
        }
        var rows: [MailboxTreeRow] = []
        func append(_ mailbox: Mailbox, depth: Int) {
            let children = ordered(childrenOf[mailbox.id] ?? [])
            rows.append(
                MailboxTreeRow(mailbox: mailbox, depth: depth, hasChildren: !children.isEmpty)
            )
            // Collapsing hides the subtree entirely, not just one level: re-expanding
            // restores whatever was folded underneath, because each node keeps its own
            // entry in `collapsed` regardless of whether an ancestor is folded too.
            guard !collapsed.contains(mailbox.id) else { return }
            for child in children {
                append(child, depth: depth + 1)
            }
        }
        for root in ordered(roots) { append(root, depth: 0) }
        return rows
    }

    static func displayName(for mailbox: Mailbox) -> String {
        switch mailbox.role {
        case "inbox": return String(localized: "Eingang")
        case "drafts": return String(localized: "Entwürfe")
        case "sent": return String(localized: "Gesendet")
        case "junk": return String(localized: "Werbung")
        case "trash": return String(localized: "Papierkorb")
        case "archive": return String(localized: "Archiv")
        default: return mailbox.name
        }
    }

    static func icon(for mailbox: Mailbox) -> String {
        switch mailbox.role {
        case "inbox": return "tray"
        case "drafts": return "doc"
        case "sent": return "paperplane"
        case "junk": return "xmark.bin"
        case "trash": return "trash"
        case "archive": return "archivebox"
        default: return "folder"
        }
    }
}
