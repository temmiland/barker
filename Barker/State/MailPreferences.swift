import Foundation

enum MailPreferences {
    static let previewLinesKey = "messagePreviewLines"
    static let signatureKey = "messageSignature"
    static let colorModeKey = "htmlMailColorMode"
    static let exceptionSendersKey = "htmlInvertExceptionSenders"
    /// Hides `SenderAvatar`'s contact photo/initials circle everywhere it is shown -
    /// the message list, the detail header, the action sheet and the long-press
    /// preview - on every platform (#87 follow-up).
    static let hideAvatarsKey = "hideContactAvatars"
    static let defaultSignature = String(localized: "Von meinem iPhone gesendet")

    static let store: UserDefaults = {
        let shared = UserDefaults(suiteName: "group.land.temmi.barker") ?? .standard
        migrate(from: .standard, to: shared)
        return shared
    }()

    /// Copy existing preferences only when the shared store has no value yet.
    /// In particular, an intentionally emptied exception list must stay empty.
    static func migrate(from legacy: UserDefaults, to shared: UserDefaults) {
        for key in [colorModeKey, exceptionSendersKey] where shared.object(forKey: key) == nil {
            if let value = legacy.object(forKey: key) {
                shared.set(value, forKey: key)
            }
        }
    }

    static func previewLines(_ value: Int) -> Int { min(5, max(0, value)) }

    static func senderExceptions(_ raw: String) -> [String] {
        Array(Set(raw.split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty })).sorted()
    }

    static func initialBody(signature: String) -> String {
        signature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "\n\n" + signature
    }
}
