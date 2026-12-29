import XCTest
@testable import Barker

/// A mail goes out at most once, however the connection behaves while sending, and a
/// forwarded attachment is only ever looked up in the account it belongs to.
@MainActor
final class OutgoingSendTests: XCTestCase {
    private struct Setup {
        let client: JMAPClient
        let drafts: String
        let sent: String
        let identity = Identity(id: "i1", name: "Demo Nutzer", email: MockJMAPServer.user)
    }

    private func makeSetup() async throws -> Setup {
        let client = try await MockJMAPServer.connectedClient()
        // The mock outlives a test, and a failed one must not take the next with it.
        addTeardownBlock { try await Self.setFaults(client) }
        let boxes = try await client.fetchMailboxes()
        return Setup(
            client: client,
            drafts: try XCTUnwrap(boxes.first { $0.role == "drafts" }?.id),
            sent: try XCTUnwrap(boxes.first { $0.role == "sent" }?.id)
        )
    }

    private nonisolated static func setFaults(
        _ client: JMAPClient, submission: String? = nil, thenUnreachable: Bool = false
    ) async throws {
        var faults: [String: Any] = ["thenUnreachable": thenUnreachable]
        if let submission { faults["submission"] = submission }
        try await client.call([["Debug/faults", faults, "0"]])
    }

    private func mail(_ subject: String, body: String = "Hallo") -> JMAPClient.OutgoingMail {
        JMAPClient.OutgoingMail(to: [EmailAddress(name: nil, email: "anna@example.com")], subject: subject, body: body)
    }

    private func send(
        _ mail: JMAPClient.OutgoingMail, with outgoing: OutgoingSend, _ setup: Setup, cert: SMIMECertRecord? = nil
    ) async throws {
        let content = OutgoingSend.Content(
            mail: mail, accountId: "test", identity: setup.identity, isSigned: cert != nil
        )
        try await outgoing.send(
            content, through: setup.client, draftsMailboxId: setup.drafts, sentMailboxId: setup.sent
        ) { messageId in
            if let cert {
                return try await setup.client.importSigned(
                    mail, identity: setup.identity, cert: cert, draftsMailboxId: setup.drafts,
                    messageId: messageId
                )
            }
            return try await setup.client.saveDraft(
                mail, identity: setup.identity, draftsMailboxId: setup.drafts, messageId: messageId
            )
        }
    }

    private func submissionCount(_ client: JMAPClient, subject: String) async throws -> Int {
        let responses = try await client.call([["Debug/submissions", [String: Any](), "0"]])
        let list = try client.response(responses, "Debug/submissions").args["list"] as? [[String: Any]]
        return try XCTUnwrap(list).filter { $0["subject"] as? String == subject }.count
    }

    private func mailCount(_ client: JMAPClient, mailboxId: String, subject: String) async throws -> Int {
        let result = try await client.queryEmails(mailboxId: mailboxId, search: nil, position: 0, limit: 500)
        return result.emails.filter { $0.subject == subject }.count
    }

    // MARK: - Lost answers

    private func checkLostAnswerStillCountsAsSent(cert: SMIMECertRecord?) async throws {
        let setup = try await makeSetup()
        let subject = "Antwort verloren \(UUID().uuidString)"
        try await Self.setFaults(setup.client, submission: "after")
        try await send(mail(subject), with: OutgoingSend(), setup, cert: cert)

        let submissions = try await submissionCount(setup.client, subject: subject)
        XCTAssertEqual(submissions, 1)
        let sent = try await mailCount(setup.client, mailboxId: setup.sent, subject: subject)
        XCTAssertEqual(sent, 1)
    }

    func testLostAnswerStillCountsAsSent() async throws {
        try await checkLostAnswerStillCountsAsSent(cert: nil)
    }

    func testLostAnswerStillCountsAsSentWhenSigned() async throws {
        try await checkLostAnswerStillCountsAsSent(cert: TestFixtures.smimeCertificate())
    }

    private func checkRetryAsksBeforeSendingAgain(cert: SMIMECertRecord?) async throws {
        let setup = try await makeSetup()
        let subject = "Status unklar \(UUID().uuidString)"
        let outgoing = OutgoingSend()
        try await Self.setFaults(setup.client, submission: "after", thenUnreachable: true)
        // The second try fails while the server still can't be asked - it must not submit.
        for _ in 1...2 {
            do {
                try await send(mail(subject), with: outgoing, setup, cert: cert)
                XCTFail("The outcome can't be known yet")
            } catch OutgoingSend.Failure.statusUnknown {}
        }

        try await Self.setFaults(setup.client)
        try await send(mail(subject), with: outgoing, setup, cert: cert)
        let submissions = try await submissionCount(setup.client, subject: subject)
        XCTAssertEqual(submissions, 1)
        let sent = try await mailCount(setup.client, mailboxId: setup.sent, subject: subject)
        XCTAssertEqual(sent, 1)
    }

    func testRetryAsksBeforeSendingAgain() async throws {
        try await checkRetryAsksBeforeSendingAgain(cert: nil)
    }

    func testRetryAsksBeforeSendingAgainWhenSigned() async throws {
        try await checkRetryAsksBeforeSendingAgain(cert: TestFixtures.smimeCertificate())
    }

