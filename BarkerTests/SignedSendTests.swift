import XCTest
@testable import Barker

/// The signed send path builds the raw message itself (audit F1, S4, F12).
final class SignedSendTests: XCTestCase {
    private func raw(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    private func headers(of message: String) -> [String] {
        let head = message.components(separatedBy: "\r\n\r\n").first ?? ""
        return head.components(separatedBy: "\r\n")
    }

    private func build(
        from: EmailAddress = EmailAddress(name: "Demo", email: "demo@barker.app"),
        to: [EmailAddress] = [EmailAddress(name: nil, email: "anna@example.com")],
        subject: String = "Hallo",
        inReplyTo: [String]? = nil,
        references: [String]? = nil
    ) -> String {
        raw(RFC5322MessageBuilder.build(
            from: from, to: to, cc: [], subject: subject,
            messageId: "<id@barker.app>", date: Date(timeIntervalSince1970: 0),
            inReplyTo: inReplyTo, references: references,
            bodyPart: Data("Content-Type: text/plain\r\n\r\nx\r\n".utf8)
        ))
    }

    // MARK: - Header construction

    func testLineBreaksInHeaderValuesNeverStartAHeader() {
        let message = build(
            from: EmailAddress(name: "Demo\r\nX-Evil: 1", email: "demo@barker.app"),
            to: [EmailAddress(name: "Anna", email: "anna@example.com\r\nBcc: spy@example.com")],
            subject: "Re: Hallo\r\nBcc: spy@example.com",
            inReplyTo: ["orig@example.com>\r\nX-Evil: 2"]
        )
        let names = headers(of: message).map { $0.split(separator: ":").first.map(String.init) ?? "" }
        XCTAssertFalse(names.contains("Bcc"), message)
        XCTAssertFalse(names.contains("X-Evil"), message)
        XCTAssertEqual(
            Set(names).subtracting(["From", "To", "Subject", "Date", "Message-Id", "In-Reply-To", "Content-Type"]),
            [], message
        )
    }

    func testDisplayNamesWithSpecialsAreQuoted() {
        let message = build(to: [
            EmailAddress(name: "Doe, John", email: "john@example.com"),
            EmailAddress(name: "Say \"Hi\"", email: "hi@example.com"),
            EmailAddress(name: "Plain Name", email: "plain@example.com"),
        ])
        XCTAssertTrue(message.replacingOccurrences(of: "\r\n ", with: " ").contains(
            "To: \"Doe, John\" <john@example.com>, \"Say \\\"Hi\\\"\" <hi@example.com>, Plain Name <plain@example.com>\r\n"
        ), message)
    }

    /// JMAP hands out message ids without their angle brackets (RFC 8621 §4.1.2.3);
    /// the header needs them (RFC 5322 §3.6.4), or threading breaks for recipients.
    func testReplyHeadersCarryBracketedMessageIds() {
        let message = build(inReplyTo: ["a@example.com"], references: ["<r1@example.com>", "a@example.com"])
        XCTAssertTrue(message.contains("In-Reply-To: <a@example.com>\r\n"), message)
        XCTAssertTrue(message.contains("References: <r1@example.com> <a@example.com>\r\n"), message)
    }

    /// Each encoded word is decoded on its own (RFC 2047 §5), so none may end in the
    /// middle of a character.
    func testEncodedWordsNeverSplitACharacter() throws {
        for padding in 0..<4 {
            let subject = String(repeating: "x", count: padding) + String(repeating: "ä€😀", count: 20)
            let header = try XCTUnwrap(build(subject: subject).components(separatedBy: "\r\nSubject: ").last?
                .components(separatedBy: "\r\nDate:").first)
            let words = header.components(separatedBy: "\r\n ")
            XCTAssertGreaterThan(words.count, 1)
            let decoded = try words.map { word -> String in
                XCTAssertLessThanOrEqual(word.count, 75)
                let base64 = String(word.dropFirst("=?UTF-8?B?".count).dropLast(2))
                return try XCTUnwrap(String(data: XCTUnwrap(Data(base64Encoded: base64)), encoding: .utf8))
            }
            XCTAssertEqual(decoded.joined(), subject)
        }
    }

    /// Longer lines get rejected or broken up on the way (RFC 5322 §2.1.1).
    func testLongHeadersAreFolded() {
        let addresses = (0..<100).map { EmailAddress(name: "Doe, John \($0)", email: "john.doe.\($0)@example.com") }
        let ids = (0..<50).map { "message-\($0).0123456789abcdef0123456789abcdef@example.com" }
        let message = build(to: addresses, subject: String(repeating: "word ", count: 300), references: ids)
        XCTAssertTrue(message.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 998 })
        let unfolded = message.replacingOccurrences(of: "\r\n ", with: " ")
        XCTAssertTrue(unfolded.contains(
            "To: " + addresses.map { "\"\($0.name!)\" <\($0.email!)>" }.joined(separator: ", ") + "\r\n"
        ))
        XCTAssertTrue(unfolded.contains("References: " + ids.map { "<\($0)>" }.joined(separator: " ") + "\r\n"))
    }

