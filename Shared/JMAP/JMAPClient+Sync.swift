import Foundation

/// Delta sync per RFC 8620 §5.2/§5.6: instead of fetching the complete list every time,
/// the client remembers a `state` per type and, next time, only asks for the
/// changes since then.
extension JMAPClient {
    /// `Email/get` can't handle an arbitrary number of ids at once (`maxObjectsInGet`, often 500).
    /// Envelopes are small, bodies aren't - hence two different chunk sizes.
    static let envelopeChunkSize = 200
    static let bodyChunkSize = 20

    struct ChangeSet {
        var created: [String] = []
        var updated: [String] = []
        var destroyed: [String] = []
        var newState: String
        var hasMoreChanges = false

        var upsertedIds: [String] { created + updated }
    }

    /// If the server throws `cannotCalculateChanges` (state too old), a delta is no
    /// longer possible and the caller must re-read the mailbox from scratch.
    static func isCannotCalculateChanges(_ error: Error) -> Bool {
        guard case JMAPError.method(let type, _) = error else { return false }
        return type == "cannotCalculateChanges"
    }

    /// Whether an error on a `/changes` request means the remembered state is
    /// unusable and needs to be re-established from scratch.
    ///
    /// The intended signal for this is `cannotCalculateChanges` (RFC 8620 §5.2) - but
    /// servers don't stick to it. On 28.08.2026, Stalwart responded to a `sinceState`
    /// from an earlier server installation with `forbidden: "You do not have access to
    /// account a"`: the old state internally referred to an account that no longer
    /// existed after the move between servers. The accountId
    /// sent along was verifiably correct (d/e/f/i), only the state was dead. Because
    /// only `cannotCalculateChanges` was handled, sync kept sending the same dead
    /// state endlessly for four accounts, and the mailboxes stayed permanently empty.
    ///
    /// Being generous here is safe: in the worst case, a complete re-read happens once.
    /// A genuine access problem doesn't disappear because of this - it then hits on the
    /// subsequent full fetch and gets reported normally.
    static func isUnusableChangeState(_ error: Error) -> Bool {
        guard case JMAPError.method(let type, _) = error else { return false }
        return ["cannotCalculateChanges", "forbidden", "invalidArguments", "notFound"].contains(type)
    }

    // MARK: - Mailboxes

