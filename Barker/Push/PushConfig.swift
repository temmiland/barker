import Foundation

struct PushRelaySettings: Codable, Equatable {
    let url: URL?
    let token: String

    static let disabled = Self(url: nil, token: "")
    private static let keychain = KeychainStore(accessGroup: KeychainStore.sharedAccessGroup)

    private init(url: URL?, token: String) {
        self.url = url
        self.token = token
    }

    init(address: String, token: String) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else {
            self = .disabled
            return
        }
        guard var components = URLComponents(string: address),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            throw JMAPError.invalid(String(localized: "Gib eine vollständige HTTPS-Adresse für das Push-Relay ein."))
        }
        components.scheme = "https"
        while components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath.removeLast()
        }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = components.url else { throw JMAPError.badURL }
        guard !token.isEmpty, token.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw JMAPError.invalid(String(localized: "Gib den Registrierungstoken des Push-Relays ein."))
        }
        self.init(url: url, token: token)
    }

    static func load() -> Self {
        guard let data = keychain.loadPushRelaySettings() else { return .disabled }
        return (try? JSONDecoder().decode(Self.self, from: data)) ?? .disabled
    }

    func save() throws {
        guard Self.keychain.savePushRelaySettings(try JSONEncoder().encode(self)) else {
            throw JMAPError.invalid(String(localized: "Die Push-Relay-Einstellungen konnten nicht im Schlüsselbund gespeichert werden."))
        }
    }
}

enum PushConfig {
    /// Which APNs server the relay must address for this device. What matters
    /// solely is the `aps-environment` entitlement of the **installed** build - it
    /// determines whether APNs issues a sandbox or a production device token when
    /// registering. Mixing the two up gets APNs to respond with 400 BadDeviceToken, i.e.
    /// no notification arrives at all anymore (not even the silent
    /// PushVerification push, without which the subscription never becomes active).
    ///
    /// This used to be tied to `#if DEBUG` - but that is the *compile* configuration,
    /// not the signature: a release build with a developer profile
    /// (Xcode "Run" with the Release configuration, ad-hoc/dev-signed archives) has a
    /// sandbox token but reported "production" to the relay. That is exactly how push
    /// broke on 07.08.2026. It is therefore now read from the provisioning profile and
    /// only falls back to `#if DEBUG` as a substitute (simulator: no profile in the bundle).
    static let apnsEnvironment: String = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-apnsEnvironment"), args.indices.contains(index + 1) {
            return args[index + 1]
        }
        #endif
        switch embeddedProfileAPSEnvironment() {
        case "development": return "sandbox"
        case "production": return "production"
        default:
            #if DEBUG
            return "sandbox"
            #else
            return "production"
            #endif
        }
    }()

    /// `Entitlements.aps-environment` from the embedded provisioning profile. The file
    /// is CMS-signed; the plaintext plist is embedded in it unencrypted and is
    /// extracted here between `<?xml` and `</plist>` - the usual way, since iOS
    /// otherwise does not expose its own entitlements at runtime.
    ///
    /// On the Mac the profile is `Contents/embedded.provisionprofile`, outside the
    /// resources `Bundle.url(forResource:)` searches. Looking only for the iOS name
    /// found nothing there, so every Mac build fell back to guessing from `#if DEBUG` -
    /// wrong for a developer-signed Release build, as on iOS before (#104).
    private static func embeddedProfileAPSEnvironment() -> String? {
        let candidates = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile"),
        ]
        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
        else { return nil }
        let plist = try? PropertyListSerialization.propertyList(
            from: Data(data[start.lowerBound..<end.upperBound]), format: nil
        )
        guard let profile = plist as? [String: Any],
              let entitlements = profile["Entitlements"] as? [String: Any] else { return nil }
        // Mac profiles carry it under both names; iOS ones only under the short one.
        return (entitlements["aps-environment"] ?? entitlements["com.apple.developer.aps-environment"]) as? String
    }
}
