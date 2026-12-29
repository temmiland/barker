import Foundation
import os

enum JMAPError: LocalizedError {
    case badURL
    case unauthorized
    case http(Int)
    case invalid(String)
    case method(type: String, description: String?)
    case noMailAccount
    /// The server refers to addresses the user hasn't approved for this account's
    /// password (see `CredentialPolicy`). Nothing was sent there.
    case unapprovedOrigins([CredentialOrigin])

    var errorDescription: String? {
        switch self {
        case .badURL:
            return String(localized: "Ungültige Serveradresse.")
        case .unauthorized:
            return String(localized: "Anmeldung fehlgeschlagen. Bitte E-Mail-Adresse und Passwort prüfen.")
        case .http(let code):
            return String(localized: "Der Server hat mit Fehler \(code) geantwortet.")
        case .invalid(let why):
            return String(localized: "Unerwartete Antwort vom Server: \(why)")
        case .method(let type, let description):
            return description.map { "\($0) (\(type))" } ?? String(localized: "JMAP-Fehler: \(type)")
        case .noMailAccount:
            return String(localized: "Dieses Konto stellt kein JMAP-Mail-Postfach bereit.")
        case .unapprovedOrigins(let origins):
            let list = origins.map(\.description).joined(separator: ", ")
            return String(localized: "Der Server verweist auf nicht freigegebene Adressen: \(list)")
        }
    }
}

/// A blob is larger than the caller of `JMAPClient.downloadBlob` allowed.
struct BlobTooLargeError: Error {}

extension JMAPError {
    /// JMAP error types that only mean "not right now": RFC 8620 names a later attempt as
    /// the way out of `serverUnavailable` (§3.6.2) and `rateLimit` (§5.3). `serverFail`
    /// is deliberately missing - there the RFC expects the same call to fail again.
    static let temporaryMethodErrorTypes: Set<String> = ["serverUnavailable", "rateLimit"]

    /// Whether sending the same request again can never succeed: the server understood it
    /// and refused it - as a method or per-object rejection (`notUpdated`, `notDestroyed`,
    /// …) that isn't explicitly temporary, or as a malformed (400) or oversized (413)
    /// request. Everything else may work on the next try: transport errors, 5xx, 401 until
    /// the password is fixed, and 403/404, which can just as well come from a misrouted
    /// proxy as from the request itself - treating those as final would throw away every
    /// queued offline change. An unapproved address works once the user approves it.
    var isPermanent: Bool {
        switch self {
        case .method(let type, _):
            return !Self.temporaryMethodErrorTypes.contains(type)
        case .http(let status):
            return status == 400 || status == 413
        case .badURL, .unauthorized, .invalid, .noMailAccount, .unapprovedOrigins:
            return false
        }
    }

    /// The JMAP error type, e.g. `notFound` - nil for errors that aren't a server's answer.
    var methodErrorType: String? {
        if case .method(let type, _) = self { return type }
        return nil
    }
}

/// Follows redirects (e.g. /.well-known/jmap -> /jmap/session) and re-attaches the
/// Authorization header, which URLSession drops on redirects.
/// Without this, servers like Stalwart return an anonymous session with no mail account.
///
/// Only origins in `credentials` get the header. A redirect to any other one isn't
/// followed: a session document from there would decide where the password goes next, and
/// a repeated POST would hand over its content. The redirect response itself then
/// reaches the caller, where `JMAPClient.check` turns it into `unapprovedOrigins`.
final class AuthRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let credentials: CredentialPolicy
    private let authValue: String
    private let followsElsewhereAnonymously: Bool

    /// - Parameter followsElsewhereAnonymously: Follow a redirect to an unapproved origin
    ///   after all, but without the password. For downloads: servers hand those off to
    ///   storage behind a pre-signed address, which needs no login.
    init(credentials: CredentialPolicy, authValue: String, followsElsewhereAnonymously: Bool = false) {
        self.credentials = credentials
        self.authValue = authValue
        self.followsElsewhereAnonymously = followsElsewhereAnonymously
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(redirected(request))
    }

    /// The request to follow a redirect with, nil to not follow it.
    func redirected(_ request: URLRequest) -> URLRequest? {
        var request = request
        if credentials.allows(request.url) {
            request.setValue(authValue, forHTTPHeaderField: "Authorization")
            return request
        }
        guard followsElsewhereAnonymously else { return nil }
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        return request
    }
}

/// Minimal JMAP client (RFC 8620 Core + RFC 8621 Mail) with HTTP Basic Auth.
///
/// One client per account is shared by everything talking to that account at the same
/// time (EventSource stream, refresh, message list, reading pane). Its only mutable
/// state, the discovered session, therefore lives behind `sessionState`'s lock, which is
/// what makes the `@unchecked Sendable` hold.
final class JMAPClient: @unchecked Sendable {
    static let usingCoreMail = ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"]
    static let usingSubmission = usingCoreMail + ["urn:ietf:params:jmap:submission"]

    static let listProperties = [
        "id", "blobId", "threadId", "mailboxIds", "keywords", "hasAttachment",
        "from", "to", "cc", "subject", "receivedAt", "preview",
    ]
    static let detailProperties = listProperties + [
        "bcc", "replyTo", "messageId", "inReplyTo", "references",
        "bodyValues", "textBody", "htmlBody", "attachments",
    ]
    static let bodyProperties = [
        "partId", "blobId", "size", "name", "type", "disposition", "cid",
        "header:Content-Type:asText",
    ]

