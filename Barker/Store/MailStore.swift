import CryptoKit
import Foundation
import os

/// Notification about written data, so open views read from the store again.
/// Deliberately via NotificationCenter instead of a custom broadcast: multiple
/// MessageListModels, the MailboxListView, and the detail view listen simultaneously.
struct MailStoreChange {
    var accountId: String
    var mailboxIds: Set<String> = []
    var touchedMailboxList = false

    func affects(accountId: String, mailboxId: String) -> Bool {
        self.accountId == accountId && (mailboxIds.isEmpty || mailboxIds.contains(mailboxId))
    }
}

extension Notification.Name {
    static let mailStoreDidChange = Notification.Name("land.temmi.barker.mailStoreDidChange")
}

/// A change made offline that gets played back to the server on the next network
/// contact (see SyncEngine.flushOutbox). Order = insertion order (`seq`).
struct OutboxOperation: Identifiable {
    enum Kind: String {
        case setKeyword
        case move
        case trash
        case destroy
        /// Cross-account move (#11): a mail id only means anything inside its own JMAP
        /// account, so moving into another account is really copy-then-delete rather
        /// than a single `Email/set` update - see `SyncEngine.applyCopyToAccount`.
        case copyToAccount
    }

    var id: Int64
    var accountId: String
    var emailIds: [String]
    var kind: Kind
    /// setKeyword: `["keyword": "$seen", "value": true]`, move/trash: `["mailboxId": "…"]`.
    /// copyToAccount: `["targetAccountId": "…", "targetMailboxId": "…", "blobId": "…",
    /// "keywords": ["$seen": true, …], "receivedAt": <epoch seconds>,
    /// "sourceTrashMailboxId": "…" (omitted when the source has to be destroyed
    /// outright instead of trashed)]`, plus `"importedEmailId"` once the copy half has
    /// actually landed in the target account - the resume marker that keeps a retry
    /// from importing a second copy (see `SyncEngine.applyCopyToAccount`).
    var payload: [String: Any]
    var attempts: Int
    var lastError: String?
}

