import SwiftUI

/// Creates a mailbox or edits an existing custom mailbox (#21).
struct NewMailboxSheet: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let accountId: String
    var mailbox: Mailbox? = nil

    @State private var name = ""
    @State private var parentId: String?
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var showDeleteConfirmation = false
    @State private var didPrefill = false

    private var parentChoices: [Mailbox] {
        let boxes = app.mailboxes(accountId: accountId)
        guard let mailbox else { return boxes.filter { $0.myRights?.mayCreateChild != false } }
        return boxes.filter { box in
            box.id == mailbox.parentId || Mailbox.parentChoices(boxes, excluding: mailbox.id).contains { $0.id == box.id }
        }
    }

    private var hasChildren: Bool {
        guard let mailbox else { return false }
        return app.mailboxes(accountId: accountId).contains { $0.parentId == mailbox.id }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(String(localized: "Name")) {
                    TextField(String(localized: "Postfachname"), text: $name)
                        .disabled(mailbox?.canRename == false)
                }
                Section(String(localized: "Übergeordnetes Postfach")) {
                    Picker(String(localized: "Übergeordnetes Postfach"), selection: $parentId) {
                        Text(String(localized: "Kein übergeordnetes Postfach")).tag(nil as String?)
                        ForEach(AppState.mailboxTree(parentChoices)) { row in
                            Text(String(repeating: "　", count: row.depth) + AppState.displayName(for: row.mailbox))
                                .tag(row.mailbox.id as String?)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.inline)
                    .disabled(mailbox?.canRename == false)
                }
                if let mailbox {
                    Section {
                        Button(String(localized: "Postfach löschen"), role: .destructive) {
                            showDeleteConfirmation = true
                        }
                        .disabled(!mailbox.canDelete || hasChildren || isSaving || !app.isOnline)
                    } footer: {
                        if hasChildren {
                            Text(String(localized: "Zum Löschen zuerst die Unterpostfächer verschieben oder löschen."))
                        }
                    }
                }
                if !app.isOnline {
                    Section {
                        Text(String(localized: "Postfächer können nur mit Internetverbindung geändert werden."))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(isSaving)
            .navigationTitle(mailbox == nil ? String(localized: "Neues Postfach") : String(localized: "Postfach bearbeiten"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "Abbrechen")) { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        create()
                    } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text(mailbox == nil ? String(localized: "Anlegen") : String(localized: "Sichern"))
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving || !app.isOnline || mailbox?.canRename == false)
                }
            }
            .interactiveDismissDisabled(isSaving)
            .onAppear {
                guard !didPrefill else { return }
                didPrefill = true
                if let mailbox {
                    name = mailbox.name
                    parentId = mailbox.parentId
                }
            }
            .confirmationDialog(String(localized: "Postfach löschen?"), isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
                Button(String(localized: "Postfach und enthaltene E-Mails löschen"), role: .destructive) { delete() }
                Button(String(localized: "Abbrechen"), role: .cancel) {}
            } message: {
                Text(String(localized: "„\(mailbox?.name ?? "")“ wird auf dem Server gelöscht. Enthaltene E-Mails werden dauerhaft gelöscht, wenn sie in keinem weiteren Postfach liegen. Dies kann nicht rückgängig gemacht werden."))
            }
            .alert(String(localized: "Fehler"), isPresented: .init(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button(String(localized: "OK"), role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func delete() {
        guard let mailbox else { return }
        isSaving = true
        Task {
            do {
                try await app.deleteMailbox(accountId: accountId, mailboxId: mailbox.id)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isSaving = false
            }
        }
    }

    private func create() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSaving = true
        Task {
            do {
                if let mailbox {
                    try await app.editMailbox(accountId: accountId, mailboxId: mailbox.id, name: trimmed, parentId: parentId)
                } else {
                    try await app.createMailbox(accountId: accountId, name: trimmed, parentId: parentId)
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isSaving = false
            }
        }
    }
}