    let host: String
    let email: String
    private let password: String
    private let authValue: String
    private let http: URLSession
    /// Uploads, downloads and the event stream: they may take as long as they need, as long
    /// as something keeps arriving. `http` ends every request after two minutes, which cut
    /// off large attachments on a slow connection and each event stream.
    private let transfers: URLSession
    private let credentials: CredentialPolicy

    private struct SessionState {
        var session: JMAPSession?
        var accountId = ""
        /// The discovery in flight, if any - concurrent callers wait for it instead of
        /// each starting their own.
        var connecting: Task<Void, Error>?
        /// Unapproved origins requests were redirected to. The session doesn't name
        /// these, so they are remembered as they come up.
        var redirectOrigins: Set<CredentialOrigin> = []
    }

    private let sessionState = OSAllocatedUnfairLock(initialState: SessionState())

    /// The session of the last successful `connect()`, nil before the first one.
    var session: JMAPSession? { sessionState.withLock { $0.session } }

    /// The account's JMAP `accountId`, "" before the first successful `connect()`.
    var accountId: String { sessionState.withLock { $0.accountId } }

    /// - Parameter approvedOrigins: Origins besides `host` the user allowed the password
    ///   to go to. Without them, requests there fail with `JMAPError.unapprovedOrigins` -
    ///   use `init(account:)` for a stored account, it brings them along.
    init(host: String, email: String, password: String, approvedOrigins: Set<CredentialOrigin> = []) {
        self.host = host
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ \n"))
        self.email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
        self.authValue = "Basic " + Data("\(self.email):\(password)".utf8).base64EncodedString()
        self.credentials = CredentialPolicy(
            home: Self.baseURL(host: self.host).flatMap { CredentialOrigin($0) }, approved: approvedOrigins
        )
        let redirects = AuthRedirectDelegate(credentials: self.credentials, authValue: self.authValue)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        self.http = URLSession(configuration: config, delegate: redirects, delegateQueue: nil)
        let transferConfig = URLSessionConfiguration.ephemeral
        transferConfig.timeoutIntervalForRequest = 60
        self.transfers = URLSession(configuration: transferConfig, delegate: redirects, delegateQueue: nil)
    }

    convenience init(account: StoredAccount) {
        self.init(
            host: account.host, email: account.email, password: account.password,
            approvedOrigins: account.approvedCredentialOrigins
        )
    }

