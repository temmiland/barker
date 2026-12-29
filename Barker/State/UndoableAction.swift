import Foundation

/// The last mail action that can be taken back, and what taking it back means (#70).
///
/// Only one is ever kept. Shake-to-undo is a single step everywhere else on iOS, and a
/// stack would invite exactly the confusion this feature is meant to prevent: shaking
/// twice to reach an action you can no longer see.
struct UndoableAction {
    enum Inverse {
        /// The value each mail's keyword had *before*, per mail. A batch action assigns
        /// one value to every selected mail, but they did not all start there - a single
        /// value to restore would quietly rewrite the ones that were already in it.
        case setKeyword(String, previous: [MailKey: Bool])
        /// The mailbox each mail came from, per mail. Not one shared mailbox: a search
        /// across all mailboxes puts mails from several of them in the same list, and
        /// filing them all back into the one the action was triggered from would put
        /// them somewhere they had never been.
        case move(previous: [MailKey: String])
    }

    /// Keyed by account and mail, not by mail id alone: the combined inbox (#73) can
    /// put mail from several accounts into one action, and a JMAP id is only unique
    /// within its own account.
    let keys: [MailKey]
    let inverse: Inverse
    /// What the dialog says was done, already in the right plural for `keys`.
    let title: String

    static func title(_ singular: String, _ plural: String, count: Int) -> String {
        count == 1 ? singular : "\(count) \(plural)"
    }
}
