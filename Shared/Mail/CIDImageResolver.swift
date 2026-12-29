import Foundation

/// How much embedded image data may go into one mail's HTML. It is all held in memory
/// at once, as Base64 and in more than one copy on its way into the web view.
struct InlineImageLimits {
    let maxBytesPerImage: Int
    /// Counts an image once per place it is shown in, since each gets its own copy.
    let maxBytesPerMessage: Int

    static let app = InlineImageLimits(maxBytesPerImage: 10_000_000, maxBytesPerMessage: 20_000_000)
    /// iOS ends an extension at a far lower memory use than the app.
    static let notificationPreview = InlineImageLimits(maxBytesPerImage: 1_000_000, maxBytesPerMessage: 2_000_000)
}

/// Resolves `cid:` references (embedded inline images, e.g. signature logos) in an
/// HTML body to data URIs so they can be rendered at all - WKWebView doesn't know
/// the `cid:` scheme natively, but the image data is already present as an
/// attachment directly in the mail (no external request needed). Shared between the
/// main app (MessageDetailView) and the NotificationContentExtension (preview on
/// long-press of a notification).
enum CIDImageResolver {
    struct Resolution {
        var html: String
        /// Referenced images left out because of the limits. Their `cid:` references
        /// stay in `html`.
        var omittedImages: [EmailBodyPart] = []
    }

    static func resolve(
        html: String, email: Email, client: JMAPClient, limits: InlineImageLimits
    ) async -> Resolution {
        await resolve(html: html, attachments: email.attachedParts, limits: limits) { part, blobId, maxBytes in
            try await client.downloadBlob(
                blobId: blobId, name: part.name ?? "image", type: part.type ?? "application/octet-stream",
                maxBytes: maxBytes
            )
        }
    }

    /// `download` gets the most bytes the image may have and throws `BlobTooLargeError`
    /// past that.
    static func resolve(
        html: String,
        attachments: [EmailBodyPart],
        limits: InlineImageLimits,
        download: (_ part: EmailBodyPart, _ blobId: String, _ maxBytes: Int) async throws -> Data
    ) async -> Resolution {
        var images: [(cid: String, blobId: String, part: EmailBodyPart)] = []
        // Whatever the disposition says: some senders leave it out or write "attachment" for
        // images the text refers to. The reference alone decides.
        for part in attachments {
            guard let rawCid = part.cid, let blobId = part.blobId else { continue }
            let cid = rawCid.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            guard !cid.isEmpty, !images.contains(where: { $0.cid == cid }) else { continue }
            images.append((cid, blobId, part))
        }
        let references = findReferences(in: html, to: images.map(\.cid))
        guard !references.isEmpty else { return Resolution(html: html) }
        let uses = references.reduce(into: [String: Int]()) { $0[$1.cid, default: 0] += 1 }

        var omitted: [EmailBodyPart] = []
        var dataURIs: [String: String] = [:]
        var remaining = limits.maxBytesPerMessage
        for (cid, blobId, part) in images {
            guard let useCount = uses[cid] else { continue }
            let allowed = min(limits.maxBytesPerImage, remaining / useCount)
            // The announced size saves the download. It may be missing or wrong, so the
            // download is limited as well.
            guard allowed > 0, (part.size ?? 0) <= allowed else {
                omitted.append(part)
                continue
            }
            do {
                let data = try await download(part, blobId, allowed)
                dataURIs[cid] = "data:\(part.type ?? "image/png");base64,\(data.base64EncodedString())"
                remaining -= data.count * useCount
            } catch is BlobTooLargeError {
                omitted.append(part)
            } catch {
                continue
            }
        }

        // Assembled in one pass: replacing one image after the other would copy the
        // already inlined ones again each time.
        var result = ""
        var position = html.startIndex
        for reference in references {
            guard let dataURI = dataURIs[reference.cid] else { continue }
            result.append(contentsOf: html[position..<reference.range.lowerBound])
            result.append(dataURI)
            position = reference.range.upperBound
        }
        result.append(contentsOf: html[position...])
        return Resolution(html: result, omittedImages: omitted)
    }

    /// Every `cid:` reference to one of `cids`, in document order. The longest match
    /// wins, so `cid:image10` isn't taken for `cid:image1`.
    private static func findReferences(
        in html: String, to cids: [String]
    ) -> [(range: Range<String.Index>, cid: String)] {
        guard !cids.isEmpty else { return [] }
        let longestFirst = cids.sorted { $0.count > $1.count }
        var found: [(range: Range<String.Index>, cid: String)] = []
        var position = html.startIndex
        while let scheme = html.range(of: "cid:", range: position..<html.endIndex) {
            position = scheme.upperBound
            let rest = html[scheme.upperBound...]
            guard let cid = longestFirst.first(where: { rest.hasPrefix($0) }) else { continue }
            position = html.index(scheme.upperBound, offsetBy: cid.count)
            found.append((scheme.lowerBound..<position, cid))
        }
        return found
    }
}
