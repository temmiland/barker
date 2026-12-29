import XCTest
@testable import Barker

/// Incoming signatures (audit S3): a trusted seal needs a certificate that belongs to the
/// sender, and the OpenSSL path must tell signed, untrusted and tampered apart.
final class SMIMEVerificationTests: XCTestCase {
    private let signer = SMIMESigner(commonName: "Anna", email: "Anna@Example.com", emails: ["anna@example.com"])

    func testTrustedOnlyForTheCertificatesOwnAddress() {
        let trusted = SMIMEStatus.trusted(signer: signer)
        XCTAssertEqual(trusted.bound(toSender: "anna@example.com"), trusted)
        XCTAssertEqual(trusted.bound(toSender: " ANNA@example.COM "), trusted)
    }

    func testForeignSenderLosesTheTrustedSeal() {
        guard case let .untrusted(kept, reason) = SMIMEStatus.trusted(signer: signer).bound(toSender: "ceo@bank.example") else {
            return XCTFail("a certificate for another address must not be trusted")
        }
        XCTAssertEqual(kept, signer)
        XCTAssertTrue(reason.contains("anna@example.com") && reason.contains("ceo@bank.example"), reason)
    }

    func testMissingSenderOrCertificateAddressIsNotTrusted() {
        guard case .untrusted = SMIMEStatus.trusted(signer: signer).bound(toSender: nil) else {
            return XCTFail("no sender to compare")
        }
        let anonymous = SMIMESigner(commonName: "No Mail", email: nil, emails: [])
        guard case .untrusted = SMIMEStatus.trusted(signer: anonymous).bound(toSender: "anna@example.com") else {
            return XCTFail("certificate without an address")
        }
    }

    func testOtherStatesAreLeftAlone() {
        let untrusted = SMIMEStatus.untrusted(signer: signer, reason: "abgelaufen")
        XCTAssertEqual(untrusted.bound(toSender: "someone@else.example"), untrusted)
        XCTAssertEqual(SMIMEStatus.invalid(reason: "x").bound(toSender: nil), .invalid(reason: "x"))
    }

    // MARK: - Real signatures through OpenSSL

    private func signedMessage(text: String = "Grüße") throws -> Data {
        let cert = try TestFixtures.smimeCertificate()
        let body = try SMIMEOutgoingSigner.signedBodyPart(
            entity: RFC5322MessageBuilder.bodyEntity(text: text, attachments: []),
            p12Data: cert.p12Data, passphrase: cert.passphrase
        )
        return RFC5322MessageBuilder.build(
            from: EmailAddress(name: "Demo", email: "demo@barker.app"),
            to: [EmailAddress(name: nil, email: "anna@example.com")], cc: [],
            subject: "Signiert", messageId: "<test@barker.app>", date: Date(),
            inReplyTo: nil, references: nil, bodyPart: body
        )
    }

    func testSelfSignedSignatureIsReadButNotTrusted() async throws {
        let status = await SMIMEVerifier.verify(rawMessage: try signedMessage(), sender: "demo@barker.app")
        guard case let .untrusted(signer, _) = status else {
            return XCTFail("self-signed must be untrusted, got \(status)")
        }
        XCTAssertEqual(signer.commonName, "Barker Test Signer")
        XCTAssertEqual(signer.emails, ["demo@barker.app"])
    }

    func testTamperedContentIsInvalid() async throws {
        let original = String(decoding: try signedMessage(text: "Überweise 10 Euro"), as: UTF8.self)
        // The text part is base64; swap it for a different, equally valid text.
        let forged = Data("Überweise 1000 Euro".utf8).base64EncodedString()
        let genuine = Data("Überweise 10 Euro".utf8).base64EncodedString()
        XCTAssertTrue(original.contains(genuine))
        let tampered = Data(original.replacingOccurrences(of: genuine, with: forged).utf8)
        let status = await SMIMEVerifier.verify(rawMessage: tampered, sender: "demo@barker.app")
        guard case .invalid = status else { return XCTFail("tampered content must be invalid, got \(status)") }
    }

