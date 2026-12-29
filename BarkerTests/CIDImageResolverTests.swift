import XCTest
@testable import Barker

final class CIDImageResolverTests: XCTestCase {
    private let limits = InlineImageLimits(maxBytesPerImage: 100, maxBytesPerMessage: 150)

    private func image(_ cid: String, size: Int? = nil) -> EmailBodyPart {
        EmailBodyPart(blobId: "blob-\(cid)", size: size, type: "image/png", disposition: "inline", cid: "<\(cid)>")
    }

    /// Resolves against blobs of the given real sizes, enforcing `maxBytes` like the client.
    private func resolve(
        _ html: String, _ images: [EmailBodyPart], blobs: [String: Int]
    ) async -> (resolution: CIDImageResolver.Resolution, downloads: [String]) {
        var downloads: [String] = []
        let resolution = await CIDImageResolver.resolve(
            html: html, attachments: images, limits: limits
        ) { _, blobId, maxBytes in
            downloads.append(blobId)
            guard let size = blobs[blobId] else { throw JMAPError.http(404) }
            guard size <= maxBytes else { throw BlobTooLargeError() }
            return Data(count: size)
        }
        return (resolution, downloads)
    }

    private func dataURI(_ size: Int) -> String {
        "data:image/png;base64,\(Data(count: size).base64EncodedString())"
    }

    func testEmbedsReferencedImagesOnly() async {
        let (resolution, downloads) = await resolve(
            "<p>ä</p><img src=\"cid:a\"><img src=\"cid:unknown\">", [image("a", size: 10), image("b", size: 10)],
            blobs: ["blob-a": 10, "blob-b": 10]
        )
        XCTAssertEqual(resolution.html, "<p>ä</p><img src=\"\(dataURI(10))\"><img src=\"cid:unknown\">")
        XCTAssertTrue(resolution.omittedImages.isEmpty)
        XCTAssertEqual(downloads, ["blob-a"])
    }

    /// Senders leave the disposition out or write "attachment" for images shown in the text.
    func testReferenceCountsWhateverTheDisposition() async {
        var unnamed = image("a", size: 10), attached = image("b", size: 10)
        unnamed.disposition = nil
        attached.disposition = "attachment"
        let (resolution, _) = await resolve("cid:a cid:b", [unnamed, attached], blobs: ["blob-a": 10, "blob-b": 10])
        XCTAssertEqual(resolution.html, "\(dataURI(10)) \(dataURI(10))")
    }

    func testOversizedImageIsNotEvenDownloaded() async {
        let html = "<img src=\"cid:a\">"
        let (resolution, downloads) = await resolve(html, [image("a", size: 101)], blobs: ["blob-a": 101])
        XCTAssertEqual(resolution.html, html)
        XCTAssertEqual(resolution.omittedImages.map(\.blobId), ["blob-a"])
        XCTAssertTrue(downloads.isEmpty)
    }

    func testMissingOrWrongSizeDoesNotBypassTheLimit() async {
        let html = "<img src=\"cid:a\"><img src=\"cid:b\">"
        let (resolution, _) = await resolve(
            html, [image("a"), image("b", size: 1)], blobs: ["blob-a": 101, "blob-b": 101]
        )
        XCTAssertEqual(resolution.html, html)
        XCTAssertEqual(resolution.omittedImages.count, 2)
    }

    func testLimitPerMessageKeepsWhatStillFits() async {
        let (resolution, _) = await resolve(
            "cid:a cid:b cid:c", [image("a", size: 100), image("b", size: 60), image("c", size: 50)],
            blobs: ["blob-a": 100, "blob-b": 60, "blob-c": 50]
        )
        XCTAssertEqual(resolution.html, "\(dataURI(100)) cid:b \(dataURI(50))")
        XCTAssertEqual(resolution.omittedImages.map(\.blobId), ["blob-b"])
    }

    func testRepeatedImageCountsForEveryUse() async {
        let html = String(repeating: "<img src=\"cid:a\">", count: 4)
        let (resolution, _) = await resolve(html, [image("a", size: 40)], blobs: ["blob-a": 40])
        XCTAssertEqual(resolution.html, html)
        XCTAssertEqual(resolution.omittedImages.count, 1)
    }

    func testSimilarContentIdsStayApart() async {
        let (resolution, _) = await resolve(
            "cid:image10 cid:image1", [image("image1", size: 10), image("image10", size: 20)],
            blobs: ["blob-image1": 10, "blob-image10": 20]
        )
        XCTAssertEqual(resolution.html, "\(dataURI(20)) \(dataURI(10))")
    }

    func testFailedDownloadIsNotReportedAsTooLarge() async {
        let (resolution, _) = await resolve("cid:a", [image("a", size: 10)], blobs: [:])
        XCTAssertEqual(resolution.html, "cid:a")
        XCTAssertTrue(resolution.omittedImages.isEmpty)
    }

    func testClientStopsAtTheLimit() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let blob = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0) })
        let blobId = try await client.uploadBlob(blob, type: "image/png")

        let exact = try await client.downloadBlob(blobId: blobId, name: "a.png", type: "image/png", maxBytes: 70_000)
        XCTAssertEqual(exact, blob)
        do {
            _ = try await client.downloadBlob(blobId: blobId, name: "a.png", type: "image/png", maxBytes: 69_999)
            XCTFail("larger than allowed")
        } catch is BlobTooLargeError {}
    }
}
