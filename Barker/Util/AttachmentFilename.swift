import Foundation
import UniformTypeIdentifiers

/// Turns an attachment's declared name into something that can safely be the last
/// path component of a file URL - and that still carries a usable extension.
///
/// Both matter beyond tidiness: QuickLook titles its preview after the URL's last
/// path component, and with no other type information it infers the item's type from
/// the extension. A blob written under an opaque cache id therefore previewed as that
/// id, and as generic data, no matter what the sender had called it (#71).
enum AttachmentFilename {
    /// APFS allows 255 bytes per path component. Staying well below that leaves room
    /// for the container directory and for volumes with a shorter limit.
    private static let maxBytes = 200

    private static let fallback = String(localized: "Anhang")

    /// A file name for an attachment named `name` of media type `type`, both as the
    /// server declared them. Never empty, never a path, never `.` or `..`.
    static func make(name: String?, type: String?) -> String {
        let sanitized = sanitize(name ?? "")
        guard let ext = fileExtension(for: type),
              URL(fileURLWithPath: sanitized).pathExtension.isEmpty else {
            return truncate(sanitized)
        }
        return truncate(sanitized, keepingExtension: ext)
    }

    /// Strips what a path component cannot contain. `/` is the only character the file
    /// system genuinely rejects, but control characters would make for an unreadable
    /// preview title, so those go too.
    private static func sanitize(_ name: String) -> String {
        let cleaned = String(name.map { character in
            character == "/" || character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
                ? "_" : character
        }).trimmingCharacters(in: .whitespacesAndNewlines)

        // Anything that is only dots would name the directory itself or its parent.
        guard !cleaned.isEmpty, cleaned.contains(where: { $0 != "." }) else { return fallback }
        return cleaned
    }

    /// The extension the media type implies, for attachments the sender named without
    /// one. `type` is a media type, but servers do pass parameters along with it.
    private static func fileExtension(for type: String?) -> String? {
        guard let mediaType = type?.split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased(), !mediaType.isEmpty else { return nil }
        return UTType(mimeType: mediaType)?.preferredFilenameExtension
    }

    /// Shortens the *base* name only, so an over-long name keeps the extension that
    /// tells the system what the file is.
    private static func truncate(_ name: String, keepingExtension appended: String? = nil) -> String {
        let base: String
        let ext: String
        if let appended {
            base = name
            ext = "." + appended
        } else {
            let url = URL(fileURLWithPath: name)
            let pathExtension = url.pathExtension
            base = pathExtension.isEmpty ? name : url.deletingPathExtension().lastPathComponent
            ext = pathExtension.isEmpty ? "" : "." + pathExtension
        }

        let budget = maxBytes - ext.utf8.count
        guard base.utf8.count > budget else { return base + ext }
        // No room left for a base name means this is no longer a meaningful extension
        // - some senders pad a name out with one. Keeping it would push the component
        // past what the file system accepts, and the write would fail outright.
        guard budget > 0 else { return fallback }

        // Cut whole characters, so the result can't end in half a UTF-8 sequence.
        var shortened = ""
        for character in base {
            if shortened.utf8.count + String(character).utf8.count > budget { break }
            shortened.append(character)
        }
        return (shortened.isEmpty ? fallback : shortened) + ext
    }
}