    // MARK: - Envelope

    func testEnvelopeNamesEveryRecipientOnce() throws {
        let mail = JMAPClient.OutgoingMail(
            to: [EmailAddress(name: "Anna", email: "anna@example.com")],
            cc: [EmailAddress(name: nil, email: "Anna@Example.com"), EmailAddress(name: nil, email: "carl@example.com")],
            bcc: [EmailAddress(name: nil, email: "hidden@example.com"), EmailAddress(name: nil, email: nil)],
            subject: "x", body: "y"
        )
        let envelope = JMAPClient.submissionEnvelope(
            identity: Identity(id: "i1", name: "Demo", email: "demo@barker.app"), mail: mail
        )
        let from = try XCTUnwrap(envelope["mailFrom"] as? [String: Any])
        XCTAssertEqual(from["email"] as? String, "demo@barker.app")
        let rcpt = try XCTUnwrap(envelope["rcptTo"] as? [[String: Any]]).compactMap { $0["email"] as? String }
        XCTAssertEqual(rcpt, ["anna@example.com", "carl@example.com", "hidden@example.com"])
    }

    // MARK: - End to end against the mock

    func testSignedSendDeliversToBccWithoutRevealingIt() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let cert = try TestFixtures.smimeCertificate()
        let boxes = try await client.fetchMailboxes()
        let drafts = try XCTUnwrap(boxes.first { $0.role == "drafts" })
        let sent = try XCTUnwrap(boxes.first { $0.role == "sent" })
        let subject = "Signiert \(UUID().uuidString)"
        let mail = JMAPClient.OutgoingMail(
            to: [EmailAddress(name: "Anna", email: "anna@example.com")],
            cc: [EmailAddress(name: nil, email: "carl@example.com")],
            bcc: [EmailAddress(name: nil, email: "hidden@example.com")],
            subject: subject, body: "Grüße"
        )
        try await client.sendSigned(
            mail, identity: Identity(id: "i1", name: "Demo Nutzer", email: MockJMAPServer.user),
            cert: cert, draftsMailboxId: drafts.id, sentMailboxId: sent.id
        )

        let responses = try await client.call([["Debug/submissions", [String: Any](), "0"]])
        let submissions = try XCTUnwrap(try client.response(responses, "Debug/submissions").args["list"] as? [[String: Any]])
        let submission = try XCTUnwrap(submissions.last)
        let recipients = Set(try XCTUnwrap(submission["recipients"] as? [String]))
        XCTAssertEqual(recipients, ["anna@example.com", "carl@example.com", "hidden@example.com"])

        // The Bcc recipient reaches the envelope, never the headers everyone receives.
        let emailId = try XCTUnwrap(submission["emailId"] as? String)
        let stored = try await client.fetchEmail(id: emailId)
        XCTAssertEqual(stored.subject, subject)
        let rawMessage = try await client.downloadBlob(
            blobId: try XCTUnwrap(stored.blobId), name: "message.eml", type: "message/rfc822"
        )
        XCTAssertFalse(headers(of: raw(rawMessage)).contains { $0.lowercased().hasPrefix("bcc:") })
        XCTAssertFalse(raw(rawMessage).contains("hidden@example.com"))
    }
}
