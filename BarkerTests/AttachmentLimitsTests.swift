import XCTest
@testable import Barker

final class AttachmentLimitsTests: XCTestCase {
    private let small = AttachmentLimits.Item(name: "klein.txt", size: 1_000, needsUpload: true)
    private let big = AttachmentLimits.Item(name: "groß.pdf", size: 8_000_000, needsUpload: true)
    private let forwarded = AttachmentLimits.Item(name: "weitergeleitet.mov", size: 8_000_000, needsUpload: false)

    func testNothingIsCheckedWithoutAnnouncedLimits() {
        XCTAssertNil(AttachmentLimits().violation(for: [big, big, big], signed: true))
    }

    func testPerFileLimitAppliesToUploadsOnly() {
        let upload = AttachmentLimits(maxUploadSize: 5_000_000)
        XCTAssertEqual(upload.violation(for: [small, big]), .fileTooLarge(name: "groß.pdf", limit: 5_000_000))
        // A forwarded blob stays on the server and is never uploaded.
        XCTAssertNil(upload.violation(for: [small, forwarded]))
    }

    func testPerMessageLimitCountsEveryAttachment() {
        let perEmail = AttachmentLimits(maxAttachmentsPerEmail: 10_000_000)
        XCTAssertNil(perEmail.violation(for: [big]))
        XCTAssertEqual(perEmail.violation(for: [big, forwarded]), .totalTooLarge(limit: 10_000_000))
    }

    func testSignedMailIsOneEncodedUpload() {
        let signed = AttachmentLimits(maxUploadSize: 10_000_000)
        XCTAssertNil(signed.violation(for: [big]))
        XCTAssertEqual(signed.violation(for: [big], signed: true), .signedMessageTooLarge(limit: 10_000_000))
        XCTAssertNil(signed.violation(for: [small], signed: true))
    }

    func testPerMessageLimitIsReportedFirst() {
        let both = AttachmentLimits(maxUploadSize: 5_000_000, maxAttachmentsPerEmail: 10_000_000)
        XCTAssertEqual(both.violation(for: [big, big]), .totalTooLarge(limit: 10_000_000))
    }
}
