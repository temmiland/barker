import XCTest
@testable import Barker

final class MailboxEditingTests: XCTestCase {
    func testLegacyDecodingAndRightsRoundTrip() throws {
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(Mailbox.self, from: Data(#"{"id":"old","name":"Old"}"#.utf8))
        XCTAssertNil(legacy.isSubscribed)
        XCTAssertTrue(legacy.canRename && legacy.canDelete)

        let hidden = try decoder.decode(Mailbox.self, from: Data(#"{"id":"hidden","name":"Hidden","isSubscribed":false,"myRights":{"mayRename":false,"mayDelete":true,"mayCreateChild":false}}"#.utf8))
        XCTAssertEqual(hidden.isSubscribed, false)
        XCTAssertFalse(hidden.canRename)
        XCTAssertTrue(hidden.canDelete)
        XCTAssertEqual(try decoder.decode(Mailbox.self, from: JSONEncoder().encode(hidden)), hidden)

        var role = legacy
        role.role = "inbox"
        XCTAssertFalse(role.canRename || role.canDelete)
    }

    func testParentChoicesExcludeDescendantsRightsAndCycles() {
        let hidden = Mailbox(id: "hidden", name: "Hidden", myRights: MailboxRights(mayCreateChild: false))
        let root = Mailbox(id: "root", name: "Root")
        let child = Mailbox(id: "child", name: "Child", parentId: "root")
        let grandchild = Mailbox(id: "grandchild", name: "Grandchild", parentId: "child")
        let sibling = Mailbox(id: "sibling", name: "Sibling")
        XCTAssertEqual(Mailbox.parentChoices([root, child, grandchild, sibling, hidden], excluding: "root").map(\.id), ["sibling"])
        XCTAssertEqual(Mailbox.parentChoices([root, child, grandchild, sibling], excluding: "child").map(\.id), ["root", "sibling"])
        var cycleRoot = root
        cycleRoot.parentId = "grandchild"
        XCTAssertEqual(Mailbox.parentChoices([cycleRoot, child, grandchild, sibling], excluding: "root").map(\.id), ["sibling"])
    }
}