    deinit {
        http.finishTasksAndInvalidate()
        transfers.finishTasksAndInvalidate()
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = date(from: raw) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: String(localized: "Ungültiges Datum: \(raw)"))
        }
        return decoder
    }()

    static let iso8601 = ISO8601DateFormatter()

    private static let iso8601Fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Reads a JMAP `Date`/`UTCDate`, which may carry fractional seconds (RFC 8620 §1.4).
    static func date(from raw: String) -> Date? {
        iso8601.date(from: raw) ?? iso8601Fractional.date(from: raw)
    }

    // MARK: - HTTP basics

    /// Plain HTTP is only for this machine itself - the bundled mock server: `localhost`,
    /// a 127.x address or `[::1]`, with or without a port. Matched exactly, so a name like
    /// `localhost.example.com` or `127.0.0.1.example.com` still goes over HTTPS.
    static func usesPlainHTTP(host: String) -> Bool {
        let name: Substring
        if host.hasPrefix("[") {
            name = host.dropFirst().prefix { $0 != "]" }
        } else {
            name = host.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        }
        if name.lowercased() == "localhost" || name == "::1" { return true }
        let octets = name.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets[0] == "127" && octets.allSatisfy { UInt8($0) != nil }
    }

    private static func baseURL(host: String) -> URL? {
        URL(string: "\(usesPlainHTTP(host: host) ? "http" : "https")://\(host)")
    }

    private var baseURL: URL? { Self.baseURL(host: host) }

    /// The origins this account's server refers to that the user hasn't approved: the
    /// addresses named by the session, and the targets of redirects that weren't
    /// followed. Requests there fail until `setApprovedOrigins` includes them.
    var unapprovedOrigins: [CredentialOrigin] {
        let (session, redirects) = sessionState.withLock { ($0.session, $0.redirectOrigins) }
        let named = [session?.apiUrl, session?.downloadUrl, session?.uploadUrl, session?.eventSourceUrl]
            .compactMap { address -> CredentialOrigin? in
                // Up to the first placeholder - these are URI templates.
                guard let address, let baseURL,
                      let url = URL(string: String(address.prefix { $0 != "{" }), relativeTo: baseURL)
                else { return nil }
                return CredentialOrigin(url)
            }
        return redirects.union(named).filter { !credentials.allows($0) }.sorted()
    }

    /// Replaces the origins approved besides `host`; applies to running requests' next
    /// redirect as well.
    func setApprovedOrigins(_ origins: Set<CredentialOrigin>) {
        credentials.setApproved(origins)
    }

    /// The session names the API, upload, download and event stream addresses itself, so
    /// each one is checked before the password goes there.
    private func makeRequest(_ url: URL, method: String = "GET", body: Data? = nil) throws -> URLRequest {
        guard let origin = CredentialOrigin(url) else { throw JMAPError.badURL }
        guard credentials.allows(origin) else { throw JMAPError.unapprovedOrigins([origin]) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(authValue, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil {
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func check(_ response: URLResponse, body: Data? = nil) throws {
        guard let http = response as? HTTPURLResponse else {
            throw JMAPError.invalid(String(localized: "keine HTTP-Antwort"))
        }
        if let origin = unapprovedOrigin(behind: http) {
            sessionState.withLock { _ = $0.redirectOrigins.insert(origin) }
            throw JMAPError.unapprovedOrigins([origin])
        }
        if http.statusCode == 401 { throw JMAPError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            throw JMAPError.http(
                Self.exceedsConcurrencyLimit(status: http.statusCode, body: body) ? 429 : http.statusCode
            )
        }
    }

    /// The unapproved origin a response failed because of, if any: the target of a
    /// redirect `AuthRedirectDelegate` didn't follow, or the server that wants a login
    /// after a download was redirected there without one.
    private func unapprovedOrigin(behind response: HTTPURLResponse) -> CredentialOrigin? {
        let url: URL?
        switch response.statusCode {
        case 300..<400:
            url = response.value(forHTTPHeaderField: "Location")
                .flatMap { URL(string: $0, relativeTo: response.url) }
        case 401:
            url = response.url
        default:
            return nil
        }
        guard let origin = url.flatMap({ CredentialOrigin($0) }), !credentials.allows(origin) else { return nil }
        return origin
    }

    /// Too many requests or uploads at once are reported as a request-level `limit` error
    /// (RFC 8620 §3.6.1), which can arrive as a plain 400 - although, unlike a malformed
    /// request, the same request goes through a moment later.
    static func exceedsConcurrencyLimit(status: Int, body: Data?) -> Bool {
        guard status == 400, let body,
              let problem = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              problem["type"] as? String == "urn:ietf:params:jmap:error:limit",
              let limit = problem["limit"] as? String else { return false }
        return limit.hasPrefix("maxConcurrent")
    }

    // MARK: - Session-Discovery

    /// (Re)discovers the session. Callers arriving while a discovery is in flight share
    /// it; the session and its accountId are only published together, after success -
    /// a failed discovery leaves the previous session in place.
    func connect() async throws {
        let discovery = sessionState.withLock { state -> Task<Void, Error> in
            if let running = state.connecting { return running }
            let task = Task { try await self.discoverSession() }
            state.connecting = task
            return task
        }
        defer {
            sessionState.withLock { state in
                if state.connecting == discovery { state.connecting = nil }
            }
        }
        try await discovery.value
    }

    private func discoverSession() async throws {
        guard let baseURL, let url = URL(string: "/.well-known/jmap", relativeTo: baseURL) else {
            throw JMAPError.badURL
        }
        let (data, response) = try await http.data(for: makeRequest(url))
        try check(response)
        let session = try Self.decoder.decode(JMAPSession.self, from: data)
        guard let account = Self.mailAccountId(in: session, login: email) else {
            // Servers like Stalwart don't return a 401 when login is missing or wrong,
            // but an anonymous session (200) with an empty username and no accounts.
            if (session.username ?? "").isEmpty {
                throw JMAPError.unauthorized
            }
            throw JMAPError.noMailAccount
        }
        sessionState.withLock { state in
            state.session = session
            state.accountId = account
        }
    }

    /// The current session and its accountId - read together, so they always come from
    /// the same discovery - connecting first if there is none yet.
    private func connectedSession() async throws -> (session: JMAPSession, accountId: String) {
        func current() -> (session: JMAPSession, accountId: String)? {
            sessionState.withLock { state in state.session.map { ($0, state.accountId) } }
        }
        if let current = current() { return current }
        try await connect()
        guard let connected = current() else { throw JMAPError.badURL }
        return connected
    }

    /// Ensures a session exists, and returns the accountId afterwards.
    ///
    /// Callers that write `"accountId": accountId` directly into their methodCalls array
    /// thereby read the *current* value of the property at the time of the array literal -
    /// that happens synchronously, before `call()` even runs and, if needed, catches up by
    /// calling `connect()` there. With a fresh client that has never connected (accountId
    /// is then `""`), this meant an empty accountId was sent to the server on the very
    /// first call, even though `call()` would dutifully have connected shortly after - just
    /// too late. First observed on 28.08.2026 with `refreshMailboxes()` after a cold start,
    /// worked around there with an explicit `try? await client.connect()` beforehand; this
    /// helper applies the same safeguard uniformly to all 27 call sites that use
    /// `"accountId": accountId`.
    func connectedAccountId() async throws -> String {
        try await connectedSession().accountId
    }

    /// The user's own mail account within the session (RFC 8620 §2).
    ///
    /// This used to read `session.primaryAccounts?[mail] ?? session.accounts?.keys.sorted().first`.
    /// That fallback is dangerously wrong: `accounts` contains **all** accounts visible in
    /// this session, including other people's and shared ones, and the ids are not sorted -
    /// "alphabetically first" is not a meaningful criterion. On a Stalwart server this caused
    /// four out of five accounts to land on `"a"` (the first account ever created on the
    /// server) on 28.08.2026, and every request failed with
    /// `forbidden: "You do not have access to account a"`, i.e. mailboxes stayed empty.
    /// Instead, this specifically looks for the personal account that supports mail;
    /// candidates are walked in id-sorted order so the choice doesn't depend on the
    /// dictionary's arbitrary ordering when there are multiple matches.
    static func mailAccountId(in session: JMAPSession, login: String) -> String? {
        // Only trust primaryAccounts if the named account is actually present in the
        // session - if it points nowhere, the value is unusable and the search below
        // gives the better result.
        if let primary = session.primaryAccounts?["urn:ietf:params:jmap:mail"],
           session.accounts == nil || session.accounts?[primary] != nil {
            return primary
        }
        guard let accounts = session.accounts, !accounts.isEmpty else { return nil }
        // Notable enough to log: without primaryAccounts, the assignment is a guess.
        Logger.accounts.notice("\(login, privacy: .private): Session ohne primaryAccounts[mail], wähle aus \(accounts.keys.sorted(), privacy: .private)")
        let byId = accounts.sorted { $0.key < $1.key }
        let wanted = login.lowercased()
        // 1. personal mail account whose name matches the login address
        if let exact = byId.first(where: {
            $0.value.isPersonal == true && $0.value.supportsMail
                && $0.value.name?.lowercased() == wanted
        }) { return exact.key }
        // 2. any personal mail account
        if let personal = byId.first(where: { $0.value.isPersonal == true && $0.value.supportsMail }) {
            return personal.key
        }
        // 3. any account that supports mail - only here does the order become arbitrary
        return byId.first(where: { $0.value.supportsMail })?.key
    }

    // MARK: - Generic JMAP request

    struct MethodResponse {
        let name: String
        let tag: String
        let args: [String: Any]

        func decodeList<T: Decodable>(_ type: T.Type, key: String = "list") throws -> [T] {
            guard let raw = args[key] else { return [] }
            let data = try JSONSerialization.data(withJSONObject: raw)
            return try JMAPClient.decoder.decode([T].self, from: data)
        }
    }

    @discardableResult
    func call(_ methodCalls: [[Any]], using: [String] = JMAPClient.usingCoreMail) async throws -> [MethodResponse] {
        let session = try await connectedSession().session
        guard let baseURL,
              let apiURL = URL(string: session.apiUrl, relativeTo: baseURL) else {
            throw JMAPError.badURL
        }
        let payload: [String: Any] = ["using": using, "methodCalls": methodCalls]
        // withoutEscapingSlashes: otherwise JSONSerialization turns this into "Mailbox\/get",
        // which Stalwart's JMAP parser rejects with 400 (notRequest).
        let body = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        let (data, response) = try await http.data(for: makeRequest(apiURL, method: "POST", body: body))
        try check(response, body: data)
        guard let top = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = top["methodResponses"] as? [[Any]] else {
            throw JMAPError.invalid(String(localized: "methodResponses fehlt"))
        }
        return raw.compactMap { entry in
            guard entry.count == 3,
                  let name = entry[0] as? String,
                  let args = entry[1] as? [String: Any],
                  let tag = entry[2] as? String else { return nil }
            return MethodResponse(name: name, tag: tag, args: args)
        }
    }

    func response(_ responses: [MethodResponse], _ name: String) throws -> MethodResponse {
        if let match = responses.first(where: { $0.name == name }) { return match }
        if let error = responses.first(where: { $0.name == "error" }) {
            throw JMAPError.method(
                type: error.args["type"] as? String ?? "unbekannt",
                description: error.args["description"] as? String
            )
        }
        throw JMAPError.invalid(String(localized: "\(name) fehlt in der Antwort"))
    }

    func throwIfRejected(_ response: MethodResponse, key: String, id: String) throws {
        guard let rejected = response.args[key] as? [String: Any],
              let info = rejected[id] as? [String: Any] else { return }
        throw JMAPError.method(
            type: info["type"] as? String ?? "serverFail",
            description: info["description"] as? String
        )
    }

    // MARK: - Mailboxes

    func fetchMailboxes() async throws -> [Mailbox] {
        // `properties` given explicitly instead of omitted: per RFC 8620 §5.1 a server
        // should return all properties anyway, but `unreadEmails`/`totalEmails` are
        // non-trivial, potentially expensive per-mailbox aggregates - without an explicit
        // request they weren't reliably included by the server, which left the badge in
        // MailboxListView empty.
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Mailbox/get", [
                "accountId": accountId,
                "ids": NSNull(),
                "properties": ["id", "name", "parentId", "role", "sortOrder", "totalEmails", "unreadEmails", "isSubscribed", "myRights"],
            ], "0"],
        ])
        return try response(responses, "Mailbox/get").decodeList(Mailbox.self)
    }

    /// Creates a new mailbox (RFC 8621 §2.5). `parentId: nil` creates it at the top
    /// level. The server doesn't necessarily return all properties on `create` -
    /// the result is therefore assembled locally from the input; AppState.createMailbox
    /// calls refreshMailboxes() afterwards anyway, which reloads the complete data.
    @discardableResult
    func createMailbox(name: String, parentId: String?) async throws -> Mailbox {
        let accountId = try await connectedAccountId()
        let createArgs: [String: Any] = ["name": name, "parentId": parentId ?? NSNull(), "isSubscribed": true]
        let responses = try await call([
            ["Mailbox/set", ["accountId": accountId, "create": ["box": createArgs]], "0"],
        ])
        let result = try response(responses, "Mailbox/set")
        try throwIfRejected(result, key: "notCreated", id: "box")
        guard let created = (result.args["created"] as? [String: Any])?["box"] as? [String: Any],
              let id = created["id"] as? String else {
            throw JMAPError.invalid(String(localized: "Postfach wurde vom Server nicht bestätigt."))
        }
        return Mailbox(id: id, name: name, parentId: parentId, role: nil, sortOrder: created["sortOrder"] as? Int, totalEmails: 0, unreadEmails: 0)
    }

    func updateMailbox(id: String, patch: [String: Any]) async throws {
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Mailbox/set", ["accountId": accountId, "update": [id: patch]], "0"],
        ])
        let result = try response(responses, "Mailbox/set")
        try throwIfRejected(result, key: "notUpdated", id: id)
        guard (result.args["updated"] as? [String: Any])?.keys.contains(id) == true else {
            throw JMAPError.invalid(String(localized: "Postfachänderung wurde vom Server nicht bestätigt."))
        }
    }

    func deleteMailbox(id: String) async throws {
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Mailbox/set", ["accountId": accountId, "destroy": [id],
                             "onDestroyRemoveEmails": true], "0"],
        ])
        let result = try response(responses, "Mailbox/set")
        try throwIfRejected(result, key: "notDestroyed", id: id)
        guard (result.args["destroyed"] as? [String])?.contains(id) == true else {
            throw JMAPError.invalid(String(localized: "Löschen wurde vom Server nicht bestätigt."))
        }
    }

    // MARK: - Emails

    func queryEmails(mailboxId: String?, search: String?, position: Int, limit: Int) async throws -> (emails: [Email], total: Int?) {
        let accountId = try await connectedAccountId()
        var filter: [String: Any] = [:]
        if let mailboxId { filter["inMailbox"] = mailboxId }
        if let search = search?.trimmingCharacters(in: .whitespacesAndNewlines), !search.isEmpty {
            filter["text"] = search
        }
        var queryArgs: [String: Any] = [
            "accountId": accountId,
            "sort": [["property": "receivedAt", "isAscending": false]],
            "position": position,
            "limit": limit,
            "calculateTotal": true,
        ]
        if !filter.isEmpty { queryArgs["filter"] = filter }
        let getArgs: [String: Any] = [
            "accountId": accountId,
            "#ids": ["resultOf": "q", "name": "Email/query", "path": "/ids"],
            "properties": Self.listProperties,
        ]
        let responses = try await call([
            ["Email/query", queryArgs, "q"],
            ["Email/get", getArgs, "g"],
        ])
        let query = try response(responses, "Email/query")
        let emails = try response(responses, "Email/get").decodeList(Email.self)
        // Preserve the order of the query result
        let order = query.args["ids"] as? [String] ?? []
        let byId = Dictionary(emails.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let sorted = order.compactMap { byId[$0] }
        return (sorted.count == emails.count ? sorted : emails, query.args["total"] as? Int)
    }

    func fetchEmail(id: String) async throws -> Email {
        let accountId = try await connectedAccountId()
        let args: [String: Any] = [
            "accountId": accountId,
            "ids": [id],
            "properties": Self.detailProperties,
            "bodyProperties": Self.bodyProperties,
            "fetchHTMLBodyValues": true,
            "fetchTextBodyValues": true,
            "maxBodyValueBytes": 1_048_576,
        ]
        let responses = try await call([["Email/get", args, "0"]])
        let list = try response(responses, "Email/get").decodeList(Email.self)
        guard let email = list.first else {
            throw JMAPError.invalid(String(localized: "E-Mail nicht gefunden"))
        }
        return email
    }

    /// Minimal `Email/get` restricted to `keywords`/`mailboxIds` - used by
    /// `processPush` to check whether previously delivered mail is
    /// still unread and still in the inbox, without the cost of the full envelope
    /// properties `fetchEnvelopes` would pull. Ids the server no longer knows about
    /// (mail destroyed elsewhere) are simply absent from the result - the caller
    /// treats a missing id as "gone", not as an error.
    func emailStatus(ids: [String]) async throws -> [String: (seen: Bool, mailboxIds: Set<String>)] {
        guard !ids.isEmpty else { return [:] }
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Email/get", [
                "accountId": accountId, "ids": ids, "properties": ["id", "keywords", "mailboxIds"],
            ], "0"],
        ])
        let result = try response(responses, "Email/get")
        let list = (result.args["list"] as? [[String: Any]]) ?? []
        var status: [String: (seen: Bool, mailboxIds: Set<String>)] = [:]
        for item in list {
            guard let id = item["id"] as? String else { continue }
            let keywords = item["keywords"] as? [String: Bool] ?? [:]
            let mailboxIds = item["mailboxIds"] as? [String: Bool] ?? [:]
            status[id] = (seen: keywords["$seen"] == true, mailboxIds: Set(mailboxIds.keys))
        }
        return status
    }

    func updateEmail(id: String, patch: [String: Any]) async throws {
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Email/set", ["accountId": accountId, "update": [id: patch]], "0"],
        ])
        let result = try response(responses, "Email/set")
        try throwIfRejected(result, key: "notUpdated", id: id)
    }

    func destroyEmail(id: String) async throws {
        let accountId = try await connectedAccountId()
        let responses = try await call([
            ["Email/set", ["accountId": accountId, "destroy": [id]], "0"],
        ])
        let result = try response(responses, "Email/set")
        try throwIfRejected(result, key: "notDestroyed", id: id)
    }

    /// Servers refuse an `Email/set` with too many objects (`maxObjectsInSet`, RFC 8620
    /// §2 suggests at least 500) as a whole and for good.
    static let setChunkSize = 200

    /// Applies the same patch to multiple emails in as few JMAP requests as possible -
    /// for multi-selection (see MessageListModel.batch*) instead of N individual calls.
    func updateEmails(ids: [String], patch: [String: Any]) async throws {
        try await setEmails(ids: ids, rejectedKey: "notUpdated") { chunk in
            ["update": Dictionary(chunk.map { ($0, patch) }, uniquingKeysWith: { first, _ in first })]
        }
    }

    func destroyEmails(ids: [String]) async throws {
        try await setEmails(ids: ids, rejectedKey: "notDestroyed") { ["destroy": $0] }
    }

    /// Runs `Email/set` chunk by chunk. A rejected object doesn't keep the remaining chunks
    /// from being applied; the rejections are reported together at the end.
    private func setEmails(
        ids: [String], rejectedKey: String, arguments: ([String]) -> [String: Any]
    ) async throws {
        guard !ids.isEmpty else { return }
        let accountId = try await connectedAccountId()
        var rejected: [String: Any] = [:]
        for start in stride(from: 0, to: ids.count, by: Self.setChunkSize) {
            var args = arguments(Array(ids[start..<min(start + Self.setChunkSize, ids.count)]))
            args["accountId"] = accountId
            let result = try response(try await call([["Email/set", args, "0"]]), "Email/set")
            rejected.merge(result.args[rejectedKey] as? [String: Any] ?? [:]) { first, _ in first }
        }
        try throwIfAny(rejected: rejected)
    }

    /// Per-object rejections surface as `.method`, so the outbox drops a change the server
    /// refused for good instead of retrying it forever (see `JMAPError.isPermanent`).
    /// Objects not named were applied (RFC 8620 §5.3 applies every object on its own). If
    /// any object was only turned away temporarily, that type wins: the change has to be
    /// repeated for it, and repeating it does no harm to the others.
    private func throwIfAny(rejected: [String: Any]) throws {
        guard !rejected.isEmpty else { return }
        let types = rejected.values.compactMap { ($0 as? [String: Any])?["type"] as? String }
        let type = types.first { JMAPError.temporaryMethodErrorTypes.contains($0) } ?? types.first
        throw JMAPError.method(
            type: type ?? "serverFail",
            description: String(localized: "\(rejected.count) E-Mails konnten nicht verarbeitet werden.")
        )
    }

    // MARK: - Identities & sending

    func fetchIdentities() async throws -> [Identity] {
        let accountId = try await connectedAccountId()
        let responses = try await call(
            [["Identity/get", ["accountId": accountId, "ids": NSNull()], "0"]],
            using: Self.usingSubmission
        )
        return try response(responses, "Identity/get").decodeList(Identity.self)
    }

    /// Share of a send's uploads done so far, 0...1 - called from URLSession's queue.
    typealias UploadProgress = @Sendable (Double) -> Void

    /// Forwards a single upload's sent bytes (task-specific delegate, so the session's
    /// own delegate keeps handling everything else).
    private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let sentBytes: @Sendable (Int64) -> Void

        init(_ sentBytes: @escaping @Sendable (Int64) -> Void) {
            self.sentBytes = sentBytes
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
            totalBytesSent: Int64, totalBytesExpectedToSend: Int64
        ) {
            sentBytes(totalBytesSent)
        }
    }

    struct OutgoingMail {
        var to: [EmailAddress]
        var cc: [EmailAddress] = []
        var bcc: [EmailAddress] = []
        var subject: String
        var body: String
        var inReplyTo: [String]?
        var references: [String]?
        var attachments: [OutgoingAttachment] = []
    }

    /// A file attached in Compose. Either picked on the device (`data`, uploaded right
    /// before sending) or carried over from a forwarded mail (`blob`, already on the
    /// server - it is referenced as is instead of being downloaded and uploaded again).
    struct OutgoingAttachment: Identifiable {
        enum Content {
            case data(Data)
            case blob(id: String)
        }

        let id: UUID
        var name: String
        var type: String
        var size: Int
        var content: Content

        /// `id` is given for an attachment restored with its mail (see `ComposeDraft`).
        init(id: UUID = UUID(), name: String, type: String, size: Int, content: Content) {
            self.id = id
            self.name = name
            self.type = type
            self.size = size
            self.content = content
        }
    }

    private static func encodeAddresses(_ addresses: [EmailAddress]) -> [[String: Any]] {
        addresses.map { address in
            var dict: [String: Any] = ["email": address.email ?? ""]
            if let name = address.name, !name.isEmpty { dict["name"] = name }
            return dict
        }
    }

    /// Uploads every attachment that isn't on the server yet and returns the
    /// `attachments` body parts for `Email/set create` (RFC 8621 §4.6) - the server
    /// then assembles the multipart/mixed structure around the text part itself.
    ///
    /// `progress` gets the share of all bytes to upload that has gone out so far, 0...1.
    private func attachmentParts(
        for attachments: [OutgoingAttachment], progress: UploadProgress?
    ) async throws -> [[String: Any]] {
        let total = attachments.reduce(0) { sum, attachment in
            if case .data(let data) = attachment.content { return sum + data.count }
            return sum
        }
        var uploaded = 0
        var parts: [[String: Any]] = []
        for attachment in attachments {
            let blobId: String
            switch attachment.content {
            case .blob(let id):
                blobId = id
            case .data(let data):
                let offset = uploaded
                blobId = try await uploadBlob(data, type: attachment.type) { sent in
                    progress?(Double(offset + Int(sent)) / Double(max(total, 1)))
                }
                uploaded += data.count
            }
            parts.append([
                "blobId": blobId,
                "type": attachment.type,
                "name": attachment.name,
                "disposition": "attachment",
            ])
        }
        return parts
    }

    /// The raw bytes of every attachment - for the signed path, which has to put them
    /// into the MIME structure it signs itself instead of referencing blobs.
    func attachmentData(for attachments: [OutgoingAttachment]) async throws -> [(attachment: OutgoingAttachment, data: Data)] {
        var result: [(attachment: OutgoingAttachment, data: Data)] = []
        for attachment in attachments {
            switch attachment.content {
            case .data(let data):
                result.append((attachment, data))
            case .blob(let id):
                result.append((attachment, try await downloadBlob(blobId: id, name: attachment.name, type: attachment.type)))
            }
        }
        return result
    }

    private static func draftObject(
        for mail: OutgoingMail, identity: Identity, mailboxId: String, attachmentParts: [[String: Any]]
    ) -> [String: Any] {
        var fromDict: [String: Any] = ["email": identity.email]
        if let name = identity.name, !name.isEmpty { fromDict["name"] = name }

        var emailObject: [String: Any] = [
            "mailboxIds": [mailboxId: true],
            "keywords": ["$seen": true, "$draft": true],
            "from": [fromDict],
            "to": encodeAddresses(mail.to),
            "subject": mail.subject,
            "bodyValues": ["txt": ["value": mail.body]],
            "textBody": [["partId": "txt", "type": "text/plain"]],
        ]
        if !mail.cc.isEmpty { emailObject["cc"] = encodeAddresses(mail.cc) }
        if !mail.bcc.isEmpty { emailObject["bcc"] = encodeAddresses(mail.bcc) }
        if let inReplyTo = mail.inReplyTo, !inReplyTo.isEmpty { emailObject["inReplyTo"] = inReplyTo }
        if let references = mail.references, !references.isEmpty { emailObject["references"] = references }
        if !attachmentParts.isEmpty { emailObject["attachments"] = attachmentParts }
        return emailObject
    }

    /// Saves the message as a draft without sending it. With `messageId`, the draft can be
    /// found again if the server's answer gets lost.
    @discardableResult
    func saveDraft(
        _ mail: OutgoingMail, identity: Identity, draftsMailboxId: String, messageId: String? = nil,
        progress: UploadProgress? = nil
    ) async throws -> String {
        let accountId = try await connectedAccountId()
        var emailObject = Self.draftObject(
            for: mail, identity: identity, mailboxId: draftsMailboxId,
            attachmentParts: try await attachmentParts(for: mail.attachments, progress: progress)
        )
        if let messageId { emailObject["messageId"] = [messageId] }
        let responses = try await call([
            ["Email/set", ["accountId": accountId, "create": ["draft": emailObject]], "0"],
        ])
        let result = try response(responses, "Email/set")
        try throwIfRejected(result, key: "notCreated", id: "draft")
        guard let created = (result.args["created"] as? [String: Any])?["draft"] as? [String: Any],
              let id = created["id"] as? String else {
            throw JMAPError.invalid(String(localized: "Entwurf wurde vom Server nicht bestätigt."))
        }
        return id
    }

    // MARK: - Blobs (Attachments)

    /// Uploads raw bytes as a blob (RFC 8620 §6.1) - a prerequisite for `Email/import`,
    /// since JMAP expects an already-assembled raw MIME message as a blob for that,
    /// rather than individual properties (as in the structured `Email/set create` path).
    ///
    /// `sentBytes` reports how much of `data` has gone out, as the upload progresses.
    func uploadBlob(
        _ data: Data, type: String, sentBytes: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> String {
        let (session, accountId) = try await connectedSession()
        guard let baseURL, let uploadTemplate = session.uploadUrl else {
            throw JMAPError.badURL
        }
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
        }
        let template = uploadTemplate.replacingOccurrences(of: "{accountId}", with: encode(accountId))
        guard let url = URL(string: template, relativeTo: baseURL) else { throw JMAPError.badURL }
        var request = try makeRequest(url, method: "POST")
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        let (respData, response) = try await transfers.upload(
            for: request, from: data, delegate: sentBytes.map(UploadProgressDelegate.init)
        )
        try check(response, body: respData)
        guard let top = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let blobId = top["blobId"] as? String else {
            throw JMAPError.invalid(String(localized: "Upload wurde vom Server nicht bestätigt."))
        }
        return blobId
    }

    /// With `maxBytes`, stops and throws `BlobTooLargeError` once the blob turns out larger.
    func downloadBlob(blobId: String, name: String, type: String, maxBytes: Int? = nil) async throws -> Data {
        let (session, accountId) = try await connectedSession()
        guard let baseURL else { throw JMAPError.badURL }
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
        }
        let template = session.downloadUrl
            .replacingOccurrences(of: "{accountId}", with: encode(accountId))
            .replacingOccurrences(of: "{blobId}", with: encode(blobId))
            .replacingOccurrences(of: "{name}", with: encode(name))
            .replacingOccurrences(of: "{type}", with: encode(type))
        guard let url = URL(string: template, relativeTo: baseURL) else { throw JMAPError.badURL }
        if let maxBytes { return try await limitedData(for: makeRequest(url), maxBytes: maxBytes) }
        let (data, response) = try await transfers.data(for: makeRequest(url), delegate: AuthRedirectDelegate(
            credentials: credentials, authValue: authValue, followsElsewhereAnonymously: true
        ))
        try check(response)
        return data
    }

    /// Never holds more than `maxBytes` of the response, whatever length the server announced.
    private func limitedData(for request: URLRequest, maxBytes: Int) async throws -> Data {
        let (bytes, response) = try await transfers.bytes(for: request, delegate: AuthRedirectDelegate(
            credentials: credentials, authValue: authValue, followsElsewhereAnonymously: true
        ))
        do {
            try check(response)
            guard response.expectedContentLength <= Int64(maxBytes) else { throw BlobTooLargeError() }
            var data = Data()
            // Appending to `Data` byte by byte is slow, so collect chunks first.
            var chunk: [UInt8] = []
            chunk.reserveCapacity(65_536)
            for try await byte in bytes {
                guard data.count + chunk.count < maxBytes else { throw BlobTooLargeError() }
                chunk.append(byte)
                if chunk.count == 65_536 {
                    data.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            data.append(contentsOf: chunk)
            return data
        } catch {
            bytes.task.cancel()
            throw error
        }
    }

    // MARK: - Push (EventSource, RFC 8620 §7.1)

    /// `eventSourceUrl` is a URI template (RFC 6570); the common variants
    /// (`{?types,closeafter,ping}` or individual `{types}`/`{closeafter}`/`{ping}`)
    /// are substituted, otherwise the query is simply appended.
    private static func eventSourceRequestURL(template: String, types: [String], closeafter: String, ping: Int) -> String {
        let typesValue = types.joined(separator: ",")
        if template.contains("{") {
            return template
                .replacingOccurrences(of: "{?types,closeafter,ping}", with: "?types=\(typesValue)&closeafter=\(closeafter)&ping=\(ping)")
                .replacingOccurrences(of: "{types}", with: typesValue)
                .replacingOccurrences(of: "{closeafter}", with: closeafter)
                .replacingOccurrences(of: "{ping}", with: String(ping))
        }
        let separator = template.contains("?") ? "&" : "?"
        return "\(template)\(separator)types=\(typesValue)&closeafter=\(closeafter)&ping=\(ping)"
    }

    /// Opens a long-lived connection to the server's EventSource endpoint and yields
    /// each received `StateChange` as an element. If the stream breaks off (network error,
    /// server doesn't support push), the error is thrown through the stream — the caller
    /// decides whether to reconnect or fall back to plain pull-to-refresh.
    func streamStateChanges(types: [String] = ["Email", "Mailbox"]) -> AsyncThrowingStream<JMAPStateChange, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let eventSourceUrl = try await connectedSession().session.eventSourceUrl else {
                        throw JMAPError.invalid(String(localized: "Server unterstützt kein EventSource-Push."))
                    }
                    guard let baseURL,
                          let url = URL(
                            string: Self.eventSourceRequestURL(template: eventSourceUrl, types: types, closeafter: "no", ping: 60),
                            relativeTo: baseURL
                          ) else {
                        throw JMAPError.badURL
                    }
                    // How long the connection may stay silent. The server was asked for a
                    // ping every 60 seconds, so by then it is dead - after switching networks
                    // nothing else would tell - and the caller has to reconnect.
                    var request = try makeRequest(url)
                    request.timeoutInterval = 200
                    let (bytes, response) = try await transfers.bytes(for: request)
                    try check(response)
                    // JMAP StateChange objects are always single-line, compact JSON values
                    // (no multi-line SSE `data:`). Decode directly per `data:` line instead of
                    // waiting for the closing blank line: `AsyncBytes.lines` doesn't reliably
                    // deliver that immediately, only once the next byte arrives.
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else { continue }
                        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        if let payloadData = payload.data(using: .utf8),
                           let change = try? Self.decoder.decode(JMAPStateChange.self, from: payloadData) {
                            continuation.yield(change)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
