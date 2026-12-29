import XCTest
@testable import Barker

/// Every file in a mail is either rendered in the body or listed as an attachment.
final class VisibleAttachmentsTests: XCTestCase {
    private func part(
        _ blobId: String, type: String = "image/jpeg", disposition: String? = "inline", cid: String? = nil
    ) -> EmailBodyPart {
        EmailBodyPart(blobId: blobId, type: type, disposition: disposition, cid: cid)
    }

    private func visible(_ email: Email) -> [String?] { email.visibleAttachments.map(\.blobId) }

    /// Text, photo, text - the way iPhones send photos. The server lists the photo in both
    /// bodies and not in `attachments` (RFC 8621 §4.1.4).
    func testInlinePhotoBetweenTextIsListedOnce() {
        let text = EmailBodyPart(partId: "1", blobId: "t", type: "text/plain")
        let body = [text, part("photo"), text]
        let email = Email(
            id: "e", bodyValues: ["1": EmailBodyValue(value: "Hallo")],
            textBody: body, htmlBody: body, attachments: [part("pdf", type: "application/pdf", disposition: "attachment")]
        )
        XCTAssertEqual(visible(email), ["pdf", "photo"])
    }

    func testOnlyInlineImagesTheBodyShowsAreHidden() {
        let email = Email(
            id: "e", bodyValues: ["1": EmailBodyValue(value: "<img src=\"cid:logo1@x\"><img src='cid:logo10@x'>")],
            htmlBody: [EmailBodyPart(partId: "1", type: "text/html")],
            attachments: [part("a", cid: "logo1@x"), part("b", cid: "<logo10@x>"), part("c", cid: "logo@x")]
        )
        XCTAssertEqual(visible(email), ["c"])
    }

    func testPlainTextMailListsInlineImages() {
        let email = Email(
            id: "e", bodyValues: ["1": EmailBodyValue(value: "Hallo")],
            textBody: [EmailBodyPart(partId: "1", type: "text/plain")], attachments: [part("a", cid: "a@x")]
        )
        XCTAssertEqual(visible(email), ["a"])
    }

    func testDetachedSignatureIsNotAnAttachment() {
        let email = Email(id: "e", attachments: [part("s", type: "application/pkcs7-signature", disposition: "attachment")])
        XCTAssertTrue(visible(email).isEmpty)
    }
}
