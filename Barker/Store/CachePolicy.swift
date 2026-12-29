import Foundation

/// How much is kept offline. Corresponds to Mail's model: the index over
/// all messages is complete and is never evicted; the contents (bodies and
/// attachments) sit under a storage budget and are evicted by least-recently-used.
struct CachePolicy: Equatable {
    /// Bodies that are preloaded after syncing a mailbox (the newest ones).
    /// More in the inbox than elsewhere - that's where new mail arrives that you want to read offline.
    var inboxBodyPrefetch: Int
    var otherBodyPrefetch: Int
    /// Upper limit for cached bodies and attachments respectively. If it is exceeded,
    /// `MailStore.enforceBudget` evicts the entries that haven't been touched the longest.
    var bodyBudgetBytes: Int
    var blobBudgetBytes: Int
    /// Attachments only end up in the cache when opened - they are by far the largest
    /// item and are rarely needed a second time.
    var cacheAttachmentsOnOpen: Bool

    static let `default` = CachePolicy(
        inboxBodyPrefetch: 200,
        otherBodyPrefetch: 50,
        bodyBudgetBytes: 300 * 1024 * 1024,
        blobBudgetBytes: 200 * 1024 * 1024,
        cacheAttachmentsOnOpen: true
    )

    /// Economical: only what you've opened yourself, plus the newest inbox mails.
    static let economical = CachePolicy(
        inboxBodyPrefetch: 50,
        otherBodyPrefetch: 0,
        bodyBudgetBytes: 100 * 1024 * 1024,
        blobBudgetBytes: 50 * 1024 * 1024,
        cacheAttachmentsOnOpen: false
    )

    /// As much as possible - for use predominantly without a network connection.
    static let generous = CachePolicy(
        inboxBodyPrefetch: 1_000,
        otherBodyPrefetch: 300,
        bodyBudgetBytes: 1_500 * 1024 * 1024,
        blobBudgetBytes: 1_000 * 1024 * 1024,
        cacheAttachmentsOnOpen: true
    )

    func bodyPrefetch(forRole role: String?) -> Int {
        role == "inbox" ? inboxBodyPrefetch : otherBodyPrefetch
    }
}

extension CachePolicy {
    enum Preset: String, CaseIterable, Identifiable {
        case economical
        case standard
        case generous

        var id: String { rawValue }

        var policy: CachePolicy {
            switch self {
            case .economical: return .economical
            case .standard: return .default
            case .generous: return .generous
            }
        }

        var title: String {
            switch self {
            case .economical: return String(localized: "Sparsam")
            case .standard: return String(localized: "Standard")
            case .generous: return String(localized: "Großzügig")
            }
        }

        var subtitle: String {
            switch self {
            case .economical: return String(localized: "Nur geöffnete Mails und die neuesten 50 im Eingang, ca. 150 MB")
            case .standard: return String(localized: "Die neuesten 200 im Eingang, ca. 500 MB")
            case .generous: return String(localized: "Die neuesten 1000 im Eingang, ca. 2,5 GB")
            }
        }
    }

    private static let presetKey = "land.temmi.barker.cachePreset"

    static var activePreset: Preset {
        get {
            UserDefaults.standard.string(forKey: presetKey)
                .flatMap(Preset.init(rawValue:)) ?? .standard
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: presetKey) }
    }

    static var active: CachePolicy { activePreset.policy }
}
