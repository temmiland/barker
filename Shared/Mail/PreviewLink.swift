import Foundation
import WebKit

/// Which navigations the notification preview allows: the document it loads itself and jumps
/// to anchors inside it, nothing else. The content policy doesn't cover navigation, so a
/// meta refresh, a form or a tapped link would otherwise load a web page into the preview
/// and contact its server from there.
enum PreviewNavigation: Equatable {
    case allow
    case cancel
    /// A tapped link: not loaded here, but opened by the system.
    case openExternally(URL)

    /// What a mail can sensibly link to. Anything else could start some other app right
    /// from a notification.
    private static let externalSchemes: Set<String> = ["http", "https", "mailto", "tel"]

    static func decide(url: URL?, navigationType: WKNavigationType) -> PreviewNavigation {
        guard let url, let scheme = url.scheme?.lowercased() else { return .cancel }
        if scheme == "about" { return .allow }
        guard navigationType == .linkActivated, externalSchemes.contains(scheme) else { return .cancel }
        return .openExternally(url)
    }
}

/// A link tapped in the notification preview, on its way to the app. Usually the preview can
/// have iOS open the link directly, but Apple only promises that for other kinds of
/// extensions. Opening the app always works, so if iOS refuses, the app opens the link.
struct PreviewLink: Codable, Equatable {
    let url: URL
    let notificationId: String
    let tappedAt: Date

    /// The app follows within moments. An older link was left behind by a tap that never
    /// got through, and must not open out of nowhere later.
    private static let lifetime: TimeInterval = 60

    func belongs(toNotification id: String, at now: Date) -> Bool {
        notificationId == id && (0...Self.lifetime).contains(now.timeIntervalSince(tappedAt))
    }
}
