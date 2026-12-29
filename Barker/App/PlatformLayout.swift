import UIKit

/// The one layout decision that differs by platform, made in one place: three columns
/// (mailboxes, list, reading pane) on iPad and Mac, a navigation stack on iPhone (#87).
/// State code asks this instead of a view, so it doesn't depend on the presentation.
enum PlatformLayout {
    @MainActor
    static var usesColumns: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }
}
