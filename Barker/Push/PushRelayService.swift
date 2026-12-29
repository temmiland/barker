import Foundation

/// Lightweight client for the Barker push relay (web push -> APNs bridge, see
/// barker-push-relay). No JMAP - purely registering/unregistering a device token.
struct PushRelayService {
    let settings: PushRelaySettings

    struct SubscribeResponse: Decodable {
        var subscriptionId: String
        var url: String
    }

    func request(_ path: String) -> URLRequest? {
        guard let url = settings.url?.appendingPathComponent(path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    /// Requests a fresh web push URL from the relay for this device.
    func subscribe(deviceToken: String, apnsEnvironment: String) async throws -> SubscribeResponse {
        guard var request = request("subscribe") else { throw JMAPError.badURL }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "deviceToken": deviceToken,
            "apnsEnvironment": apnsEnvironment,
        ])
        let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw JMAPError.invalid(String(localized: "Push-Relay antwortete mit Fehler."))
        }
        return try JSONDecoder().decode(SubscribeResponse.self, from: data)
    }

    /// Whether the relay still has this registration and forwards it to this device. nil
    /// when it can't be told - relay unreachable, or a version without `/status` - which
    /// is no reason to give up a registration that may well be working.
    func isRegistered(subscriptionId: String, deviceToken: String) async -> Bool? {
        struct Status: Decodable { var registered: Bool }
        guard var request = request("status") else { return nil }
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "subscriptionId": subscriptionId,
            "deviceToken": deviceToken,
        ])
        guard let (data, response) = try? await URLSession.shared.data(for: request, delegate: NoRedirect()),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONDecoder().decode(Status.self, from: data))?.registered
    }

    /// Unregisters a device from the relay again (account removed / notifications disabled).
    func unsubscribe(subscriptionId: String) async {
        guard subscriptionId.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil,
              let request = request("unsubscribe/\(subscriptionId)") else { return }
        _ = try? await URLSession.shared.data(for: request, delegate: NoRedirect())
    }

    /// Keep the registration token and APNs device token on the configured endpoint.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
