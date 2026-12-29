import Foundation
import os

/// Scheme, host and port of an address an account's password may be sent to. Two URLs
/// with the same origin reach the same server; a different port already is another one.
struct CredentialOrigin: Hashable, Sendable {
    let scheme: String
    /// Lowercased; an IPv6 literal without its brackets.
    let host: String
    /// Always filled in, so `https://a.example` and `https://a.example:443` are equal.
    let port: Int

    /// nil for an address that must never get a password, not even with the user's
    /// approval: anything but HTTPS, except plain HTTP to this machine itself (see
    /// `JMAPClient.usesPlainHTTP`).
    init?(_ url: URL) {
        let url = url.absoluteURL
        guard let scheme = url.scheme?.lowercased(),
              let rawHost = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !rawHost.isEmpty,
              // `URL.host` undoes percent-encoding. What it uncovers here could make the
              // address shown for approval look like a different one.
              rawHost.rangeOfCharacter(from: Self.misleadingInHost) == nil
        else { return nil }
        switch scheme {
        case "https":
            port = url.port ?? 443
        case "http" where JMAPClient.usesPlainHTTP(host: rawHost.contains(":") ? "[\(rawHost)]" : rawHost):
            port = url.port ?? 80
        default:
            return nil
        }
        self.scheme = scheme
        host = rawHost
    }

    /// Reads back `description`, the form approvals are stored in.
    init?(_ string: String) {
        guard let url = URL(string: string) else { return nil }
        self.init(url)
    }

    private static let misleadingInHost = CharacterSet(charactersIn: "/\\@?#%")
        .union(.whitespacesAndNewlines).union(.controlCharacters)
}

extension CredentialOrigin: CustomStringConvertible {
    var description: String {
        let name = host.contains(":") ? "[\(host)]" : host
        let isDefaultPort = port == (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(name)" + (isDefaultPort ? "" : ":\(port)")
    }
}

extension CredentialOrigin: Comparable {
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.description < rhs.description }
}

/// The origins one account's password may go to: the server the user entered, plus those
/// they approved. Shared by `JMAPClient` and its redirect delegate, so an approval or its
/// withdrawal applies to both at once.
final class CredentialPolicy: Sendable {
    private let home: CredentialOrigin?
    private let approved: OSAllocatedUnfairLock<Set<CredentialOrigin>>

    init(home: CredentialOrigin?, approved: Set<CredentialOrigin> = []) {
        self.home = home
        self.approved = OSAllocatedUnfairLock(initialState: approved)
    }

    func allows(_ origin: CredentialOrigin) -> Bool {
        origin == home || approved.withLock { $0.contains(origin) }
    }

    func allows(_ url: URL?) -> Bool {
        guard let url, let origin = CredentialOrigin(url) else { return false }
        return allows(origin)
    }

    func setApproved(_ origins: Set<CredentialOrigin>) {
        approved.withLock { $0 = origins }
    }
}
