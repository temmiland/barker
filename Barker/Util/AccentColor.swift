import SwiftUI

/// The tint used for selection/icon accents in the Mac sidebar and message list.
///
/// `Color.accentColor` follows the Mac's own accent color setting (#87) - but macOS's
/// "Mehrfarbig" (Multicolor) choice, which is also the default, has no fixed color of
/// its own to report: real AppKit apps resolve it to blue specifically for selected
/// list/table content while letting other controls pick their own per-context color.
/// Catalyst's automatic accent bridging doesn't reproduce that nuance - it comes through
/// as a flat grey - so this fills in blue by hand for exactly that one case, the way
/// Finder and Mail already do.
///
/// Multicolor is, cross-process, the *absence* of the `AppleAccentColor` default: once
/// the user actually picks a color in System Settings, that default is set to its index
/// and `Color.accentColor` already reports it correctly on its own.
enum SystemAccent {
    /// Apple's own Multicolor blue (not `.blue`/systemBlue, which reads visibly
    /// different next to it - matched by eye against Finder's selection, #87).
    private static let multicolorBlue = Color(red: 49 / 255, green: 107 / 255, blue: 206 / 255)

    static var color: Color {
        UserDefaults.standard.object(forKey: "AppleAccentColor") == nil ? multicolorBlue : .accentColor
    }
}
