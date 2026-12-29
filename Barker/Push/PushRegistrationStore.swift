import Foundation

/// How this installation last registered an account for push. Kept next to
/// `StoredAccount`'s push fields rather than in them: a restored backup or iCloud
/// Keychain must never give two devices the same `deviceClientId`.
struct PushRegistration: Codable, Equatable {
    /// `deviceClientId` for this account's PushSubscriptions (RFC 8620 §7.2.1). Random,
    /// so neither one server nor several together can recognize the device by it.
    let deviceClientId: String
    /// The APNs token and environment the current subscription's relay registration was
    /// made with. nil until the first registration succeeds.
    var deviceToken: String?
    var apnsEnvironment: String?

    init(deviceClientId: String = UUID().uuidString.lowercased(), deviceToken: String? = nil, apnsEnvironment: String? = nil) {
        self.deviceClientId = deviceClientId
        self.deviceToken = deviceToken
        self.apnsEnvironment = apnsEnvironment
    }

    /// Whether the account has to be registered (again), as far as this device can tell
    /// without asking the relay. `registration` is nil for a subscription created before
    /// this record existed - it still carries the raw device id and gets replaced.
    static func isOutdated(
        _ registration: PushRegistration?, account: StoredAccount, deviceToken: String, apnsEnvironment: String
    ) -> Bool {
        // Without the relay id nobody can check whether the relay still knows the device
        // (see JMAPClient.confirmPushSubscription, which clears it in one case).
        guard account.pushSubscriptionId != nil, account.pushRelaySubscriptionId != nil,
              let registration else { return true }
        return registration.deviceToken != deviceToken || registration.apnsEnvironment != apnsEnvironment
    }
}

/// `PushRegistration`s by account key, in a file of this installation. The directory is
/// excluded from backups: a second device restored from one would otherwise share the
/// `deviceClientId` and clean up the first device's subscriptions as its own.
struct PushRegistrationStore {
    let directory: URL

    static var standard: PushRegistrationStore {
        if AppRuntime.isHostingTests {
            return PushRegistrationStore(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("BarkerTests-Push-\(UUID().uuidString)", isDirectory: true))
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return PushRegistrationStore(directory: base.appendingPathComponent("Barker/Push", isDirectory: true))
    }

    private var file: URL { directory.appendingPathComponent("registrations.json") }

    /// Throws when the file exists but can't be read (device not unlocked yet), so the
    /// caller doesn't mistake that for "never registered". A damaged file counts as empty.
    func load() throws -> [String: PushRegistration] {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
        return (try? JSONDecoder().decode([String: PushRegistration].self, from: data)) ?? [:]
    }

    func save(_ registrations: [String: PushRegistration]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Set on the directory: replacing the file atomically would drop it from the file.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = directory
        try target.setResourceValues(values)
        try JSONEncoder().encode(registrations).write(to: file, options: .atomic)
    }
}
