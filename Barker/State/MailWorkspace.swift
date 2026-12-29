import SwiftUI
import Observation

/// The three columns share one list model. Reading, searching and moving a mail
/// therefore update the same list, including in the combined inbox.
@MainActor @Observable
final class MailWorkspace {
    enum MailboxSelection: Hashable {
        case mailbox(accountId: String, mailboxId: String)
        case unified
    }

    var mailboxSelection: MailboxSelection?
    var model: MessageListModel?
    var selectedMessage: MailKey?
    var preferredColumn: NavigationSplitViewColumn = .sidebar

    func select(_ ref: MailboxRef, app: AppState) {
        let selection = MailboxSelection.mailbox(accountId: ref.accountId, mailboxId: ref.mailbox.id)
        if mailboxSelection != selection {
            selectedMessage = nil
            model = MessageListModel(app: app, accountId: ref.accountId, mailbox: ref.mailbox)
            mailboxSelection = selection
        }
        preferredColumn = .content
    }

    func selectUnified(app: AppState) {
        if mailboxSelection != .unified {
            selectedMessage = nil
            model = MessageListModel(app: app, sources: app.unifiedInboxSources, title: AppState.unifiedInboxTitle)
            mailboxSelection = .unified
        }
        preferredColumn = .content
    }

    func open(_ key: MailKey) {
        selectedMessage = key
        preferredColumn = .detail
    }

    func closeMessage() {
        selectedMessage = nil
        preferredColumn = .content
    }

    func clear() {
        selectedMessage = nil
        model = nil
        mailboxSelection = nil
        preferredColumn = .sidebar
    }
}

