import Foundation

/// The raw RFC 822 source of the mail on screen, so that checking its signature and
/// exporting it download the blob only once.
///
/// The source is stored together with the mail it belongs to. A download that finishes
/// after the user moved on still answers its own caller, but never becomes the source of
/// the mail opened since.
@MainActor
final class RawSourceCache {
    private var openKey: MailKey?
    private var entry: (key: MailKey, blobId: String, data: Data)?

    /// Call when a mail is opened: drops the previous mail's source.
    func open(_ key: MailKey) {
        openKey = key
        entry = nil
    }

    func data(
        for key: MailKey, blobId: String, download: () async throws -> Data
    ) async throws -> Data {
        if let entry, entry.key == key, entry.blobId == blobId { return entry.data }
        let data = try await download()
        if key == openKey { entry = (key, blobId, data) }
        return data
    }
}
