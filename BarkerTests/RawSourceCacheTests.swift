import XCTest
@testable import Barker

/// The signature check and the display problem export must never get another mail's source.
@MainActor
final class RawSourceCacheTests: XCTestCase {
    private let first = MailKey(accountId: "a1", emailId: "m1")
    private let second = MailKey(accountId: "a1", emailId: "m2")

    /// Starts loading `first`, then opens `second` while that download is still running.
    private func moveOnDuringDownload(
        _ cache: RawSourceCache
    ) async -> (download: Task<Data, Error>, finish: () -> Void) {
        cache.open(first)
        let started = expectation(description: "download started")
        let (gate, continuation) = AsyncStream.makeStream(of: Void.self)
        let key = first
        let download = Task {
            try await cache.data(for: key, blobId: "b1") {
                started.fulfill()
                for await _ in gate {}
                return Data("first".utf8)
            }
        }
        await fulfillment(of: [started], timeout: 5)
        cache.open(second)
        return (download, { continuation.finish() })
    }

    func testLateDownloadIsNotUsedForTheNextMail() async throws {
        let cache = RawSourceCache()
        let (download, finish) = await moveOnDuringDownload(cache)
        finish()
        let late = try await download.value
        XCTAssertEqual(late, Data("first".utf8))

        let source = try await cache.data(for: second, blobId: "b2") { Data("second".utf8) }
        XCTAssertEqual(source, Data("second".utf8))
    }

    func testLateDownloadDoesNotReplaceTheNextMailsSource() async throws {
        let cache = RawSourceCache()
        let (download, finish) = await moveOnDuringDownload(cache)
        _ = try await cache.data(for: second, blobId: "b2") { Data("second".utf8) }
        finish()
        _ = try await download.value

        let source = try await cache.data(for: second, blobId: "b2") {
            XCTFail("already loaded")
            return Data()
        }
        XCTAssertEqual(source, Data("second".utf8))
    }

    func testSameMailIdInAnotherAccountIsAnotherMail() async throws {
        let cache = RawSourceCache()
        cache.open(first)
        _ = try await cache.data(for: first, blobId: "b1") { Data("first".utf8) }
        let other = MailKey(accountId: "a2", emailId: first.emailId)
        let source = try await cache.data(for: other, blobId: "b1") { Data("other".utf8) }
        XCTAssertEqual(source, Data("other".utf8))
    }
}
