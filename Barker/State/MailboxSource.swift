import Foundation

/// One mailbox of one account - the unit a message list reads from.
///
/// An ordinary mailbox list has exactly one of these; the combined inbox has one per
/// account (#73). Everything downstream works off this list rather than off a single
/// account, so both cases run through the same code.
struct MailboxSource: Hashable, Identifiable {
    let accountId: String
    let mailbox: Mailbox

    var id: String { "\(accountId)|\(mailbox.id)" }
}

/// Identifies a mail in a list that can hold mail from several accounts.
///
/// A JMAP id is only unique inside its own account - two accounts on the same server
/// hand out the same ids, and the mock server deliberately serves both of its test
/// users the very same fixtures. So the account has to be part of the identity
/// wherever a list, a selection, a pin, or an undo record points at a mail (#73).
struct MailKey: Hashable {
    let accountId: String
    let emailId: String
}

/// A mail together with the account it came from - what a message list is actually
/// made of.
///
/// The account is not read off the mail itself: `Email` is the JMAP wire model, and
/// JMAP scopes every request to one account, so the protocol has no such field. It
/// comes from the place that did the reading, which always knows which account it
/// asked.
struct MailItem: Identifiable, Hashable {
    let accountId: String
    var email: Email

    var id: MailKey { MailKey(accountId: accountId, emailId: email.id) }

    /// Merge order for the combined inbox: newest first, and for two mails with the
    /// same timestamp (or none at all) a stable tie-break, so the list doesn't
    /// reshuffle itself between two reads of the same data.
    static func isBefore(_ lhs: MailItem, _ rhs: MailItem) -> Bool {
        let left = lhs.email.receivedAt ?? .distantPast
        let right = rhs.email.receivedAt ?? .distantPast
        if left != right { return left > right }
        if lhs.email.id != rhs.email.id { return lhs.email.id > rhs.email.id }
        return lhs.accountId < rhs.accountId
    }
}