    /// OpenSSL finds the genuine signed part in all of these, but mail servers may take the
    /// text to display from elsewhere.
    func testMessageWithASecondReadingIsInvalid() async throws {
        let original = String(decoding: try signedMessage(), as: UTF8.self)
        let boundary = try XCTUnwrap(
            original.components(separatedBy: "boundary=\"").dropFirst().first?.components(separatedBy: "\"").first
        )
        let headEnd = try XCTUnwrap(original.range(of: "\r\n\r\n"))
        let head = String(original[..<headEnd.lowerBound])
        let body = String(original[headEnd.upperBound...])
        let forgedPart = "Content-Type: text/plain\r\n\r\nÜberweise 1000 Euro\r\n"
        let closing = "--\(boundary)--"
        let parts = body.components(separatedBy: "--\(boundary)")
        XCTAssertEqual(parts.count, 4)
        // OpenSSL cuts lines after 1023 bytes, so what follows starts a line only for it.
        let padding = String(repeating: "x", count: 1023)

        let forgeries = [
            "second content type": head + "\r\nContent-Type: multipart/mixed; boundary=\"other\"\r\n\r\n"
                + "--other\r\n\(forgedPart)--other--\r\n" + body,
            "content type hidden in a long line": "X: " + String(repeating: "x", count: 1020) + head
                + "\r\nContent-Type: multipart/mixed; boundary=\"other\"\r\n\r\n--other\r\n\(forgedPart)--other--\r\n" + body,
            "part after a false end": head + "\r\n\r\n" + body.replacingOccurrences(
                of: closing, with: "\(closing)x\r\n--\(boundary)\r\n\(forgedPart)\(closing)"
            ),
            "boundaries in long lines": head + "\r\n\r\n" + padding + "--\(boundary)" + parts[1]
                + "--\(boundary)" + parts[2] + padding + "\(closing)\r\n--\(boundary)\r\n\(forgedPart)\(closing)\r\n",
        ]
        for (name, forgery) in forgeries {
            let status = await SMIMEVerifier.verify(rawMessage: Data(forgery.utf8), sender: "demo@barker.app")
            guard case .invalid = status else { XCTFail("\(name): \(status)"); continue }
        }
    }

    /// What other programs write differently without changing the meaning.
    func testUsualSpellingsStayReadable() async throws {
        let original = String(decoding: try signedMessage(), as: UTF8.self)
        let boundary = try XCTUnwrap(
            original.components(separatedBy: "boundary=\"").dropFirst().first?.components(separatedBy: "\"").first
        )
        let headEnd = try XCTUnwrap(original.range(of: "\r\n\r\n"))
        let body = String(original[headEnd.upperBound...])
        let variants = [
            "bare line feeds": original.replacingOccurrences(of: "\r\n", with: "\n"),
            "folded": "Subject: x\r\nCONTENT-TYPE: Multipart/Signed; micalg=sha-256;\r\n\tBoundary=\(boundary)\r\n\r\n" + body,
            "padded boundary": original.replacingOccurrences(of: "\r\n--\(boundary)\r\n", with: "\r\n--\(boundary) \r\n"),
            "footer after the end": original + "\r\n_______\r\nListe\r\n",
        ]
        for (name, variant) in variants {
            let status = await SMIMEVerifier.verify(rawMessage: Data(variant.utf8), sender: "demo@barker.app")
            guard case .untrusted = status else { XCTFail("\(name): \(status)"); continue }
        }
    }

    // MARK: - Outgoing signatures

    func testSignatureCarriesTheIntermediateCertificate() throws {
        let cert = try TestFixtures.smimeCertificate("smime-chain")
        XCTAssertEqual(cert.commonName, "Barker Test Chain")
        let signed = try SMIMEOutgoingSigner.signedBodyPart(
            entity: RFC5322MessageBuilder.bodyEntity(text: "x", attachments: []),
            p12Data: cert.p12Data, passphrase: cert.passphrase
        )
        let signaturePart = try XCTUnwrap(
            String(decoding: signed, as: UTF8.self).components(separatedBy: "smime.p7s\"\r\n\r\n").last
        )
        let base64 = try XCTUnwrap(signaturePart.components(separatedBy: "\r\n--").first)
        let signature = try XCTUnwrap(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        // Only the intermediate certificate names the root.
        XCTAssertNotNil(signature.range(of: Data("Barker Test Root".utf8)))
    }

    /// Bare line feeds are not allowed in mail (RFC 5322 §2.3).
    func testSignedMessageOnlyHasCRLF() throws {
        let bytes = [UInt8](try signedMessage())
        XCTAssertFalse(bytes.indices.contains { bytes[$0] == 0x0A && ($0 == 0 || bytes[$0 - 1] != 0x0D) })
    }
}
