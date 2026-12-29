import Foundation

/// JMAP push subscriptions (RFC 8620 §7.2): the registrations that make a mail server
/// send state changes to the push relay. Used by the app (`AppState`) to manage them and
/// by the notification service extension to confirm one.
extension JMAPClient {
    // MARK: - Push (PushSubscription, RFC 8620 §7.2)
    // Unlike all other JMAP objects, NOT accountId-scoped (RFC 8620 §7.2.1) -
    // the calls here deliberately omit "accountId" for that reason.

    /// Creates a new PushSubscription. Deliberately without encryption keys (see
    /// the push relay design): this means the server only sends bare StateChange
    /// objects, never mail content.
    @discardableResult
    func createPushSubscription(
        deviceClientId: String, url: String, types: [String]? = nil
    ) async throws -> (id: String, expires: Date?) {
        var createArgs: [String: Any] = ["deviceClientId": deviceClientId, "url": url]
        if let types { createArgs["types"] = types }
        let responses = try await call([
            ["PushSubscription/set", ["create": ["sub": createArgs]], "0"],
        ])
        let result = try response(responses, "PushSubscription/set")
        try throwIfRejected(result, key: "notCreated", id: "sub")
        guard let created = (result.args["created"] as? [String: Any])?["sub"] as? [String: Any],
              let id = created["id"] as? String else {
            throw JMAPError.invalid(String(localized: "PushSubscription wurde vom Server nicht bestätigt."))
        }
        let expires = (created["expires"] as? String).flatMap(Self.date(from:))
        return (id, expires)
    }

    /// Confirms a PushSubscription with the code from the PushVerification message
    /// (RFC 8620 §7.2.2) - without this step, the subscription stays inactive.
    func confirmPushSubscription(id: String, verificationCode: String) async throws {
        let responses = try await call([
            ["PushSubscription/set", ["update": [id: ["verificationCode": verificationCode]]], "0"],
        ])
        try throwIfRejected(try response(responses, "PushSubscription/set"), key: "notUpdated", id: id)
    }

    /// Extends the validity before expiry. The server may grant less than asked for and
    /// then says so in its answer (RFC 8620 §7.2.2, §5.3) - returns what it granted.
    func renewPushSubscription(id: String, expires: Date) async throws -> Date {
        let responses = try await call([
            ["PushSubscription/set", ["update": [id: ["expires": Self.iso8601.string(from: expires)]]], "0"],
        ])
        let result = try response(responses, "PushSubscription/set")
        try throwIfRejected(result, key: "notUpdated", id: id)
        let changed = (result.args["updated"] as? [String: Any])?[id] as? [String: Any]
        return (changed?["expires"] as? String).flatMap(Self.date(from:)) ?? expires
    }

    func destroyPushSubscription(id: String) async throws {
        _ = try await call([
            ["PushSubscription/set", ["destroy": [id]], "0"],
        ])
    }

    /// All PushSubscriptions this user has registered with the server (RFC 8620 §7.2.1;
    /// the server never returns `url`/`keys` for security reasons). Used to clean up
    /// orphaned subscriptions, see AppState.pruneServerPushSubscriptions().
    func fetchPushSubscriptions() async throws -> [(id: String, deviceClientId: String?)] {
        let responses = try await call([
            ["PushSubscription/get", ["ids": NSNull()], "0"],
        ])
        let result = try response(responses, "PushSubscription/get")
        let list = (result.args["list"] as? [[String: Any]]) ?? []
        return list.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return (id, item["deviceClientId"] as? String)
        }
    }
}
