import XCTest
@testable import Barker

final class OutgoingAttachmentMIMETests: XCTestCase {
    func testTextOnlyEntityIsNotMultipart() {
        let plain = String(decoding: RFC5322MessageBuilder.bodyEntity(text: "Hallo", attachments: []), as: UTF8.self)
        XCTAssertTrue(plain.hasPrefix("Content-Type: text/plain; charset=utf-8\r\n"))
        XCTAssertFalse(plain.contains("multipart"))
    }

    /// RFC 2045 §6.8: line breaks have to be CRLF before the text is encoded.
    func testTextIsEncodedWithCanonicalLineBreaks() {
        let entity = String(decoding: RFC5322MessageBuilder.bodyEntity(text: "a\nb\r\nc", attachments: []), as: UTF8.self)
        XCTAssertTrue(entity.contains(Data("a\r\nb\r\nc".utf8).base64EncodedString()), entity)
    }

    /// RFC 2046 §5.2.1 forbids base64 for these.
    func testAttachedMailIsSentAsAPlainFile() {
        for type in ["message/rfc822", "Multipart/Mixed"] {
            let entity = String(decoding: RFC5322MessageBuilder.bodyEntity(text: "x", attachments: [
                .init(name: "mail.eml", type: type, data: Data("Subject: x\r\n\r\n".utf8)),
            ]), as: UTF8.self)
            XCTAssertFalse(entity.contains(type), entity)
            XCTAssertTrue(entity.contains("Content-Type: application/octet-stream; name=\"mail.eml\""), entity)
        }
    }

    func testMultipartLayoutNamesInjectionAndBase64() throws {
        let binary = Data((0...255).map(UInt8.init))
        let entity = String(decoding: RFC5322MessageBuilder.bodyEntity(text: "Grüße", attachments: [
            .init(name: "Notes.txt", type: "text/plain", data: Data("notes".utf8)),
            .init(name: "Übersicht März.pdf", type: "application/pdf", data: binary),
            .init(name: "evil\r\nBcc: x@example.com\".bin", type: "application/octet-stream\r\nX: y", data: Data()),
        ]), as: UTF8.self)

        let boundaryLine = entity.components(separatedBy: "\r\n")[0]
        XCTAssertTrue(boundaryLine.hasPrefix("Content-Type: multipart/mixed; boundary=\""))
        let boundary = boundaryLine.split(separator: "\"")[1]
        let parts = entity.components(separatedBy: "--\(boundary)")
        // Preamble, text, three attachments, closing "--".
        XCTAssertEqual(parts.count, 6)
        XCTAssertEqual(parts[5], "--\r\n")
        XCTAssertTrue(parts[1].contains("Content-Type: text/plain; charset=utf-8"))
        XCTAssertTrue(parts[2].contains("Content-Disposition: attachment; filename=\"Notes.txt\""))
        XCTAssertTrue(parts[3].contains("filename*=UTF-8''%C3%9Cbersicht%20M%C3%A4rz.pdf"))
        XCTAssertTrue(parts[3].contains("name=\"=?UTF-8?B?"))
        // Line breaks in a name or type must not start a header of their own.
        XCTAssertFalse(entity.contains("\r\nBcc:"))
        XCTAssertFalse(entity.contains("\r\nX: y"))
        XCTAssertTrue(parts[4].contains("filename*=UTF-8''evil%20Bcc%3A%20x%40example.com%22.bin"))

        let encoded = parts[3].components(separatedBy: "\r\n\r\n")[1].replacingOccurrences(of: "\r\n", with: "")
        XCTAssertEqual(Data(base64Encoded: encoded), binary)
        XCTAssertTrue(entity.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 998 })
        XCTAssertFalse(entity.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
    }
}