/// Local mail cache: mailbox tree and envelopes (header + preview) complete,
/// bodies and attachments evicted by budget. All SQLite access runs
/// serialized through this actor.
actor MailStore {
    static let shared = MailStore()

    /// Tried first by `storageDirectory`. No target has the app group entitlement, so in
    /// practice the cache lives in the app's own container - kept anyway, because a build
    /// that could write there (see the Catalyst note below) may have data in it.
    static let appGroupIdentifier = "group.land.temmi.barker"

    private var db: SQLDatabase?
    private var blobDirectory: URL?
    private var didOpen = false
    /// Removed accounts, whose writes are refused until `readmit(account:)`. A sync still
    /// running for one of them would otherwise write its next page after its data has been
    /// deleted. Starts out with the removals an earlier launch didn't finish. Behind a lock
    /// so that `beginRemoval(account:)` works without waiting for the actor.
    private let removedAccounts: OSAllocatedUnfairLock<Set<String>>
    /// Where the database lives. Nil for the app's real cache (`storageDirectory()`);
    /// tests pass a directory of their own so they never share the app's data.
    private let directory: URL?

    init(directory: URL? = nil) {
        self.directory = directory
        let unfinished = Self.markedAccounts(in: Self.markerDirectory(in: directory ?? Self.storageDirectory()))
        removedAccounts = OSAllocatedUnfairLock(initialState: Set(unfinished))
    }

    /// JMAP delivers data as ISO 8601 strings; locally it's stored losslessly via
    /// Unix seconds - both directions must use the same strategy.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    // MARK: - Opening & Schema

    /// Prefers the app group container if the build can write there, otherwise the app's
    /// own Application Support. The extensions never open this database - they talk to
    /// the mail server directly - so nothing depends on the shared location.
    static func storageDirectory() -> URL {
        if AppRuntime.isHostingTests {
            // Never the real cache: on the Mac, an unsandboxed test host shares its
            // Application Support folder with the Barker app installed there.
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("BarkerTests-MailCache", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        #if DEBUG
        // Isolate simulator/Catalyst smoke tests from real mail and app-group
        // containers. An ad-hoc Mac build has no shared-container entitlement.
        if let path = ProcessInfo.processInfo.environment["BARKER_TEST_STORAGE_DIRECTORY"], !path.isEmpty {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        #endif
        // `containerURL(forSecurityApplicationGroupIdentifier:)` can return a URL even
        // when the current build has no matching provisioning entitlement (notably for
        // locally installed Mac Catalyst builds). In that case creating the directory
        // fails with `operation not permitted`; returning that URL makes every SQLite
        // operation fail and leaves the mailbox list empty. Only use the shared URL once
        // it is actually writable, otherwise keep the cache in the app's own container.
        if let sharedBase = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) {
            let sharedDirectory = sharedBase.appendingPathComponent("MailCache", isDirectory: true)
            do {
                try FileManager.default.createDirectory(
                    at: sharedDirectory, withIntermediateDirectories: true
                )
                return sharedDirectory
            } catch {
                // No app-group entitlement in this build; use the private fallback below.
            }
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("Barker/MailCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func open() throws {
        guard !didOpen else { return }

        let directory = self.directory ?? Self.storageDirectory()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blobs = directory.appendingPathComponent("Blobs", isDirectory: true)
        try? FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)

        let url = directory.appendingPathComponent("mail.sqlite")
        let database = try SQLDatabase(path: url.path)
        // WAL: readers don't wait for a writer (sync writes while a list reads).
        try database.executeScript("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON; PRAGMA synchronous = NORMAL;")
        try migrate(database)
        // Publish the opened database only after every migration succeeded. If a
        // migration fails (for example because the extension briefly holds a write
        // lock), the next store operation can retry instead of treating a partially
        // migrated database as ready for the rest of this launch.
        db = database
        blobDirectory = blobs
        didOpen = true

        // Full file protection would lock out background sync and the
        // NotificationServiceExtension while the device is locked; from the first
        // unlock after boot the database is readable, not before.
        for file in ["mail.sqlite", "mail.sqlite-wal", "mail.sqlite-shm"] {
            let target = directory.appendingPathComponent(file)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: target.path
            )
        }
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: blobs.path
        )
    }

    private func migrate(_ database: SQLDatabase) throws {
        let version = try database.scalar("PRAGMA user_version;") ?? 0
        if version < 1 { try migrateToV1(database) }
        if version < 2 { try migrateToV2(database) }
        if version < 3 { try migrateToV3(database) }
        if version < 4 { try migrateToV4(database) }
        if version < 5 { try migrateToV5(database) }
    }

    private func migrateToV1(_ database: SQLDatabase) throws {
        try database.executeScript("""
            CREATE TABLE IF NOT EXISTS mailbox (
                account      TEXT NOT NULL,
                id           TEXT NOT NULL,
                name         TEXT NOT NULL,
                parentId     TEXT,
                role         TEXT,
                sortOrder    INTEGER,
                totalEmails  INTEGER,
                unreadEmails INTEGER,
                PRIMARY KEY (account, id)
            );

            CREATE TABLE IF NOT EXISTS envelope (
                rowid         INTEGER PRIMARY KEY AUTOINCREMENT,
                account       TEXT NOT NULL,
                id            TEXT NOT NULL,
                blobId        TEXT,
                threadId      TEXT,
                subject       TEXT,
                preview       TEXT,
                fromJson      TEXT,
                toJson        TEXT,
                ccJson        TEXT,
                mailboxIds    TEXT,
                keywords      TEXT,
                isUnread      INTEGER NOT NULL DEFAULT 0,
                isFlagged     INTEGER NOT NULL DEFAULT 0,
                hasAttachment INTEGER NOT NULL DEFAULT 0,
                receivedAt    REAL,
                UNIQUE (account, id)
            );
            CREATE INDEX IF NOT EXISTS envelope_recent ON envelope (account, receivedAt DESC);

            -- Normalized mapping: a mail can live in several mailboxes, and the list
            -- query sorts over this without having to parse JSON.
            CREATE TABLE IF NOT EXISTS mailbox_email (
                account    TEXT NOT NULL,
                mailboxId  TEXT NOT NULL,
                emailId    TEXT NOT NULL,
                receivedAt REAL,
                PRIMARY KEY (account, mailboxId, emailId)
            );
            CREATE INDEX IF NOT EXISTS mailbox_email_recent
                ON mailbox_email (account, mailboxId, receivedAt DESC);
            CREATE INDEX IF NOT EXISTS mailbox_email_byEmail
                ON mailbox_email (account, emailId);

            -- rowid matches envelope.rowid, so hits can be mapped back directly and
            -- replaced in O(1) on upsert.
            CREATE VIRTUAL TABLE IF NOT EXISTS envelope_fts
                USING fts5 (subject, sender, preview, tokenize = 'unicode61');

            CREATE TABLE IF NOT EXISTS body (
                account      TEXT NOT NULL,
                id           TEXT NOT NULL,
                detailJson   TEXT NOT NULL,
                bytes        INTEGER NOT NULL,
                cachedAt     REAL NOT NULL,
                lastAccessAt REAL NOT NULL,
                PRIMARY KEY (account, id)
            );
            CREATE INDEX IF NOT EXISTS body_lru ON body (lastAccessAt);

            CREATE TABLE IF NOT EXISTS blob (
                account      TEXT NOT NULL,
                blobId       TEXT NOT NULL,
                filename     TEXT NOT NULL,
                name         TEXT,
                type         TEXT,
                bytes        INTEGER NOT NULL,
                cachedAt     REAL NOT NULL,
                lastAccessAt REAL NOT NULL,
                PRIMARY KEY (account, blobId)
            );
            CREATE INDEX IF NOT EXISTS blob_lru ON blob (lastAccessAt);

            CREATE TABLE IF NOT EXISTS sync_state (
                account TEXT NOT NULL,
                key     TEXT NOT NULL,
                value   TEXT NOT NULL,
                PRIMARY KEY (account, key)
            );

            CREATE TABLE IF NOT EXISTS outbox (
                seq       INTEGER PRIMARY KEY AUTOINCREMENT,
                account   TEXT NOT NULL,
                emailIds  TEXT NOT NULL,
                kind      TEXT NOT NULL,
                payload   TEXT NOT NULL,
                createdAt REAL NOT NULL,
                attempts  INTEGER NOT NULL DEFAULT 0,
                lastError TEXT
            );

            PRAGMA user_version = 1;
            """)
    }

    /// Address-suggestion index for ComposeView (see `knownRecipients`). Kept as its
    /// own table rather than scanning `envelope` live on every keystroke - at up to
    /// 20,000 envelopes per mailbox that scan would be too expensive to run per
    /// keypress. Maintained incrementally from `upsert(envelope:...)`.
    private func migrateToV2(_ database: SQLDatabase) throws {
        try database.executeScript("""
            CREATE TABLE IF NOT EXISTS recipient (
                account    TEXT NOT NULL,
                emailLower TEXT NOT NULL,
                email      TEXT NOT NULL,
                name       TEXT,
                nameLower  TEXT,
                isSent     INTEGER NOT NULL DEFAULT 0,
                frequency  INTEGER NOT NULL DEFAULT 0,
                lastUsedAt REAL NOT NULL,
                PRIMARY KEY (account, emailLower)
            );
            CREATE INDEX IF NOT EXISTS recipient_rank
                ON recipient (account, isSent DESC, frequency DESC, lastUsedAt DESC);

            -- One row per email id that has already contributed to `recipient`, so a
            -- later re-upsert of the same, unchanged mail (flag toggled from another
            -- device, a re-sync, a resetEnvelopes recovery re-backfill) doesn't count
            -- its addresses again - `frequency` should track real correspondence, not
            -- sync churn. JMAP email ids and their address fields are immutable, so
            -- recording a contribution once is enough for that id's lifetime.
            CREATE TABLE IF NOT EXISTS recipient_source (
                account TEXT NOT NULL,
                emailId TEXT NOT NULL,
                PRIMARY KEY (account, emailId)
            );

            PRAGMA user_version = 2;
            """)
    }

    /// `recipient`/`recipient_source` are otherwise only ever fed going forward from
    /// `upsertEnvelopes` - on an account that already had months or years of cached
    /// mail before `migrateToV2` ran, that leaves them empty until enough new mail
    /// trickles in to make suggestions useful, which in practice reads as the feature
    /// "not working at all" (reported on a real, long-lived mailbox, #8). One-time
    /// backfill from what's already cached, reusing the exact same per-envelope logic
    /// `upsertEnvelopes` uses going forward so the two paths can't drift apart.
    ///
    /// This is deliberately its **own** migration step rather than folded into
    /// `migrateToV2` (where it first lived): the very first shipped version of the
    /// suggestion feature had no backfill at all, so any device that already ran that
    /// version has `user_version == 2` with the tables present but permanently empty
    /// - gating the backfill on `< 2` would then never run again there, exactly the
    /// bug reported live. Confirmed the hard way, not guessed - this is the actual
    /// fix for the report, not a preventive rewrite.
    ///
    /// The version bump happens only after the backfill succeeds: `recordRecipients`
    /// is naturally resumable (it checks `recipient_source` before doing anything),
    /// so if this throws partway through - a very large cache, low memory - it simply
    /// retries whole on the next launch instead of silently leaving the backfill
    /// half-done forever under an already-bumped version.
    private func migrateToV3(_ database: SQLDatabase) throws {
        try backfillRecipients(database)
        try database.execute("PRAGMA user_version = 3;")
    }

    private func migrateToV4(_ database: SQLDatabase) throws {
        try database.transaction {
            try database.execute("ALTER TABLE mailbox ADD COLUMN isSubscribed INTEGER;")
            try database.execute("ALTER TABLE mailbox ADD COLUMN myRights TEXT;")
            // Existing rows need the newly requested properties even without server changes.
            try database.execute("DELETE FROM sync_state WHERE key = 'Mailbox';")
            try database.execute("PRAGMA user_version = 4;")
        }
    }

    /// Mails being written, see `ComposeDraft`. In here so that they go with their account
    /// like everything else does. Unlike `body` and `blob`, neither the cache budget nor
    /// emptying the cache touches them: there is no other copy.
    private func migrateToV5(_ database: SQLDatabase) throws {
        try database.executeScript("""
            CREATE TABLE IF NOT EXISTS compose_draft (
                account   TEXT NOT NULL,
                sender    TEXT NOT NULL,
                id        TEXT NOT NULL,
                json      TEXT NOT NULL,
                updatedAt REAL NOT NULL,
                PRIMARY KEY (account, id)
            );

            -- Written once per file, so that saving the text again stays cheap.
            CREATE TABLE IF NOT EXISTS compose_attachment (
                account TEXT NOT NULL,
                draftId TEXT NOT NULL,
                id      TEXT NOT NULL,
                data    BLOB NOT NULL,
                PRIMARY KEY (account, draftId, id)
            );

            PRAGMA user_version = 5;
            """)
    }

    private func backfillRecipients(_ database: SQLDatabase) throws {
        let accounts = try database.query("SELECT DISTINCT account FROM envelope;").compactMap { $0.string("account") }
        for account in accounts {
            let roleMailboxIds = try Self.roleMailboxIds(account: account, in: database)
            let rows = try database.query("SELECT * FROM envelope WHERE account = ?;", [account])
            try database.transaction {
                for row in rows {
                    guard let email = Self.email(from: row) else { continue }
                    try Self.recordRecipients(for: email, account: account, roleMailboxIds: roleMailboxIds, in: database)
                }
            }
        }
    }

    private func requireDB() throws -> SQLDatabase {
        if !didOpen { try open() }
        guard let db else { throw SQLError.open(String(localized: "Datenbank nicht geöffnet")) }
        return db
    }

    /// For writes on behalf of an account: refused once the account has been removed, which
    /// also ends the sync that attempted it.
    private func requireDB(writingFor account: String) throws -> SQLDatabase {
        guard !isRemoved(account) else { throw CancellationError() }
        return try requireDB()
    }

    private nonisolated func notify(_ change: MailStoreChange) {
        Task { @MainActor in
            NotificationCenter.default.post(
                name: .mailStoreDidChange, object: nil, userInfo: ["change": change]
            )
        }
    }

    // MARK: - Mailboxes

    func mailboxes(account: String) throws -> [Mailbox] {
        let rows = try requireDB().query(
            "SELECT * FROM mailbox WHERE account = ?;", [account]
        )
        return rows.compactMap(Self.mailbox(from:))
    }

    /// Full set from the server: missing mailboxes also disappear locally.
    func replaceMailboxes(_ boxes: [Mailbox], account: String) throws {
        let database = try requireDB(writingFor: account)
        try database.transaction {
            let keep = boxes.map(\.id)
            if keep.isEmpty {
                try database.execute("DELETE FROM mailbox WHERE account = ?;", [account])
            } else {
                try database.execute(
                    "DELETE FROM mailbox WHERE account = ? AND id NOT IN (\(sqlPlaceholders(keep.count)));",
                    [account] + keep.map { $0 as SQLBindable }
                )
            }
            for box in boxes { try Self.upsert(mailbox: box, account: account, in: database) }
        }
        notify(MailStoreChange(accountId: account, touchedMailboxList: true))
    }

    func applyMailboxChanges(upserted: [Mailbox], destroyed: [String], account: String) throws {
        guard !upserted.isEmpty || !destroyed.isEmpty else { return }
        let database = try requireDB(writingFor: account)
        try database.transaction {
            for box in upserted { try Self.upsert(mailbox: box, account: account, in: database) }
            for id in destroyed {
                try database.execute("DELETE FROM mailbox WHERE account = ? AND id = ?;", [account, id])
                try database.execute("DELETE FROM mailbox_email WHERE account = ? AND mailboxId = ?;", [account, id])
            }
        }
        notify(MailStoreChange(accountId: account, touchedMailboxList: true))
    }

    private static func upsert(mailbox box: Mailbox, account: String, in database: SQLDatabase) throws {
        try database.execute("""
            INSERT INTO mailbox (account, id, name, parentId, role, sortOrder, totalEmails, unreadEmails, isSubscribed, myRights)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (account, id) DO UPDATE SET
                name = excluded.name, parentId = excluded.parentId, role = excluded.role,
                sortOrder = excluded.sortOrder, totalEmails = excluded.totalEmails,
                unreadEmails = excluded.unreadEmails, isSubscribed = excluded.isSubscribed, myRights = excluded.myRights;
            """, [account, box.id, box.name, box.parentId, box.role, box.sortOrder, box.totalEmails, box.unreadEmails, box.isSubscribed.map { $0 ? 1 : 0 }, json(box.myRights)])
    }

    private static func mailbox(from row: SQLRow) -> Mailbox? {
        guard let id = row.string("id"), let name = row.string("name") else { return nil }
        return Mailbox(
            id: id, name: name, parentId: row.string("parentId"), role: row.string("role"),
            sortOrder: row.int("sortOrder"), totalEmails: row.int("totalEmails"),
            unreadEmails: row.int("unreadEmails"),
            isSubscribed: row.int("isSubscribed").map { $0 != 0 },
            myRights: decode(MailboxRights.self, row.string("myRights"))
        )
    }

    // MARK: - Envelopes

    func upsertEnvelopes(_ emails: [Email], account: String) throws {
        guard !emails.isEmpty else { return }
        let database = try requireDB(writingFor: account)
        let touched = try database.transaction { try Self.upsert(envelopes: emails, account: account, in: database) }
        notify(MailStoreChange(accountId: account, mailboxIds: touched))
    }

    /// One `Email/changes` step: the changed mails and the state they lead to, committed
    /// together. `commitBackfillPage` and `replaceEnvelopes` rely on that to notice a step
    /// that overtook their own request.
    func applyEmailChanges(upserted: [Email], removed: [String], newState: String, account: String) throws {
        let database = try requireDB(writingFor: account)
        let touched: Set<String> = try database.transaction {
            if !removed.isEmpty { try Self.remove(ids: removed, account: account, in: database) }
            let touched = try Self.upsert(envelopes: upserted, account: account, in: database)
            try Self.setState(newState, account: account, key: "Email", in: database)
            return touched
        }
        guard !upserted.isEmpty || !removed.isEmpty else { return }
        // Empty means every mailbox: where the removed mails were is no longer known.
        notify(MailStoreChange(accountId: account, mailboxIds: removed.isEmpty ? touched : []))
    }

    /// Stores a page of the first complete read together with its progress - unless the
    /// account's `Email` state or this mailbox's progress has moved on since the page was
    /// requested. The page may then list mails that have been deleted in the meantime, which
    /// no later delta would report again. `total` is nil once it is of no more use.
    /// Returns whether it was stored.
    func commitBackfillPage(
        _ emails: [Email], total: Int?, progress: String, account: String, mailboxId: String,
        ifEmailState emailState: String?, ifProgress previous: String?
    ) throws -> Bool {
        let database = try requireDB(writingFor: account)
        let key = Self.backfillKey(mailboxId)
        let touched: Set<String>? = try database.transaction {
            guard try Self.state(account: account, key: "Email", in: database) == emailState,
                  try Self.state(account: account, key: key, in: database) == previous else { return nil }
            let touched = try Self.upsert(envelopes: emails, account: account, in: database)
            try Self.setState(total.map(String.init), account: account, key: "total:\(mailboxId)", in: database)
            try Self.setState(progress, account: account, key: key, in: database)
            return touched
        }
        guard let touched else { return false }
        if !emails.isEmpty { notify(MailStoreChange(accountId: account, mailboxIds: touched)) }
        return true
    }

    /// Makes the cache show `emails` for `ids`; ids without a mail are removed. Same
    /// condition on the `Email` state as `commitBackfillPage`.
    func replaceEnvelopes(
        ids: [String], with emails: [Email], account: String, ifEmailState emailState: String?
    ) throws -> Bool {
        let database = try requireDB(writingFor: account)
        let found = Set(emails.map(\.id))
        let missing = ids.filter { !found.contains($0) }
        let stored: Bool = try database.transaction {
            guard try Self.state(account: account, key: "Email", in: database) == emailState else { return false }
            if !missing.isEmpty { try Self.remove(ids: missing, account: account, in: database) }
            _ = try Self.upsert(envelopes: emails, account: account, in: database)
            return true
        }
        if stored { notify(MailStoreChange(accountId: account)) }
        return stored
    }

    /// Returns every mailbox the mails are in now or were in before, so that the list a mail
    /// has left reloads as well.
    private static func upsert(
        envelopes emails: [Email], account: String, in database: SQLDatabase
    ) throws -> Set<String> {
        // Resolved once per batch rather than once per envelope: which mailbox ids are
        // "sent"/"junk" doesn't change within it.
        let roleMailboxIds = try roleMailboxIds(account: account, in: database)
        let pending = try pendingChanges(account: account, in: database)
        var touched: Set<String> = []
        for email in emails {
            var email = email
            var isDestroyed = false
            for change in pending[email.id] ?? [] {
                switch change {
                case let .setKeyword(keyword, value):
                    var keywords = email.keywords ?? [:]
                    if value { keywords[keyword] = true } else { keywords.removeValue(forKey: keyword) }
                    email.keywords = keywords
                case let .move(target, _):
                    email.mailboxIds = [target: true]
                case .destroy:
                    isDestroyed = true
                }
            }
            if isDestroyed {
                try remove(ids: [email.id], account: account, in: database)
                continue
            }
            touched.formUnion(
                try upsert(envelope: email, account: account, roleMailboxIds: roleMailboxIds, in: database)
            )
        }
        return touched
    }

    /// Changes still waiting in the outbox, by mail and in order. What the server sends
    /// doesn't contain them yet; storing it as is would undo them on screen until they have
    /// been played back.
    private static func pendingChanges(
        account: String, in database: SQLDatabase
    ) throws -> [String: [LocalChange]] {
        var result: [String: [LocalChange]] = [:]
        for operation in try database.query(
            "SELECT * FROM outbox WHERE account = ? ORDER BY seq ASC;", [account]
        ).compactMap(operation(from:)) {
            let change: LocalChange
            switch operation.kind {
            case .setKeyword:
                guard let keyword = operation.payload["keyword"] as? String else { continue }
                change = .setKeyword(keyword, value: operation.payload["value"] as? Bool ?? false)
            case .move, .trash:
                guard let mailboxId = operation.payload["mailboxId"] as? String else { continue }
                change = .move(toMailbox: mailboxId)
            case .destroy:
                change = .destroy
            case .copyToAccount:
                continue // Not applied locally either until the copy is confirmed.
            }
            for id in operation.emailIds { result[id, default: []].append(change) }
        }
        return result
    }

    /// Mailbox ids grouped by the roles `recordRecipients` weighs on: addresses sent
    /// to from the account's Sent mailbox, and senders to exclude because the server
    /// already filed the mail as Junk.
    private struct RoleMailboxIds {
        var sent: Set<String> = []
        var junk: Set<String> = []
    }

    private static func roleMailboxIds(account: String, in database: SQLDatabase) throws -> RoleMailboxIds {
        let rows = try database.query(
            "SELECT id, role FROM mailbox WHERE account = ? AND role IN ('sent', 'junk');", [account]
        )
        var result = RoleMailboxIds()
        for row in rows {
            guard let id = row.string("id"), let role = row.string("role") else { continue }
            if role == "sent" { result.sent.insert(id) } else if role == "junk" { result.junk.insert(id) }
        }
        return result
    }

    private static func upsert(
        envelope email: Email, account: String, roleMailboxIds: RoleMailboxIds, in database: SQLDatabase
    ) throws -> Set<String> {
        let rows = try database.query("""
            INSERT INTO envelope (
                account, id, blobId, threadId, subject, preview,
                fromJson, toJson, ccJson, mailboxIds, keywords,
                isUnread, isFlagged, hasAttachment, receivedAt
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (account, id) DO UPDATE SET
                blobId = excluded.blobId, threadId = excluded.threadId,
                subject = excluded.subject, preview = excluded.preview,
                fromJson = excluded.fromJson, toJson = excluded.toJson, ccJson = excluded.ccJson,
                mailboxIds = excluded.mailboxIds, keywords = excluded.keywords,
                isUnread = excluded.isUnread, isFlagged = excluded.isFlagged,
                hasAttachment = excluded.hasAttachment, receivedAt = excluded.receivedAt
            RETURNING rowid;
            """, [
                account, email.id, email.blobId, email.threadId, email.subject, email.preview,
                json(email.from), json(email.to), json(email.cc),
                json(email.mailboxIds), json(email.keywords),
                email.isUnread, email.isFlagged, email.hasAttachment ?? false,
                email.receivedAt,
            ])

        if let rowid = rows.first?.int("rowid") {
            try database.execute("DELETE FROM envelope_fts WHERE rowid = ?;", [rowid])
            let sender = (email.from ?? []).map { "\($0.name ?? "") \($0.email ?? "")" }.joined(separator: " ")
            try database.execute(
                "INSERT INTO envelope_fts (rowid, subject, sender, preview) VALUES (?, ?, ?, ?);",
                [rowid, email.subject ?? "", sender, email.preview ?? ""]
            )
        }

        var touched = Set(try database.query(
            "DELETE FROM mailbox_email WHERE account = ? AND emailId = ? RETURNING mailboxId;", [account, email.id]
        ).compactMap { $0.string("mailboxId") })
        for (mailboxId, isMember) in email.mailboxIds ?? [:] where isMember {
            touched.insert(mailboxId)
            try database.execute("""
                INSERT OR REPLACE INTO mailbox_email (account, mailboxId, emailId, receivedAt)
                VALUES (?, ?, ?, ?);
                """, [account, mailboxId, email.id, email.receivedAt])
        }

        try recordRecipients(for: email, account: account, roleMailboxIds: roleMailboxIds, in: database)
        return touched
    }

    /// Feeds the `recipient` suggestion index (see `knownRecipients`) from this
    /// envelope: addresses the account sent to (from its Sent mailbox) outrank
    /// senders of received mail, matching the plan's weighting. Junk-filed mail is
    /// excluded so spam senders don't turn into suggestions. Each email id
    /// contributes at most once (see `recipient_source`) - if a still-junk email gets
    /// re-upserted (flag toggle, re-sync) this re-checks and still skips it; once it
    /// stops being junk (rescued from spam) or genuinely contributes, later re-syncs
    /// of that same id are skipped for good.
    private static func recordRecipients(
        for email: Email, account: String, roleMailboxIds: RoleMailboxIds, in database: SQLDatabase
    ) throws {
        guard (try database.scalar(
            "SELECT COUNT(*) FROM recipient_source WHERE account = ? AND emailId = ?;", [account, email.id]
        ) ?? 0) == 0 else { return }

        let memberMailboxIds = Set((email.mailboxIds ?? [:]).filter(\.value).map(\.key))
        guard !memberMailboxIds.isEmpty, memberMailboxIds.isDisjoint(with: roleMailboxIds.junk) else { return }

        let isSentMessage = !memberMailboxIds.isDisjoint(with: roleMailboxIds.sent)
        let lastUsed = email.receivedAt ?? Date()
        var contributed = false
        if isSentMessage {
            for address in (email.to ?? []) + (email.cc ?? []) {
                try upsertRecipient(address, account: account, isSent: true, lastUsed: lastUsed, in: database)
                contributed = true
            }
        } else if let sender = email.from?.first {
            try upsertRecipient(sender, account: account, isSent: false, lastUsed: lastUsed, in: database)
            contributed = true
        }
        guard contributed else { return }

        try database.execute(
            "INSERT INTO recipient_source (account, emailId) VALUES (?, ?);", [account, email.id]
        )
    }

    private static func upsertRecipient(
        _ address: EmailAddress, account: String, isSent: Bool, lastUsed: Date, in database: SQLDatabase
    ) throws {
        guard let raw = address.email?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
        let emailLower = raw.lowercased()
        let name = address.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameLower = (name?.isEmpty == false) ? name!.lowercased() : nil
        try database.execute("""
            INSERT INTO recipient (account, emailLower, email, name, nameLower, isSent, frequency, lastUsedAt)
            VALUES (?, ?, ?, ?, ?, ?, 1, ?)
            ON CONFLICT (account, emailLower) DO UPDATE SET
                email = excluded.email,
                name = COALESCE(excluded.name, recipient.name),
                nameLower = COALESCE(excluded.nameLower, recipient.nameLower),
                isSent = MAX(recipient.isSent, excluded.isSent),
                frequency = recipient.frequency + 1,
                lastUsedAt = MAX(recipient.lastUsedAt, excluded.lastUsedAt);
            """, [account, emailLower, raw, name, nameLower, isSent, lastUsed])
    }

    func removeEnvelopes(ids: [String], account: String) throws {
        guard !ids.isEmpty else { return }
        let database = try requireDB()
        try database.transaction { try Self.remove(ids: ids, account: account, in: database) }
        notify(MailStoreChange(accountId: account))
    }

    private static func remove(ids: [String], account: String, in database: SQLDatabase) throws {
        let placeholders = sqlPlaceholders(ids.count)
        let args: [SQLBindable] = [account] + ids.map { $0 as SQLBindable }
        let rows = try database.query(
            "SELECT rowid FROM envelope WHERE account = ? AND id IN (\(placeholders));", args
        )
        for row in rows {
            if let rowid = row.int("rowid") {
                try database.execute("DELETE FROM envelope_fts WHERE rowid = ?;", [rowid])
            }
        }
        try database.execute("DELETE FROM envelope WHERE account = ? AND id IN (\(placeholders));", args)
        try database.execute("DELETE FROM mailbox_email WHERE account = ? AND emailId IN (\(placeholders));", args)
        try database.execute("DELETE FROM body WHERE account = ? AND id IN (\(placeholders));", args)
    }

    /// If the server can no longer compute a delta (`cannotCalculateChanges`), the
    /// local index might be incomplete - in that case all envelopes of the account are
    /// discarded and read in again. Bodies remain: JMAP email ids are stable, so a
    /// cached body still matches its mail. Commits `newState` along with it, so a page of an
    /// earlier read that is still on its way is not taken for part of the new one. Returns
    /// the mailboxes that had been read in, completely or in part.
    @discardableResult
    func resetEnvelopes(account: String, newState: String?) throws -> [String] {
        let database = try requireDB(writingFor: account)
        let mailboxIds: [String] = try database.transaction {
            let rows = try database.query("SELECT rowid FROM envelope WHERE account = ?;", [account])
            for row in rows {
                if let rowid = row.int("rowid") {
                    try database.execute("DELETE FROM envelope_fts WHERE rowid = ?;", [rowid])
                }
            }
            try database.execute("DELETE FROM envelope WHERE account = ?;", [account])
            try database.execute("DELETE FROM mailbox_email WHERE account = ?;", [account])
            let prefix = Self.backfillKey("")
            let keys = try database.query(
                "DELETE FROM sync_state WHERE account = ? AND key LIKE 'backfill:%' RETURNING key;", [account]
            ).compactMap { $0.string("key") }
            try Self.setState(newState, account: account, key: "Email", in: database)
            return keys.map { String($0.dropFirst(prefix.count)) }
        }
        notify(MailStoreChange(accountId: account))
        return mailboxIds
    }

    /// `sync_state` key for how far a mailbox has been read in (see SyncEngine.backfill).
    static func backfillKey(_ mailboxId: String) -> String { "backfill:\(mailboxId)" }

    func envelopes(account: String, mailboxId: String, limit: Int, offset: Int = 0) throws -> [Email] {
        let rows = try requireDB().query("""
            SELECT e.* FROM envelope e
            JOIN mailbox_email m ON m.account = e.account AND m.emailId = e.id
            WHERE m.account = ? AND m.mailboxId = ?
            ORDER BY m.receivedAt DESC, e.id DESC
            LIMIT ? OFFSET ?;
            """, [account, mailboxId, limit, offset])
        return rows.compactMap(Self.email(from:))
    }

    func envelopeCount(account: String, mailboxId: String) throws -> Int {
        try requireDB().scalar(
            "SELECT COUNT(*) FROM mailbox_email WHERE account = ? AND mailboxId = ?;",
            [account, mailboxId]
        ) ?? 0
    }

    func envelope(account: String, id: String) throws -> Email? {
        let rows = try requireDB().query(
            "SELECT * FROM envelope WHERE account = ? AND id = ? LIMIT 1;", [account, id]
        )
        return rows.first.flatMap(Self.email(from:))
    }

    /// A suggested compose recipient (see `knownRecipients`).
    struct KnownRecipient: Identifiable, Hashable {
        var email: String
        var name: String?
        var id: String { email }
    }

    /// Address suggestions for ComposeView's To/Cc/Bcc fields, ranked from the
    /// `recipient` index (see `recordRecipients`): addresses the account has sent to
    /// outrank senders of received mail, then by frequency and last use. An empty
    /// query returns the top-ranked recipients; otherwise the query matches anywhere
    /// in both the address and display name, so surnames and domains work as expected.
    func knownRecipients(account: String, query: String, limit: Int) throws -> [KnownRecipient] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let database = try requireDB()
        let rows: [SQLRow]
        if trimmed.isEmpty {
            rows = try database.query("""
                SELECT email, name FROM recipient
                WHERE account = ?
                ORDER BY isSent DESC, frequency DESC, lastUsedAt DESC
                LIMIT ?;
                """, [account, limit])
        } else {
            let pattern = "%\(Self.escapeLike(trimmed.lowercased()))%"
            rows = try database.query("""
                SELECT email, name FROM recipient
                WHERE account = ? AND (emailLower LIKE ? ESCAPE '\\' OR nameLower LIKE ? ESCAPE '\\')
                ORDER BY isSent DESC, frequency DESC, lastUsedAt DESC
                LIMIT ?;
                """, [account, pattern, pattern, limit])
        }
        return rows.compactMap { row in
            guard let email = row.string("email") else { return nil }
            return KnownRecipient(email: email, name: row.string("name"))
        }
    }

    private static func escapeLike(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// Offline full-text search over subject, sender, and preview text (FTS5).
    func search(
        account: String,
        mailboxId: String?,
        query: String,
        field: MailSearchField = .text,
        limit: Int
    ) throws -> [Email] {
        // Attachment names are only fetched with complete message details. The server
        // search still supports this field; returning no local approximation avoids
        // presenting unrelated FTS hits while that request is in flight.
        guard field != .attachmentName else { return [] }
        let terms = query
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .map { term -> String in
                let escaped = term.replacingOccurrences(of: "\"", with: "")
                return "\"\(escaped)\"*"
            }
        guard !terms.isEmpty else { return [] }
        let expression = terms.joined(separator: " AND ")
        let match: String
        switch field {
        case .text:
            match = expression
        case .sender:
            match = "sender : (\(expression))"
        case .subject:
            match = "subject : (\(expression))"
        case .attachmentName:
            return []
        }

        var sql = """
            SELECT e.* FROM envelope_fts f
            JOIN envelope e ON e.rowid = f.rowid
            """
        var args: [SQLBindable] = []
        if mailboxId != nil {
            sql += "\nJOIN mailbox_email m ON m.account = e.account AND m.emailId = e.id"
        }
        sql += "\nWHERE envelope_fts MATCH ? AND e.account = ?"
        args.append(match)
        args.append(account)
        if let mailboxId {
            sql += " AND m.mailboxId = ?"
            args.append(mailboxId)
        }
        sql += "\nORDER BY e.receivedAt DESC LIMIT ?;"
        args.append(limit)

        return try requireDB().query(sql, args).compactMap(Self.email(from:))
    }

    private static func email(from row: SQLRow) -> Email? {
        guard let id = row.string("id") else { return nil }
        var email = Email(id: id)
        email.blobId = row.string("blobId")
        email.threadId = row.string("threadId")
        email.subject = row.string("subject")
        email.preview = row.string("preview")
        email.from = decode([EmailAddress].self, row.string("fromJson"))
        email.to = decode([EmailAddress].self, row.string("toJson"))
        email.cc = decode([EmailAddress].self, row.string("ccJson"))
        email.mailboxIds = decode([String: Bool].self, row.string("mailboxIds"))
        email.keywords = decode([String: Bool].self, row.string("keywords"))
        email.hasAttachment = row.bool("hasAttachment")
        email.receivedAt = row.date("receivedAt")
        return email
    }

    // MARK: - Local (Optimistic) Changes

    enum LocalChange {
        case setKeyword(String, value: Bool)
        case move(toMailbox: String, toTrash: Bool = false)
        case destroy
    }

    /// Commits the optimistic cache change and its replay operation together.
    func applyAndEnqueue(_ change: LocalChange, ids: [String], account: String) throws {
        guard !ids.isEmpty else { return }
        let database = try requireDB(writingFor: account)
        let touched: Set<String> = try database.transaction {
            switch change {
            case let .setKeyword(keyword, value):
                try Self.setKeyword(keyword, value: value, ids: ids, account: account, in: database)
                try Self.insertOutbox(
                    kind: .setKeyword, emailIds: ids, payload: ["keyword": keyword, "value": value],
                    account: account, in: database
                )
                return []
            case let .move(target, toTrash):
                let touched = try Self.moveEmails(ids: ids, toMailbox: target, account: account, in: database)
                try Self.insertOutbox(
                    kind: toTrash ? .trash : .move, emailIds: ids, payload: ["mailboxId": target],
                    account: account, in: database
                )
                return touched
            case .destroy:
                try Self.remove(ids: ids, account: account, in: database)
                try Self.insertOutbox(kind: .destroy, emailIds: ids, payload: [:], account: account, in: database)
                return []
            }
        }
        notify(MailStoreChange(accountId: account, mailboxIds: touched))
    }

    private static func setKeyword(
        _ keyword: String, value: Bool, ids: [String], account: String, in database: SQLDatabase
    ) throws {
        for id in ids {
            let rows = try database.query(
                "SELECT keywords FROM envelope WHERE account = ? AND id = ?;", [account, id]
            )
            var keywords = decode([String: Bool].self, rows.first?.string("keywords")) ?? [:]
            if value { keywords[keyword] = true } else { keywords.removeValue(forKey: keyword) }
            try database.execute("""
                UPDATE envelope SET keywords = ?, isUnread = ?, isFlagged = ?
                WHERE account = ? AND id = ?;
                """, [
                    json(keywords), keywords["$seen"] != true, keywords["$flagged"] == true,
                    account, id,
                ])
        }
    }

    /// Moving like `Email/set` with fully replaced `mailboxIds`.
    func moveEmails(ids: [String], toMailbox target: String, account: String) throws {
        guard !ids.isEmpty else { return }
        let database = try requireDB()
        let touched = try database.transaction {
            try Self.moveEmails(ids: ids, toMailbox: target, account: account, in: database)
        }
        notify(MailStoreChange(accountId: account, mailboxIds: touched))
    }

    private static func moveEmails(
        ids: [String], toMailbox target: String, account: String, in database: SQLDatabase
    ) throws -> Set<String> {
        var touched: Set<String> = [target]
        for id in ids {
            let rows = try database.query(
                "SELECT mailboxIds, receivedAt FROM envelope WHERE account = ? AND id = ?;", [account, id]
            )
            guard let row = rows.first else { continue }
            let previous = decode([String: Bool].self, row.string("mailboxIds")) ?? [:]
            for (mailboxId, isMember) in previous where isMember { touched.insert(mailboxId) }
            try database.execute(
                "UPDATE envelope SET mailboxIds = ? WHERE account = ? AND id = ?;",
                [json([target: true]), account, id]
            )
            try database.execute(
                "DELETE FROM mailbox_email WHERE account = ? AND emailId = ?;", [account, id]
            )
            try database.execute("""
                INSERT OR REPLACE INTO mailbox_email (account, mailboxId, emailId, receivedAt)
                VALUES (?, ?, ?, ?);
                """, [account, target, id, row.double("receivedAt")])
        }
        return touched
    }

    func deleteEmails(ids: [String], account: String) throws {
        try removeEnvelopes(ids: ids, account: account)
    }

    // MARK: - Bodies

    /// Returns the complete mail from the cache and overlays current flags/mailboxes
    /// from the envelope - the body can be older than a read marker set in the
    /// meantime.
    func body(account: String, id: String) throws -> Email? {
        let database = try requireDB()
        let rows = try database.query(
            "SELECT detailJson FROM body WHERE account = ? AND id = ?;", [account, id]
        )
        guard let raw = rows.first?.string("detailJson"),
              var email = decode(Email.self, raw) else { return nil }
        try database.execute(
            "UPDATE body SET lastAccessAt = ? WHERE account = ? AND id = ?;", [Date(), account, id]
        )
        if let envelope = try envelope(account: account, id: id) {
            email.keywords = envelope.keywords
            email.mailboxIds = envelope.mailboxIds
        }
        return email
    }

    func storeBody(_ email: Email, account: String) throws {
        guard let raw = try? Self.encoder.encode(email),
              let text = String(data: raw, encoding: .utf8) else { return }
        let database = try requireDB(writingFor: account)
        try database.execute("""
            INSERT INTO body (account, id, detailJson, bytes, cachedAt, lastAccessAt)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT (account, id) DO UPDATE SET
                detailJson = excluded.detailJson, bytes = excluded.bytes,
                cachedAt = excluded.cachedAt, lastAccessAt = excluded.lastAccessAt;
            """, [account, email.id, text, raw.count, Date(), Date()])
    }

    func hasBody(account: String, id: String) throws -> Bool {
        (try requireDB().scalar(
            "SELECT COUNT(*) FROM body WHERE account = ? AND id = ?;", [account, id]
        ) ?? 0) > 0
    }

    /// The newest mails of a mailbox whose body isn't in the cache yet -
    /// the work queue for the prefetch (see SyncEngine.prefetchBodies).
    func idsMissingBody(account: String, mailboxId: String, limit: Int) throws -> [String] {
        let rows = try requireDB().query("""
            SELECT m.emailId AS emailId FROM mailbox_email m
            LEFT JOIN body b ON b.account = m.account AND b.id = m.emailId
            WHERE m.account = ? AND m.mailboxId = ? AND b.id IS NULL
            ORDER BY m.receivedAt DESC
            LIMIT ?;
            """, [account, mailboxId, limit])
        return rows.compactMap { $0.string("emailId") }
    }

    // MARK: - Attachments (Blobs)

    /// blobIds are immutable on the server side - a cache hit is always valid.
    func blobURL(account: String, blobId: String) throws -> URL? {
        let database = try requireDB()
        let rows = try database.query(
            "SELECT filename, name, type FROM blob WHERE account = ? AND blobId = ?;", [account, blobId]
        )
        guard let row = rows.first, let filename = row.string("filename"),
              let directory = blobDirectory,
              case let url = directory.appendingPathComponent(filename),
              FileManager.default.fileExists(atPath: url.path) else {
            // File gone (e.g. cleaned up by the system), remove the entry too.
            try database.execute("DELETE FROM blob WHERE account = ? AND blobId = ?;", [account, blobId])
            return nil
        }
        try database.execute(
            "UPDATE blob SET lastAccessAt = ? WHERE account = ? AND blobId = ?;", [Date(), account, blobId]
        )
        // Attachments cached before #71 sit under a bare cache id and would still
        // preview under it. Moving one into the new layout is a local rename, so it
        // works offline too - re-fetching the blob would not.
        guard !filename.contains("/") else { return url }
        return (try? migrateBlobLayout(at: url, row: row, account: account, blobId: blobId)) ?? url
    }

    /// Moves a pre-#71 blob file into a directory of its own, under the name the row
    /// already records. Returns the new URL, or throws and leaves the old file in
    /// place - a cached attachment that keeps the wrong name is still better than one
    /// that has gone missing.
    private func migrateBlobLayout(
        at url: URL, row: SQLRow, account: String, blobId: String
    ) throws -> URL {
        let database = try requireDB()
        guard let directory = blobDirectory else { return url }
        let filename = "\(Self.blobContainer(account: account, blobId: blobId))/"
            + AttachmentFilename.make(name: row.string("name"), type: row.string("type"))
        let target = directory.appendingPathComponent(filename)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.moveItem(at: url, to: target)
        try database.execute(
            "UPDATE blob SET filename = ? WHERE account = ? AND blobId = ?;", [filename, account, blobId]
        )
        return target
    }

    /// Names the directory a single cached attachment lives in. Unique per call, so
    /// it never collides with an entry already on disk - including the flat file of a
    /// pre-#71 row being migrated. `magnitude` rather than `abs`, which traps on
    /// `Int.min`; the hash is seeded per launch, so nothing rules that value out.
    private static func blobContainer(account: String, blobId: String) -> String {
        "\(("\(account)|\(blobId)").hashValue.magnitude)-\(UUID().uuidString.prefix(8))"
    }

    /// The item on disk that backs a blob row. Rows written since #71 store
    /// `<cache id>/<attachment name>`, so the *directory* has to go, not just the file
    /// in it; older rows store a bare file name. Either way this returns the cache id
    /// component, and only ever a real child of the blob directory: a row whose name
    /// began with a `..` segment would otherwise resolve to the *parent* of the whole
    /// cache, and this URL is handed straight to `removeItem`.
    private static func blobItem(for filename: String, in directory: URL) -> URL? {
        // split(omittingEmptySubsequences:) defaults to true, so "" and "/" yield nothing.
        guard let container = filename.split(separator: "/").first,
              container != ".", container != ".." else { return nil }
        return directory.appendingPathComponent(String(container))
    }

    /// Deletes the file of a blob row and returns whether it is gone. Only then may the
    /// row go too: it is the only record of the file and of whose it is.
    private func deleteBlobFile(_ filename: String?) -> Bool {
        guard let filename, let directory = blobDirectory,
              let item = Self.blobItem(for: filename, in: directory) else { return true }
        return Self.deleteItem(at: item)
    }

    private static func deleteItem(at url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch CocoaError.fileNoSuchFile {
            return true
        } catch {
            Logger.sync.error("Anhang konnte nicht gelöscht werden: \(String(describing: error), privacy: .private)")
            return false
        }
    }

    /// Deletes files no row refers to, for example after the app was ended between writing
    /// an attachment and recording it. Returns whether all of them are gone.
    @discardableResult
    func removeUnlistedBlobs() throws -> Bool {
        let database = try requireDB()
        guard let directory = blobDirectory else { return true }
        let listed = Set(try database.query("SELECT filename FROM blob;").compactMap { row in
            row.string("filename").flatMap { Self.blobItem(for: $0, in: directory)?.lastPathComponent }
        })
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return false }
        var allGone = true
        for name in names where !listed.contains(name) {
            if !Self.deleteItem(at: directory.appendingPathComponent(name)) { allGone = false }
        }
        return allGone
    }

    @discardableResult
    func storeBlob(_ data: Data, account: String, blobId: String, name: String, type: String) throws -> URL {
        let database = try requireDB(writingFor: account)
        guard let directory = blobDirectory else { throw SQLError.open(String(localized: "Blob-Verzeichnis fehlt")) }
        // The blobId can contain path characters - unusable as a file name. So the
        // cache id names a directory of its own and the attachment keeps its real name
        // *inside* it: the URL handed to QuickLook then ends in something the user
        // recognises, with an extension the system can type-check against (#71).
        let filename = "\(Self.blobContainer(account: account, blobId: blobId))/"
            + AttachmentFilename.make(name: name, type: type)
        let url = directory.appendingPathComponent(filename)
        // The upsert below replaces any row for this blobId, and with it the only
        // record of where the previous copy lived - so that copy goes first. If that
        // fails, `removeUnlistedBlobs()` gets it later.
        if let previous = try database.query(
            "SELECT filename FROM blob WHERE account = ? AND blobId = ?;", [account, blobId]
        ).first?.string("filename") {
            _ = deleteBlobFile(previous)
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        try database.execute("""
            INSERT INTO blob (account, blobId, filename, name, type, bytes, cachedAt, lastAccessAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (account, blobId) DO UPDATE SET
                filename = excluded.filename, name = excluded.name, type = excluded.type,
                bytes = excluded.bytes, cachedAt = excluded.cachedAt, lastAccessAt = excluded.lastAccessAt;
            """, [account, blobId, filename, name, type, data.count, Date(), Date()])
        return url
    }

    // MARK: - Sync States (RFC 8620 §5.2)

    func state(account: String, key: String) throws -> String? {
        try Self.state(account: account, key: key, in: requireDB())
    }

    private static func state(account: String, key: String, in database: SQLDatabase) throws -> String? {
        try database.query(
            "SELECT value FROM sync_state WHERE account = ? AND key = ?;", [account, key]
        ).first?.string("value")
    }

    /// Records the state an account starts from. Keeps one that is already there: it is the
    /// older one, and mails may have been read in on the strength of it.
    func setInitialState(_ value: String, account: String, key: String) throws {
        try requireDB(writingFor: account).execute(
            "INSERT OR IGNORE INTO sync_state (account, key, value) VALUES (?, ?, ?);", [account, key, value]
        )
    }

    func setState(_ value: String?, account: String, key: String) throws {
        try Self.setState(value, account: account, key: key, in: requireDB(writingFor: account))
    }

    private static func setState(
        _ value: String?, account: String, key: String, in database: SQLDatabase
    ) throws {
        guard let value else {
            try database.execute("DELETE FROM sync_state WHERE account = ? AND key = ?;", [account, key])
            return
        }
        try database.execute("""
            INSERT INTO sync_state (account, key, value) VALUES (?, ?, ?)
            ON CONFLICT (account, key) DO UPDATE SET value = excluded.value;
            """, [account, key, value])
    }

    // MARK: - Outbox

    @discardableResult
    func enqueue(kind: OutboxOperation.Kind, emailIds: [String], payload: [String: Any], account: String) throws -> Int64 {
        try Self.insertOutbox(kind: kind, emailIds: emailIds, payload: payload, account: account, in: requireDB(writingFor: account))
    }

    @discardableResult
    private static func insertOutbox(
        kind: OutboxOperation.Kind, emailIds: [String], payload: [String: Any], account: String, in database: SQLDatabase
    ) throws -> Int64 {
        let payloadJson = (try? JSONSerialization.data(withJSONObject: payload))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let idsJson = json(emailIds) ?? "[]"
        try database.execute("""
            INSERT INTO outbox (account, emailIds, kind, payload, createdAt) VALUES (?, ?, ?, ?, ?);
            """, [account, idsJson, kind.rawValue, payloadJson, Date()])
        return database.lastInsertRowId
    }

    func pendingOperations(account: String? = nil, limit: Int = 200) throws -> [OutboxOperation] {
        let database = try requireDB()
        let rows: [SQLRow]
        if let account {
            rows = try database.query(
                "SELECT * FROM outbox WHERE account = ? ORDER BY seq ASC LIMIT ?;", [account, limit]
            )
        } else {
            rows = try database.query("SELECT * FROM outbox ORDER BY seq ASC LIMIT ?;", [limit])
        }
        return rows.compactMap(Self.operation(from:))
    }

    private static func operation(from row: SQLRow) -> OutboxOperation? {
        guard let seq = row.int("seq"), let account = row.string("account"),
              let kindRaw = row.string("kind"), let kind = OutboxOperation.Kind(rawValue: kindRaw) else {
            return nil
        }
        let ids = decode([String].self, row.string("emailIds")) ?? []
        let payload = (row.string("payload")?.data(using: .utf8))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        return OutboxOperation(
            id: Int64(seq), accountId: account, emailIds: ids, kind: kind,
            payload: payload, attempts: row.int("attempts") ?? 0, lastError: row.string("lastError")
        )
    }

    func pendingOperationCount() throws -> Int {
        try requireDB().scalar("SELECT COUNT(*) FROM outbox;") ?? 0
    }

    /// Cross-account moves (kind: .copyToAccount) whose copy already exists in the
    /// target account but whose source side hasn't been removed yet - see
    /// SyncEngine.applyCopyToAccount. A direct, kind-filtered query rather than
    /// routing through pendingOperations(): this runs on every
    /// AppState.updateOutboxCount() call, i.e. after every single mutation, so it's
    /// worth not decoding every pending row of every other kind each time too.
    func duplicatePendingCount() throws -> Int {
        let rows = try requireDB().query(
            "SELECT payload FROM outbox WHERE kind = ?;", [OutboxOperation.Kind.copyToAccount.rawValue]
        )
        return rows.filter { row in
            let payload = (row.string("payload")?.data(using: .utf8))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            return payload["importedEmailId"] != nil
        }.count
    }

    func removeOperation(id: Int64) throws {
        try requireDB().execute("DELETE FROM outbox WHERE seq = ?;", [id])
    }

    func markOperationFailed(id: Int64, error: String) throws {
        try requireDB().execute(
            "UPDATE outbox SET attempts = attempts + 1, lastError = ? WHERE seq = ?;", [error, id]
        )
    }

    /// Merges fields into a pending operation's payload without touching the rest -
    /// used by the cross-account move (`.copyToAccount`) to record that the import
    /// half has completed (see `SyncEngine.applyCopyToAccount`), so a retry after the
    /// delete half fails resumes there instead of importing a second copy.
    func updateOperationPayload(id: Int64, merging fields: [String: Any]) throws {
        let database = try requireDB()
        let rows = try database.query("SELECT payload FROM outbox WHERE seq = ?;", [id])
        var payload = (rows.first?.string("payload")?.data(using: .utf8))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        for (key, value) in fields { payload[key] = value }
        let payloadJson = (try? JSONSerialization.data(withJSONObject: payload))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        try database.execute("UPDATE outbox SET payload = ? WHERE seq = ?;", [payloadJson, id])
    }

    // MARK: - Budget & Cleanup

    struct CacheUsage {
        var bodyBytes: Int
        var blobBytes: Int
        var envelopeCount: Int
        var bodyCount: Int
    }

    func usage() throws -> CacheUsage {
        let database = try requireDB()
        return CacheUsage(
            bodyBytes: try database.scalar("SELECT COALESCE(SUM(bytes), 0) FROM body;") ?? 0,
            blobBytes: try database.scalar("SELECT COALESCE(SUM(bytes), 0) FROM blob;") ?? 0,
            envelopeCount: try database.scalar("SELECT COUNT(*) FROM envelope;") ?? 0,
            bodyCount: try database.scalar("SELECT COUNT(*) FROM body;") ?? 0
        )
    }

    /// Evicts bodies and attachments by least-recently-used until both budgets are
    /// met. Envelopes are always kept - the list is meant to be complete offline.
    func enforceBudget(bodyBytes bodyBudget: Int, blobBytes blobBudget: Int) throws {
        let database = try requireDB()

        var bodyTotal = try database.scalar("SELECT COALESCE(SUM(bytes), 0) FROM body;") ?? 0
        if bodyTotal > bodyBudget {
            let rows = try database.query(
                "SELECT account, id, bytes FROM body ORDER BY lastAccessAt ASC;"
            )
            for row in rows where bodyTotal > bodyBudget {
                guard let account = row.string("account"), let id = row.string("id") else { continue }
                try database.execute("DELETE FROM body WHERE account = ? AND id = ?;", [account, id])
                bodyTotal -= row.int("bytes") ?? 0
            }
        }

        var blobTotal = try database.scalar("SELECT COALESCE(SUM(bytes), 0) FROM blob;") ?? 0
        if blobTotal > blobBudget {
            let rows = try database.query(
                "SELECT account, blobId, filename, bytes FROM blob ORDER BY lastAccessAt ASC;"
            )
            for row in rows where blobTotal > blobBudget {
                guard let account = row.string("account"), let blobId = row.string("blobId") else { continue }
                guard deleteBlobFile(row.string("filename")) else { continue }
                try database.execute("DELETE FROM blob WHERE account = ? AND blobId = ?;", [account, blobId])
                blobTotal -= row.int("bytes") ?? 0
            }
        }
    }

    /// "Empty offline storage": discards content, keeps the index. The list remains
    /// fully visible; only the mails need to be reloaded when opened.
    func clearContentCache() throws {
        let database = try requireDB()
        let deleted = try database.query("SELECT account, blobId, filename FROM blob;")
            .filter { deleteBlobFile($0.string("filename")) }
        try database.transaction {
            try database.execute("DELETE FROM body;")
            for row in deleted {
                try database.execute(
                    "DELETE FROM blob WHERE account = ? AND blobId = ?;", [row.string("account"), row.string("blobId")]
                )
            }
        }
        try removeUnlistedBlobs()
    }

    // MARK: - Mails Being Written

    /// Saves the content of a compose window, replacing what was saved for it before.
    /// Refused once one of its accounts has been removed.
    func saveComposeDraft(_ draft: ComposeDraft, attachments: [JMAPClient.OutgoingAttachment]) throws {
        guard !isRemoved(draft.senderAccountId) else { throw CancellationError() }
        let database = try requireDB(writingFor: draft.accountId)
        let id = draft.id.uuidString
        let json = String(decoding: try Self.encoder.encode(draft), as: UTF8.self)
        try database.transaction {
            try database.execute(
                "INSERT OR REPLACE INTO compose_draft (account, sender, id, json, updatedAt) VALUES (?, ?, ?, ?, ?);",
                [draft.accountId, draft.senderAccountId, id, json, Date()]
            )
            let saved = Set(try database.query(
                "SELECT id FROM compose_attachment WHERE draftId = ?;", [id]
            ).compactMap { $0.string("id") })
            let current = Set(attachments.map(\.id.uuidString))
            for removed in saved.subtracting(current) {
                try database.execute("DELETE FROM compose_attachment WHERE draftId = ? AND id = ?;", [id, removed])
            }
            for attachment in attachments where !saved.contains(attachment.id.uuidString) {
                guard case .data(let data) = attachment.content else { continue }
                try database.execute(
                    "INSERT INTO compose_attachment (account, draftId, id, data) VALUES (?, ?, ?, ?);",
                    [draft.accountId, id, attachment.id.uuidString, data]
                )
            }
        }
    }

    func deleteComposeDraft(id: UUID) throws {
        let database = try requireDB()
        try database.transaction {
            try database.execute("DELETE FROM compose_attachment WHERE draftId = ?;", [id.uuidString])
            try database.execute("DELETE FROM compose_draft WHERE id = ?;", [id.uuidString])
        }
    }

    /// The compose windows of these accounts that were open when the app ended, the one
    /// written in last first.
    func composeDrafts(accounts: Set<String>) throws -> [RestoredCompose] {
        let database = try requireDB()
        return try database.query("SELECT id, account, json FROM compose_draft ORDER BY updatedAt DESC;")
            .compactMap { row -> RestoredCompose? in
                guard let id = row.string("id"), let account = row.string("account"),
                      accounts.contains(account), !isRemoved(account), let json = row.string("json") else { return nil }
                let draft: ComposeDraft
                do {
                    draft = try Self.decoder.decode(ComposeDraft.self, from: Data(json.utf8))
                } catch {
                    Logger.sync.error("Gesicherter Entwurf ist nicht lesbar: \(String(describing: error), privacy: .private)")
                    return nil
                }
                let data = Dictionary(uniqueKeysWithValues: try database.query(
                    "SELECT id, data FROM compose_attachment WHERE draftId = ?;", [id]
                ).compactMap { row in row.string("id").map { ($0, row.data("data") ?? Data()) } })
                let attachments = draft.attachments.compactMap { attachment -> JMAPClient.OutgoingAttachment? in
                    let content: JMAPClient.OutgoingAttachment.Content
                    if let blobId = attachment.blobId {
                        content = .blob(id: blobId)
                    } else if let bytes = data[attachment.id.uuidString] {
                        content = .data(bytes)
                    } else {
                        return nil
                    }
                    return .init(
                        id: attachment.id, name: attachment.name, type: attachment.type,
                        size: attachment.size, content: content
                    )
                }
                return RestoredCompose(draft: draft, attachments: attachments)
            }
    }

    // MARK: - Account Removal

    enum RemovalError: Error {
        /// Attachment files could not be deleted. Their rows are kept for the next attempt.
        case attachmentsLeft
    }

    /// First half of removing an account: refuses further writes for it and leaves a marker
    /// on disk, both before this returns. Until `finishRemoval(account:)` has succeeded, the
    /// marker makes every later launch try again. A file rather than a table, so it can be
    /// written even while the database is locked or damaged.
    nonisolated func beginRemoval(account: String) {
        removedAccounts.withLock { _ = $0.insert(account) }
        let marker = removalMarker(for: account)
        do {
            try FileManager.default.createDirectory(
                at: marker.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(account.utf8).write(to: marker, options: .atomic)
        } catch {
            Logger.sync.error("Kontoentfernung konnte nicht vorgemerkt werden: \(String(describing: error), privacy: .private)")
        }
    }

    /// Second half: deletes everything cached for the account. Does nothing once the account
    /// has been added again, so a late call can't take the new data with it.
    func finishRemoval(account: String) throws {
        guard isRemoved(account) else { return }
        guard try deleteData(account: account) else { throw RemovalError.attachmentsLeft }
        try deleteRemovalMarker(for: account)
    }

    /// Lets an account that was removed earlier use the cache again. What is left of its old
    /// data goes first, together with the marker, so that no later attempt can hit the new
    /// data. If that fails, this throws and writes stay refused.
    func readmit(account: String) throws {
        guard isRemoved(account) else { return }
        // An attachment whose file can't be deleted doesn't stand in the way: it keeps its
        // row and belongs to the account again, and a blobId's content never changes.
        _ = try deleteData(account: account)
        try deleteRemovalMarker(for: account)
        removedAccounts.withLock { _ = $0.remove(account) }
    }

    /// Catches up on removals that were interrupted or failed. `configured` accounts are in
    /// use again (for example added on another device in the meantime) and get readmitted.
    func finishPendingRemovals(configured: Set<String> = []) {
        // Configured ones regardless of a marker: housekeeping may have finished the deletion
        // already, which on its own leaves the account refused.
        for account in configured.union(pendingRemovals()) {
            do {
                if configured.contains(account) {
                    try readmit(account: account)
                } else {
                    try finishRemoval(account: account)
                }
            } catch {
                Logger.sync.error("Maildaten eines entfernten Kontos noch nicht gelöscht: \(String(describing: error), privacy: .private)")
            }
        }
    }

    /// Accounts removed on another device: gone from the synced account list, while their
    /// mails are still here. Marks them for removal like `beginRemoval(account:)` does.
    ///
    /// A list that lacks an account proves nothing by itself: it can be an outdated version
    /// that iCloud is about to replace. So the account has to be missing at every launch over
    /// `absenceBeforeRemoval`, and at `launchesBeforeRemoval` of them. One launch that lists it
    /// starts the count over, and an empty list, which is also what an unreadable Keychain
    /// looks like, counts for nothing. Call once per launch.
    func markAbandonedAccounts(configured: Set<String>, now: Date = Date()) throws {
        guard !configured.isEmpty else { return }
        let database = try requireDB()
        let key = "missingSince"
        for account in configured {
            try database.execute("DELETE FROM sync_state WHERE account = ? AND key = ?;", [account, key])
        }
        let cached = try database.query(Self.cachedAccountsQuery).compactMap { $0.string("account") }
        for account in cached where !configured.contains(account) && !isRemoved(account) {
            // "<first launch without it> <number of launches without it>"
            let parts = (try Self.state(account: account, key: key, in: database) ?? "").split(separator: " ")
            let since = parts.first.flatMap { Double($0) } ?? now.timeIntervalSince1970
            let launches = (parts.last.flatMap { Int($0) } ?? 0) + 1
            if launches >= Self.launchesBeforeRemoval,
               now.timeIntervalSince1970 - since >= Self.absenceBeforeRemoval {
                beginRemoval(account: account)
            } else {
                try setState("\(since) \(launches)", account: account, key: key)
            }
        }
    }

    static let absenceBeforeRemoval: TimeInterval = 14 * 24 * 60 * 60
    static let launchesBeforeRemoval = 3

    private static let cachedAccountsQuery = """
        SELECT account FROM mailbox UNION SELECT account FROM envelope UNION SELECT account FROM body
        UNION SELECT account FROM blob UNION SELECT account FROM sync_state UNION SELECT account FROM outbox
        UNION SELECT account FROM recipient UNION SELECT account FROM compose_draft;
        """

    /// Removed accounts whose data has not been completely deleted yet.
    nonisolated func pendingRemovals() -> [String] {
        Self.markedAccounts(in: Self.markerDirectory(in: directory ?? Self.storageDirectory()))
    }

    private nonisolated func isRemoved(_ account: String) -> Bool {
        removedAccounts.withLock { $0.contains(account) }
    }

    /// Returns whether everything is gone. If not, only attachments are left, with the rows
    /// that lead to them.
    private func deleteData(account: String) throws -> Bool {
        let database = try requireDB()
        let blobs = try database.query("SELECT blobId, filename FROM blob WHERE account = ?;", [account])
        let deleted = blobs.filter { deleteBlobFile($0.string("filename")) }
        try database.transaction {
            for row in deleted {
                try database.execute(
                    "DELETE FROM blob WHERE account = ? AND blobId = ?;", [account, row.string("blobId")]
                )
            }
            try database.execute(
                "DELETE FROM envelope_fts WHERE rowid IN (SELECT rowid FROM envelope WHERE account = ?);", [account]
            )
            // Also mails started in another account that were to be sent from this one.
            try database.execute(
                "DELETE FROM compose_attachment WHERE draftId IN (SELECT id FROM compose_draft WHERE sender = ?);",
                [account]
            )
            try database.execute("DELETE FROM compose_draft WHERE sender = ?;", [account])
            for table in [
                "mailbox", "envelope", "mailbox_email", "body", "sync_state", "outbox",
                "recipient", "recipient_source", "compose_draft", "compose_attachment",
            ] {
                try database.execute("DELETE FROM \(table) WHERE account = ?;", [account])
            }
        }
        let unlistedGone = try removeUnlistedBlobs()
        // With `synchronous = NORMAL` a commit is only certain to survive a power failure
        // after a checkpoint, and the marker must not go before the data does.
        _ = try database.query("PRAGMA wal_checkpoint(TRUNCATE);")
        notify(MailStoreChange(accountId: account, touchedMailboxList: true))
        return deleted.count == blobs.count && unlistedGone
    }

    private static func markerDirectory(in storage: URL) -> URL {
        storage.appendingPathComponent("PendingRemovals", isDirectory: true)
    }

    /// One file per account, so that marking one and finishing another can't collide. Hashed,
    /// because an account key can contain characters a file name can't.
    private nonisolated func removalMarker(for account: String) -> URL {
        let name = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return Self.markerDirectory(in: directory ?? Self.storageDirectory()).appendingPathComponent(name)
    }

    private static func markedAccounts(in directory: URL) -> [String] {
        let markers = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )) ?? []
        return markers.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    private func deleteRemovalMarker(for account: String) throws {
        do {
            try FileManager.default.removeItem(at: removalMarker(for: account))
        } catch CocoaError.fileNoSuchFile {
            // Already gone, or it could not be written in the first place.
        }
    }
}

// MARK: - JSON Helpers

private func json<T: Encodable>(_ value: T?) -> String? {
    guard let value else { return nil }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    guard let data = try? encoder.encode(value) else { return nil }
    return String(data: data, encoding: .utf8)
}

private func decode<T: Decodable>(_ type: T.Type, _ raw: String?) -> T? {
    guard let raw, let data = raw.data(using: .utf8) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    return try? decoder.decode(T.self, from: data)
}
