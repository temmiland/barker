import XCTest
@testable import Barker

/// Column navigation of the iPad/Mac layout, against the real `AppState` and
/// `MessageListModel` - neither touches the network before a list is loaded.
@MainActor
final class MailWorkspaceTests: XCTestCase {
    func testMailboxAndAccountSwitchingSharesOneModel() {
        let app = AppState()
        let workspace = MailWorkspace()
        let inbox = Mailbox(id: "inbox", name: "Inbox", role: "inbox")
        let inboxA = MailboxRef(accountId: "a", mailbox: inbox)
        let inboxB = MailboxRef(accountId: "b", mailbox: inbox)
        let mailA = MailKey(accountId: "a", emailId: "same-id")
        let mailB = MailKey(accountId: "b", emailId: "same-id")
        XCTAssertNil(workspace.model)
        XCTAssertNil(workspace.selectedMessage)
        XCTAssertEqual(workspace.preferredColumn, .sidebar)

        workspace.select(inboxA, app: app)
        let firstModel = workspace.model
        XCTAssertEqual(firstModel?.sources.first?.accountId, "a")
        XCTAssertEqual(workspace.preferredColumn, .content)
        workspace.open(mailA)
        XCTAssertEqual(workspace.preferredColumn, .detail)
        workspace.select(inboxA, app: app)
        XCTAssertTrue(workspace.model === firstModel)
        XCTAssertEqual(workspace.selectedMessage, mailA)

        // Identical wire ids in another account still replace both list and detail.
        workspace.select(inboxB, app: app)
        XCTAssertFalse(workspace.model === firstModel)
        XCTAssertNil(workspace.selectedMessage)
        XCTAssertEqual(workspace.model?.sources.first?.accountId, "b")
        workspace.open(mailB)
        XCTAssertNotEqual(workspace.selectedMessage, mailA)
    }

    func testCombinedInboxSelectionAndClearing() {
        let app = AppState()
        let workspace = MailWorkspace()
        let inbox = Mailbox(id: "inbox", name: "Inbox", role: "inbox")
        workspace.selectUnified(app: app)
        XCTAssertNil(workspace.selectedMessage)
        let combinedModel = workspace.model
        XCTAssertNotNil(combinedModel)
        workspace.open(MailKey(accountId: "a", emailId: "1"))
        workspace.open(MailKey(accountId: "b", emailId: "1"))
        XCTAssertEqual(workspace.selectedMessage, MailKey(accountId: "b", emailId: "1"))
        XCTAssertTrue(workspace.model === combinedModel)
        workspace.closeMessage()
        XCTAssertNil(workspace.selectedMessage)
        XCTAssertTrue(workspace.model === combinedModel)
        XCTAssertEqual(workspace.preferredColumn, .content)
        workspace.select(MailboxRef(accountId: "a", mailbox: inbox), app: app)
        workspace.clear()
        XCTAssertNil(workspace.model)
        XCTAssertNil(workspace.mailboxSelection)
        XCTAssertNil(workspace.selectedMessage)
        XCTAssertEqual(workspace.preferredColumn, .sidebar)
    }
}