    func testRetryAfterAnUnprocessedRequestSendsTheStoredMail() async throws {
        let setup = try await makeSetup()
        let subject = "Nicht angekommen \(UUID().uuidString)"
        let outgoing = OutgoingSend()
        try await Self.setFaults(setup.client, submission: "before")
        do {
            try await send(mail(subject), with: outgoing, setup)
            XCTFail("Nothing was sent")
        } catch {}
        var submissions = try await submissionCount(setup.client, subject: subject)
        XCTAssertEqual(submissions, 0)

        try await Self.setFaults(setup.client)
        try await send(mail(subject), with: outgoing, setup)
        submissions = try await submissionCount(setup.client, subject: subject)
        XCTAssertEqual(submissions, 1)
        let leftDrafts = try await mailCount(setup.client, mailboxId: setup.drafts, subject: subject)
        XCTAssertEqual(leftDrafts, 0)
    }

    // MARK: - Changes between attempts

    func testChangedMailIsNotPassedOffAsTheOneAlreadySent() async throws {
        let setup = try await makeSetup()
        let subject = "Geändert \(UUID().uuidString)"
        let outgoing = OutgoingSend()
        try await Self.setFaults(setup.client, submission: "after", thenUnreachable: true)
        do {
            try await send(mail(subject), with: outgoing, setup)
            XCTFail("The outcome can't be known yet")
        } catch OutgoingSend.Failure.statusUnknown {}

        try await Self.setFaults(setup.client)
        do {
            try await send(mail(subject, body: "Neu"), with: outgoing, setup)
            XCTFail("The user has to hear that the first version went out")
        } catch OutgoingSend.Failure.earlierVersionSent {}
        var submissions = try await submissionCount(setup.client, subject: subject)
        XCTAssertEqual(submissions, 1)

        // Told so, sending once more is the user's decision.
        try await send(mail(subject, body: "Neu"), with: outgoing, setup)
        submissions = try await submissionCount(setup.client, subject: subject)
        XCTAssertEqual(submissions, 2)
    }

    func testChangedMailReplacesTheUnsentCopy() async throws {
        let setup = try await makeSetup()
        let subject = "Ersetzt \(UUID().uuidString)"
        let outgoing = OutgoingSend()
        try await Self.setFaults(setup.client, submission: "before")
        do {
            try await send(mail(subject), with: outgoing, setup)
            XCTFail("Nothing was sent")
        } catch {}

        try await Self.setFaults(setup.client)
        try await send(mail(subject, body: "Neu"), with: outgoing, setup)
        let submissions = try await submissionCount(setup.client, subject: subject)
        XCTAssertEqual(submissions, 1)
        let leftDrafts = try await mailCount(setup.client, mailboxId: setup.drafts, subject: subject)
        XCTAssertEqual(leftDrafts, 0)
    }

    /// A request that reaches the server late must not add a second submission.
    func testSubmissionBasedOnAnOutdatedStateIsRefused() async throws {
        let setup = try await makeSetup()
        let subject = "Verspätet \(UUID().uuidString)"
        let emailId = try await setup.client.saveDraft(
            mail(subject), identity: setup.identity, draftsMailboxId: setup.drafts
        )
        let status = try await setup.client.submissionStatus(emailId: emailId, sentMailboxId: setup.sent)
        XCTAssertFalse(status.isSubmitted)
        func submit() async throws {
            try await setup.client.submit(
                emailId: emailId, identityId: setup.identity.id, envelope: nil,
                sentMailboxId: setup.sent, ifInState: status.state
            )
        }
        try await submit()
        do {
            try await submit()
            XCTFail("The state has moved on")
        } catch let error as JMAPError {
            XCTAssertEqual(error.methodErrorType, "stateMismatch")
        }
        let submissions = try await submissionCount(setup.client, subject: subject)
        XCTAssertEqual(submissions, 1)
    }

    // MARK: - Forwarded attachments

    private func forwarded(blobId: String) -> JMAPClient.OutgoingAttachment {
        .init(name: "a.txt", type: "text/plain", size: 5, content: .blob(id: blobId))
    }

    func testForwardingWithoutTheSourceAccountFails() async throws {
        do {
            _ = try await JMAPClient.OutgoingAttachment.resolved(
                [forwarded(blobId: "b1")], sourceAccountId: "a", source: nil, sendingAccountId: "b"
            )
            XCTFail("A blob id must never reach another account")
        } catch is JMAPClient.OutgoingAttachment.SourceAccountUnavailable {}
    }

    func testAttachmentsWithoutForeignBlobsNeedNoSourceAccount() async throws {
        let picked = JMAPClient.OutgoingAttachment(
            name: "b.txt", type: "text/plain", size: 1, content: .data(Data("x".utf8))
        )
        let fromDevice = try await JMAPClient.OutgoingAttachment.resolved(
            [picked], sourceAccountId: "a", source: nil, sendingAccountId: "b"
        )
        XCTAssertEqual(fromDevice.map(\.id), [picked.id])

        let own = try await JMAPClient.OutgoingAttachment.resolved(
            [forwarded(blobId: "b1")], sourceAccountId: "a", source: nil, sendingAccountId: "a"
        )
        guard case .blob(let id)? = own.first?.content else { return XCTFail("Reference expected") }
        XCTAssertEqual(id, "b1")
    }

    func testForwardingToAnotherAccountCarriesTheBytes() async throws {
        let client = try await MockJMAPServer.connectedClient()
        let blobId = try await client.uploadBlob(Data("Hallo".utf8), type: "text/plain")
        let attachment = forwarded(blobId: blobId)
        let resolved = try await JMAPClient.OutgoingAttachment.resolved(
            [attachment], sourceAccountId: "a", source: client, sendingAccountId: "b"
        )
        guard case .data(let data)? = resolved.first?.content else { return XCTFail("Bytes expected") }
        XCTAssertEqual(data, Data("Hallo".utf8))
        XCTAssertEqual(resolved.first?.id, attachment.id)
    }
}