    func fetchMailboxesWithState() async throws -> (mailboxes: [Mailbox], state: String?) {
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Mailbox/get", [
                "accountId": accountId,
                "ids": NSNull(),
                "properties": ["id", "name", "parentId", "role", "sortOrder", "totalEmails", "unreadEmails", "isSubscribed", "myRights"],
            ], "0"],
        ])
        let result = try response(responses, "Mailbox/get")
        return (try result.decodeList(Mailbox.self), result.args["state"] as? String)
    }

    /// Changed mailboxes since `state` - including the new objects in one go
    /// (`#ids` backreference to the `changes` result, RFC 8620 §3.7).
    func mailboxChanges(since state: String) async throws -> (changes: ChangeSet, upserted: [Mailbox]) {
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Mailbox/changes", ["accountId": accountId, "sinceState": state, "maxChanges": 500], "c"],
            ["Mailbox/get", [
                "accountId": accountId,
                "#ids": ["resultOf": "c", "name": "Mailbox/changes", "path": "/created"],
                "properties": ["id", "name", "parentId", "role", "sortOrder", "totalEmails", "unreadEmails", "isSubscribed", "myRights"],
            ], "gc"],
            ["Mailbox/get", [
                "accountId": accountId,
                "#ids": ["resultOf": "c", "name": "Mailbox/changes", "path": "/updated"],
                "properties": ["id", "name", "parentId", "role", "sortOrder", "totalEmails", "unreadEmails", "isSubscribed", "myRights"],
            ], "gu"],
        ])
        let changes = try Self.changeSet(from: response(responses, "Mailbox/changes"))
        var upserted: [Mailbox] = []
        for tag in ["gc", "gu"] {
            // Has to fail along with the `get`: the caller remembers `newState`, and these
            // changes would never be reported again.
            let match = try response(responses.filter { $0.tag == tag }, "Mailbox/get")
            upserted.append(contentsOf: try match.decodeList(Mailbox.self))
        }
        return (changes, upserted)
    }

    // MARK: - Emails

    /// Current `Email` state, without fetching any data. Captured before the first
    /// complete read of an account: everything that happens after is picked up by the
    /// next `Email/changes` call. The other way around (state captured only after the
    /// read), exactly the changes that happened during the read would be lost.
    func emailState() async throws -> String? {
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Email/get", ["accountId": accountId, "ids": [String]()], "s"],
        ])
        return try response(responses, "Email/get").args["state"] as? String
    }

    /// Changed emails since `state`. Returns only ids - the corresponding envelopes are
    /// fetched by `fetchEnvelopes(ids:)`, because the id set can be larger than a single
    /// `get` can handle.
    func emailChanges(since state: String, maxChanges: Int = 500) async throws -> ChangeSet {
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Email/changes", ["accountId": accountId, "sinceState": state, "maxChanges": maxChanges], "c"],
        ])
        return try Self.changeSet(from: response(responses, "Email/changes"))
    }

    private static func changeSet(from response: MethodResponse) throws -> ChangeSet {
        guard let newState = response.args["newState"] as? String else {
            throw JMAPError.invalid(String(localized: "newState fehlt in \(response.name)"))
        }
        return ChangeSet(
            created: response.args["created"] as? [String] ?? [],
            updated: response.args["updated"] as? [String] ?? [],
            destroyed: response.args["destroyed"] as? [String] ?? [],
            newState: newState,
            hasMoreChanges: response.args["hasMoreChanges"] as? Bool ?? false
        )
    }

    /// Envelopes (header data + preview) for known ids, chunk by chunk.
    /// Ids the server no longer knows about are missing from the result - that's not an error.
    func fetchEnvelopes(ids: [String]) async throws -> [Email] {
        let accountId = try await connectedAccountId()
        var result: [Email] = []
        for chunk in stride(from: 0, to: ids.count, by: Self.envelopeChunkSize) {
            let slice = Array(ids[chunk..<min(chunk + Self.envelopeChunkSize, ids.count)])
            let responses = try await call([
                ["Email/get", [
                    "accountId": accountId, "ids": slice, "properties": Self.listProperties,
                ], "g"],
            ])
            result.append(contentsOf: try response(responses, "Email/get").decodeList(Email.self))
        }
        return result
    }

    /// The mail in this mailbox whose raw message is exactly `raw`, nil if there is none.
    /// Compared byte for byte, because the caller removes the original on a match.
    func findEmail(inMailbox mailboxId: String, raw: Data) async throws -> String? {
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Email/query", [
                "accountId": accountId,
                // maxSize is exclusive (RFC 8621 §4.4.1).
                "filter": ["inMailbox": mailboxId, "minSize": raw.count, "maxSize": raw.count + 1] as [String: Any],
            ] as [String: Any], "q"],
        ])
        let ids = try response(responses, "Email/query").args["ids"] as? [String] ?? []
        for candidate in try await fetchEnvelopes(ids: ids) {
            guard let blobId = candidate.blobId else { continue }
            let data = try await downloadBlob(blobId: blobId, name: "message.eml", type: "message/rfc822")
            if data == raw { return candidate.id }
        }
        return nil
    }

    /// Complete emails including bodies - for prefetching several emails at once.
    func fetchEmailDetails(ids: [String]) async throws -> [Email] {
        let accountId = try await connectedAccountId()
        var result: [Email] = []
        for chunk in stride(from: 0, to: ids.count, by: Self.bodyChunkSize) {
            let slice = Array(ids[chunk..<min(chunk + Self.bodyChunkSize, ids.count)])
            let responses = try await call([
                ["Email/get", [
                    "accountId": accountId,
                    "ids": slice,
                    "properties": Self.detailProperties,
                    "bodyProperties": Self.bodyProperties,
                    "fetchHTMLBodyValues": true,
                    "fetchTextBodyValues": true,
                    "maxBodyValueBytes": 1_048_576,
                ], "g"],
            ])
            result.append(contentsOf: try response(responses, "Email/get").decodeList(Email.self))
        }
        return result
    }

    /// One page of a mailbox together with the `Email/get` state - the basis for the first,
    /// complete read of a mailbox (see SyncEngine.backfill).
    func queryEnvelopePage(
        mailboxId: String, position: Int, limit: Int
    ) async throws -> (emails: [Email], total: Int?, emailState: String?) {
        let accountId = try await connectedAccountId()
        let queryArgs: [String: Any] = [
            "accountId": accountId,
            "filter": ["inMailbox": mailboxId],
            "sort": [["property": "receivedAt", "isAscending": false]],
            "position": position,
            "limit": limit,
            "calculateTotal": true,
        ]
        let responses = try await call([
            ["Email/query", queryArgs, "q"],
            ["Email/get", [
                "accountId": accountId,
                "#ids": ["resultOf": "q", "name": "Email/query", "path": "/ids"],
                "properties": Self.listProperties,
            ], "g"],
        ])
        let query = try response(responses, "Email/query")
        let get = try response(responses, "Email/get")
        let emails = try get.decodeList(Email.self)
        let order = query.args["ids"] as? [String] ?? []
        let byId = Dictionary(emails.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sorted = order.compactMap { byId[$0] }
        return (
            sorted.count == emails.count ? sorted : emails,
            query.args["total"] as? Int,
            get.args["state"] as? String
        )
    }

    /// Server-side full-text search - the local index only covers subject, sender and
    /// preview text, the server also searches the full body text.
    func searchEnvelopes(
        mailboxId: String?,
        text: String,
        field: MailSearchField = .text,
        limit: Int
    ) async throws -> [Email] {
        let accountId = try await connectedAccountId()
        var filter: [String: Any] = [field.rawValue: text]
        if let mailboxId { filter["inMailbox"] = mailboxId }
        let responses = try await call([
            ["Email/query", [
                "accountId": accountId,
                "filter": filter,
                "sort": [["property": "receivedAt", "isAscending": false]],
                "position": 0,
                "limit": limit,
            ], "q"],
            ["Email/get", [
                "accountId": accountId,
                "#ids": ["resultOf": "q", "name": "Email/query", "path": "/ids"],
                "properties": Self.listProperties,
            ], "g"],
        ])
        let query = try response(responses, "Email/query")
        let emails = try response(responses, "Email/get").decodeList(Email.self)
        let order = query.args["ids"] as? [String] ?? []
        let byId = Dictionary(emails.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sorted = order.compactMap { byId[$0] }
        return sorted.count == emails.count ? sorted : emails
    }
}
