import AudioToolbox
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum ComposeMode: Codable, Equatable, Identifiable {
    case new(to: String? = nil)
    case reply(Email, all: Bool)
    case forward(Email)

    var id: String {
        switch self {
        case .new(let to): return "new-\(to ?? "")"
        case .reply(let email, let all): return "reply-\(all)-\(email.id)"
        case .forward(let email): return "forward-\(email.id)"
        }
    }
}

struct ComposeView: View {
    private static let mailSentSoundID: SystemSoundID = 1001

    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    let mode: ComposeMode
    let initialAccountId: String
    private let restored: RestoredCompose?

    init(mode: ComposeMode, accountId: String) {
        self.mode = mode
        self.initialAccountId = accountId
        restored = nil
        _selectedAccountId = State(initialValue: accountId)
    }

    /// Opens a mail again that was being written when the app ended.
    init(restoring compose: RestoredCompose, clients: [String: JMAPClient]) {
        let draft = compose.draft
        mode = draft.mode
        initialAccountId = draft.accountId
        restored = compose
        // The sender's account may have been removed on another device.
        let hasSender = clients[draft.senderAccountId] != nil
        _selectedAccountId = State(initialValue: hasSender ? draft.senderAccountId : draft.accountId)
        _selectedIdentityId = State(initialValue: hasSender ? draft.identityOptionId : nil)
        _outgoingSend = State(initialValue: OutgoingSend(record: draft.sending, clients: clients))
        _composerId = State(initialValue: draft.id)
    }

    /// A selectable sender address: either one of the user's own accounts or a
    /// server-side configured alias (JMAP identity) within it.
    private struct IdentityOption: Identifiable {
        let accountId: String
        let identity: Identity
        var id: String { ComposeDraft.optionId(accountId: accountId, identity: identity) }
        var displayEmail: String { identity.email }
    }

    /// Which freetext address field the recipient-suggestion list currently belongs
    /// to (see `addressRow`/`suggestionList`). One field can be focused at a time.
    private enum AddressField: Hashable {
        case to, cc, bcc
    }

    private let store = MailStore.shared

    @State private var selectedAccountId: String
    @State private var selectedIdentityId: String?
    @State private var identityOptions: [IdentityOption] = []
    @State private var to = ""
    @State private var cc = ""
    @State private var bcc = ""
    @State private var subject = ""
    @FocusState private var focusedAddressField: AddressField?
    @State private var suggestions: [MailStore.KnownRecipient] = []
    /// Bumped on every text/focus change so a slow query that resolves after a
    /// newer one can't overwrite it with stale results (see `updateSuggestions`).
    @State private var suggestionsGeneration = 0
    /// The part the user can edit (see TextEditor below). For replies/forwards,
    /// the original content is kept separately in `quotedBlock` and shown read-only
    /// underneath instead of being concatenated into the same text field - this lets
    /// new text be visually distinguished from the quote.
    @State private var newText = ""
    @AppStorage(MailPreferences.signatureKey, store: MailPreferences.store)
    private var signature = MailPreferences.defaultSignature
    @State private var quotedBlock = ""
    @State private var showCcBcc = false
    @State private var isSending = false
    @State private var errorMessage: String?
    @State private var didPrefill = false
    @State private var originalNewText = ""
    /// The fields as prefilled for a reply or forward - only a change to them is one the
    /// user would lose by closing.
    @State private var originalTo = ""
    @State private var originalCc = ""
    @State private var originalSubject = ""
    @State private var showDiscardDialog = false
    @FocusState private var bodyFocused: Bool
    @State private var attachments: [JMAPClient.OutgoingAttachment] = []
    @State private var originalAttachmentIds: [UUID] = []
    @State private var showPhotoPicker = false
    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    /// Picked files still being read - sending waits for them, otherwise the mail
    /// would go out without an attachment the user already sees as added.
    @State private var loadingAttachments = 0
    /// The tasks reading those files, so "Entwurf sichern" can wait for them instead
    /// of saving a draft without them (#104).
    @State private var pendingAttachmentLoads: [Task<Void, Never>] = []
    @State private var photoCounter = 0
    @State private var isSavingDraft = false
    /// Remembers a failed attempt to send, so that trying again can't send twice.
    @State private var outgoingSend = OutgoingSend()
    /// Share of the attachment uploads done while sending or saving, nil otherwise.
    @State private var uploadProgress: Double?
    /// Registers this window with `AppState.openComposers` while it is on screen, and names
    /// its content in the store.
    @State private var composerId = UUID()
    /// Keeps the content on the device while it is being written.
    @State private var autosave = ComposeAutosave()

    private var isBusy: Bool { isSending || isSavingDraft }

    private var currentFromEmail: String {
        if let selectedIdentityId, let option = identityOptions.first(where: { $0.id == selectedIdentityId }) {
            return option.displayEmail
        }
        return app.email(accountId: selectedAccountId)
    }

    private var canSend: Bool {
        let recipients = AddressInput.parse(to)
        let copies = AddressInput.parse(cc) + AddressInput.parse(bcc)
        return !recipients.isEmpty && (recipients + copies).allSatisfy(AddressInput.isPlausible)
            && !isBusy && loadingAttachments == 0
    }

    /// As in Mail: Only if something has changed since opening is the user asked
    /// to discard/save on cancel instead of dismissing directly.
    private var hasChanges: Bool {
        to.trimmingCharacters(in: .whitespaces) != originalTo
            || cc.trimmingCharacters(in: .whitespaces) != originalCc
            || !bcc.trimmingCharacters(in: .whitespaces).isEmpty
            || subject.trimmingCharacters(in: .whitespaces) != originalSubject
            || newText != originalNewText
            || loadingAttachments > 0
            || attachments.map(\.id) != originalAttachmentIds
            // An attempt to send may have left a copy on the server.
            || !outgoingSend.record.isEmpty
    }

    /// The body that is actually saved/sent: edited text plus - if
    /// present - the read-only displayed quote, only assembled here.
    private var composedBody: String {
        ComposeDraft.body(newText: newText, quotedBlock: quotedBlock)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    addressRow(label: String(localized: "An:"), text: $to, field: .to)
                    if focusedAddressField == .to { suggestionList }
                    separator

                    if showCcBcc {
                        addressRow(label: String(localized: "Kopie:"), text: $cc, field: .cc)
                        if focusedAddressField == .cc { suggestionList }
                        separator
                        addressRow(label: String(localized: "Blindkopie:"), text: $bcc, field: .bcc)
                        if focusedAddressField == .bcc { suggestionList }
                        separator
                        fromRow
                        separator
                    } else {
                        Button {
                            showCcBcc = true
                        } label: {
                            HStack(spacing: 4) {
                                Text(String(localized: "Kopie/Blindkopie, Von:"))
                                    .foregroundStyle(.secondary)
                                Text(currentFromEmail)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .font(.body)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        separator
                    }

                    HStack {
                        Text(String(localized: "Betreff:"))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        TextField("", text: $subject)
                            .accessibilityLabel(String(localized: "Betreff"))
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    separator

                    if !attachments.isEmpty || loadingAttachments > 0 || uploadProgress != nil {
                        attachmentList
                        separator
                    }

                    TextEditor(text: $newText)
                        .focused($bodyFocused)
                        .accessibilityLabel(String(localized: "Nachrichtentext"))
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: quotedBlock.isEmpty ? 320 : 160)
                        .padding(.horizontal, 12)
                        .padding(.top, 4)

                    if !quotedBlock.isEmpty {
                        separator
                        QuoteFormattedText(quotedBlock)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                }
                // What goes out is what was in the fields when sending or saving started.
                // Anything typed after that would vanish with the window.
                .disabled(isBusy)
            }
            .navigationTitle(subject.isEmpty ? String(localized: "Neue E‑Mail") : subject)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: handleCancel) {
                        Image(systemName: "xmark")
                    }
                    .disabled(isBusy)
                    .accessibilityLabel(String(localized: "Schließen"))
                    // Anchored to the button itself, otherwise the system picks an
                    // arbitrary anchor across the entire content and the dialog
                    // appears in the wrong place.
                    .confirmationDialog("", isPresented: $showDiscardDialog, titleVisibility: .hidden) {
                        Button(String(localized: "Entwurf löschen"), role: .destructive) { discard() }
                        Button(String(localized: "Entwurf sichern")) { saveDraft() }
                        Button(String(localized: "Abbrechen"), role: .cancel) {}
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showPhotoPicker = true
                        } label: {
                            Label(String(localized: "Foto oder Video"), systemImage: "photo.on.rectangle")
                        }
                        Button {
                            showFileImporter = true
                        } label: {
                            Label(String(localized: "Datei"), systemImage: "folder")
                        }
                    } label: {
                        Image(systemName: "paperclip")
                    }
                    .accessibilityLabel(String(localized: "Anhang hinzufügen"))
                    .disabled(isBusy)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: send) {
                        if isSending {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.up")
                                .fontWeight(.semibold)
                                .frame(width: 20, height: 20)
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .tint(.blue)
                    .disabled(!canSend)
                    .accessibilityLabel(String(localized: "Senden"))
                }
            }
            .photosPicker(
                isPresented: $showPhotoPicker, selection: $photoSelection,
                matching: .any(of: [.images, .videos])
            )
            .onChange(of: photoSelection) { _, items in
                guard !items.isEmpty else { return }
                photoSelection = []
                pendingAttachmentLoads.append(Task { await addPhotos(items) })
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): pendingAttachmentLoads.append(Task { await addFiles(urls) })
                case .failure(let error): errorMessage = error.localizedDescription
                }
            }
            .alert(String(localized: "Fehler"), isPresented: .init(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button(String(localized: "OK"), role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear {
                app.openComposers.insert(composerId)
                prefill()
                Task { await loadIdentityOptions() }
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-autoComposeExpanded") {
                    showCcBcc = true
                }
                if ProcessInfo.processInfo.arguments.contains("-autoComposeFilled") {
                    to = "anna.schmidt@beispielpost.de"
                }
                if ProcessInfo.processInfo.arguments.contains("-autoComposeAttachments") {
                    let pdf = Data(repeating: 0x25, count: 184_320)
                    let text = Data("Notizen".utf8)
                    attachments = [
                        .init(name: "Übersicht März.pdf", type: "application/pdf", size: pdf.count, content: .data(pdf)),
                        .init(name: "Notizen.txt", type: "text/plain", size: text.count, content: .data(text)),
                    ]
                }
                if ProcessInfo.processInfo.arguments.contains("-autoComposeSend") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { send() }
                }
                if ProcessInfo.processInfo.arguments.contains("-autoComposeSaveDraft") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { saveDraft() }
                }
                if ProcessInfo.processInfo.arguments.contains("-autoComposeSuggestions") {
                    to = "miller"
                    DispatchQueue.main.async { focusedAddressField = .to }
                }
                if ProcessInfo.processInfo.arguments.contains("-autoComposeCancelEmpty") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        handleCancel()
                    }
                }
                if ProcessInfo.processInfo.arguments.contains("-autoComposeDiscardDialog") {
                    to = "Temmi Pietsch"
                    newText = "Ghhgg"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        showDiscardDialog = true
                    }
                }
                #endif
            }
            .onChange(of: savedFields) { _, _ in
                autosave.schedule { saveOnDevice() }
            }
            .onChange(of: scenePhase) { _, phase in
                // The app may be ended without further notice from here on.
                if phase != .active { saveOnDevice() }
            }
            .onChange(of: to) { _, newValue in updateSuggestions(for: .to, text: newValue) }
            .onChange(of: cc) { _, newValue in updateSuggestions(for: .cc, text: newValue) }
            .onChange(of: bcc) { _, newValue in updateSuggestions(for: .bcc, text: newValue) }
            .onChange(of: focusedAddressField) { _, field in handleAddressFocusChange(field) }
            .onChange(of: selectedAccountId) { _, _ in refreshSuggestionsForFocusedField() }
        }
        .interactiveDismissDisabled(isBusy || hasChanges)
        .onDisappear {
            // On the Mac, closing the last window quits the app.
            saveOnDevice()
            app.openComposers.remove(composerId)
            // A reminder tapped in the meantime has waited for this window to close.
            Task { await app.openPendingMessageReminder() }
        }
    }

    private var separator: some View {
        Divider().padding(.leading, 16)
    }

    private func addressRow(label: String, text: Binding<String>, field: AddressField) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("", text: text)
                .accessibilityLabel(label)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedAddressField, equals: field)
        }
        .font(.body)
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
    }

    /// Tappable recipient suggestions (name + address) below the currently focused
    /// address field - see `updateSuggestions`. Tapping one takes over the address
    /// being typed and appends ", " so the next one can follow immediately.
    @ViewBuilder
    private var suggestionList: some View {
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(suggestions) { recipient in
                    if recipient.id != suggestions.first?.id { Divider().padding(.leading, 16) }
                    Button {
                        applySuggestion(recipient)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            if let name = recipient.name, !name.isEmpty {
                                Text(name)
                                    .foregroundStyle(.primary)
                                Text(recipient.email)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(recipient.email)
                                    .foregroundStyle(.primary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(Color(.secondarySystemBackground))
        }
    }

    private var attachmentList: some View {
        VStack(spacing: 8) {
            ForEach(attachments) { attachment in
                HStack(spacing: 10) {
                    Image(systemName: Self.symbol(forMediaType: attachment.type))
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(attachment.name)
                            .font(.subheadline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        attachments.removeAll { $0.id == attachment.id }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "\(attachment.name) entfernen"))
                    .disabled(isBusy)
                }
                .padding(10)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if let uploadProgress {
                ProgressView(value: uploadProgress) {
                    Text(String(localized: "Anhänge werden hochgeladen …"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
            }
            if loadingAttachments > 0 {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(String(localized: "Anhang wird geladen …"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(10)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private static func symbol(forMediaType mediaType: String) -> String {
        guard let type = UTType(mimeType: mediaType) else { return "doc.fill" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .pdf) { return "doc.richtext.fill" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        return "doc.fill"
    }

    // MARK: - Attachments

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        loadingAttachments += items.count
        for item in items {
            defer { loadingAttachments -= 1 }
            do {
                guard var data = try await item.loadTransferable(type: Data.self) else {
                    errorMessage = String(localized: "\(1) Anhänge konnten nicht geladen werden")
                    continue
                }
                var type = item.supportedContentTypes.first { $0.conforms(to: .image) || $0.conforms(to: .movie) }
                    ?? .data
                // HEIC is what the camera records, but plenty of recipients' mail
                // clients (and Windows) still can't show it - Mail converts it too.
                if type.conforms(to: .heic) || type.conforms(to: .heif),
                   let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.9) {
                    data = jpeg
                    type = .jpeg
                }
                photoCounter += 1
                let base = type.conforms(to: .movie)
                    ? String(localized: "Video \(photoCounter)") : String(localized: "Foto \(photoCounter)")
                let ext = type.preferredFilenameExtension.map { ".\($0)" } ?? ""
                let attachment = JMAPClient.OutgoingAttachment(
                    name: base + ext,
                    type: type.preferredMIMEType ?? "application/octet-stream",
                    size: data.count, content: .data(data)
                )
                if let message = attachmentLimitMessage(for: attachments + [attachment]) {
                    errorMessage = message
                    continue
                }
                attachments.append(attachment)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func addFiles(_ urls: [URL]) async {
        loadingAttachments += urls.count
        for url in urls {
            defer { loadingAttachments -= 1 }
            do {
                // Off the main actor - a large file would otherwise freeze Compose.
                let data = try await Task.detached {
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                    return try Data(contentsOf: url)
                }.value
                let attachment = JMAPClient.OutgoingAttachment(
                    name: url.lastPathComponent,
                    type: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream",
                    size: data.count, content: .data(data)
                )
                if let message = attachmentLimitMessage(for: attachments + [attachment]) {
                    errorMessage = message
                    continue
                }
                attachments.append(attachment)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Checks against the sending account's server limits (see AttachmentLimits) and
    /// returns what to tell the user, or nil if everything fits.
    private func attachmentLimitMessage(
        for candidates: [JMAPClient.OutgoingAttachment], signed: Bool = false
    ) -> String? {
        guard let limits = app.client(accountId: selectedAccountId)?.attachmentLimits else { return nil }
        // Forwarded blobs travel as bytes once the sender is another account - see
        // `OutgoingAttachment.resolved`.
        let crossesAccounts = selectedAccountId != initialAccountId
        let items = candidates.map { attachment in
            var needsUpload = crossesAccounts
            if case .data = attachment.content { needsUpload = true }
            return AttachmentLimits.Item(name: attachment.name, size: attachment.size, needsUpload: needsUpload)
        }
        guard let violation = limits.violation(for: items, signed: signed) else { return nil }
        func size(_ bytes: Int) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        }
        switch violation {
        case .fileTooLarge(let name, let limit):
            return String(localized: "„\(name)“ ist zu groß. Der Server nimmt höchstens \(size(limit)) pro Datei an.")
        case .totalTooLarge(let limit):
            return String(localized: "Die Anhänge sind zusammen zu groß. Der Server erlaubt höchstens \(size(limit)) pro E-Mail.")
        case .signedMessageTooLarge(let limit):
            return String(localized: "Signiert wäre die E-Mail mit diesen Anhängen zu groß. Der Server nimmt höchstens \(size(limit)) an.")
        }
    }

    /// Feeds a send's upload progress into `uploadProgress`. Nil when there is nothing
    /// worth a progress bar to upload, so a plain text mail shows none.
    private func uploadReporter(for mail: JMAPClient.OutgoingMail, signed: Bool) -> JMAPClient.UploadProgress? {
        let uploads = mail.attachments.contains { attachment in
            if case .data = attachment.content { return true }
            return signed
        }
        guard uploads else { return nil }
        uploadProgress = 0
        return { value in
            Task { @MainActor in
                // A report can arrive after the send already ended.
                if uploadProgress != nil { uploadProgress = value }
            }
        }
    }

    /// `mail` with its attachments in a form the sending account can use.
    private func resolvingAttachments(
        of mail: JMAPClient.OutgoingMail, sendingFrom accountId: String
    ) async throws -> JMAPClient.OutgoingMail {
        var mail = mail
        mail.attachments = try await JMAPClient.OutgoingAttachment.resolved(
            mail.attachments, sourceAccountId: initialAccountId,
            source: app.client(accountId: initialAccountId), sendingAccountId: accountId
        )
        return mail
    }

    /// The "From:" row. Switchable via menu when there are multiple accounts and/or aliases, as in iOS Mail.
    private var fromRow: some View {
        HStack {
            Text(String(localized: "Von:"))
                .foregroundStyle(.secondary)
            if identityOptions.count > 1 {
                Menu {
                    Picker(String(localized: "Von"), selection: Binding(
                        get: { selectedIdentityId ?? "" },
                        set: { newId in
                            guard let option = identityOptions.first(where: { $0.id == newId }) else { return }
                            selectedIdentityId = option.id
                            selectedAccountId = option.accountId
                        }
                    )) {
                        ForEach(identityOptions) { option in
                            Text(option.displayEmail).tag(option.id)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(currentFromEmail)
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(currentFromEmail)
            }
            Spacer()
            if app.smimeCert(accountId: selectedAccountId) != nil {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.blue)
                    .accessibilityLabel(String(localized: "Wird signiert gesendet"))
            }
        }
        .font(.body)
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
    }

    /// Loads all server-side identities (including aliases) for every account via JMAP
    /// Identity/get and initially selects the default identity matching the current account.
    private func loadIdentityOptions() async {
        var options: [IdentityOption] = []
        for session in app.accounts {
            if let list = try? await app.identities(accountId: session.id) {
                options.append(contentsOf: list.map { IdentityOption(accountId: session.id, identity: $0) })
            }
        }
        identityOptions = options
        refreshSuggestionsForFocusedField()
        guard selectedIdentityId == nil else { return }
        let ownEmail = app.email(accountId: selectedAccountId).lowercased()
        if let match = options.first(where: { $0.accountId == selectedAccountId && $0.displayEmail.lowercased() == ownEmail }) {
            selectedIdentityId = match.id
        } else if let first = options.first(where: { $0.accountId == selectedAccountId }) {
            selectedIdentityId = first.id
        }
        prefillRecipients()
    }

    private func resolveIdentity(accountId: String) async throws -> Identity {
        if let selectedIdentityId,
           let option = identityOptions.first(where: { $0.id == selectedIdentityId && $0.accountId == accountId }) {
            return option.identity
        }
        return try await app.identity(accountId: accountId)
    }

    // MARK: - Recipient Suggestions

    /// The account's own addresses (all accounts plus their server-side aliases) -
    /// filtered out of suggestions so composing doesn't offer to add yourself.
    private var ownAddresses: Set<String> {
        Set(identityOptions.map { $0.displayEmail.lowercased() } + app.accounts.map { $0.email.lowercased() })
    }

    private func binding(for field: AddressField) -> Binding<String> {
        switch field {
        case .to: return $to
        case .cc: return $cc
        case .bcc: return $bcc
        }
    }

    /// The fragment after the last "," or ";" - what's still being typed and thus
    /// what gets matched against `knownRecipients`.
    private func currentFragment(of text: String) -> String {
        let fragment: Substring
        if let lastDelimiter = AddressInput.lastDelimiter(in: text) {
            fragment = text[text.index(after: lastDelimiter)...]
        } else {
            fragment = text[...]
        }
        let trimmed = fragment.trimmingCharacters(in: .whitespaces)
        return trimmed
    }

    /// Queries `MailStore.knownRecipients` for the fragment currently being typed in
    /// `field` and, if still relevant when it resolves, publishes the results.
    /// Guarded by `suggestionsGeneration`/`focusedAddressField` so a slower, older
    /// query can't clobber a newer one or apply to a field that's no longer focused
    /// (SwiftUI fires `onChange` per keystroke with no built-in cancellation). Clears
    /// `suggestions` synchronously up front - otherwise, when focus moves straight
    /// from one address field to another that already has text, the previous field's
    /// stale list would flash under the newly focused one until the query resolves.
    private func updateSuggestions(for field: AddressField, text: String) {
        suggestionsGeneration += 1
        let generation = suggestionsGeneration
        suggestions = []
        let fragment = currentFragment(of: text)
        let accountId = selectedAccountId
        Task {
            let results = (try? await store.knownRecipients(account: accountId, query: fragment, limit: 5)) ?? []
            guard generation == suggestionsGeneration, focusedAddressField == field else { return }
            let ownAddresses = ownAddresses
            suggestions = results.filter { !ownAddresses.contains($0.email.lowercased()) }
        }
    }

    private func handleAddressFocusChange(_ field: AddressField?) {
        suggestionsGeneration += 1
        guard let field else {
            suggestions = []
            return
        }
        updateSuggestions(for: field, text: binding(for: field).wrappedValue)
    }

    private func refreshSuggestionsForFocusedField() {
        guard let field = focusedAddressField else { return }
        updateSuggestions(for: field, text: binding(for: field).wrappedValue)
    }

    private func applySuggestion(_ recipient: MailStore.KnownRecipient) {
        guard let field = focusedAddressField else { return }
        let target = binding(for: field)
        target.wrappedValue = Self.appending(recipient.email, to: target.wrappedValue)
        suggestionsGeneration += 1
        suggestions = []
    }

    /// Replaces the fragment currently being typed (after the last delimiter, or the
    /// whole string if there is none) with `address`, then appends ", " so the next
    /// address can be typed right away.
    private static func appending(_ address: String, to text: String) -> String {
        guard let lastDelimiter = AddressInput.lastDelimiter(in: text) else {
            return "\(address), "
        }
        return "\(text[...lastDelimiter]) \(address), "
    }

    // MARK: - Prefill for replies/forwards

    private func prefill() {
        guard !didPrefill else { return }
        didPrefill = true
        if let restored {
            restore(restored)
            return
        }
        newText = MailPreferences.initialBody(signature: signature)
        switch mode {
        case .new(let recipient):
            to = recipient ?? ""
            originalTo = to
        case .reply(let original, _):
            prefillRecipients()
            subject = Self.prefixed(original.subject, with: "Re:")
            quotedBlock = quoteHeader(original) + quoted(original)
        case .forward(let original):
            subject = Self.prefixed(original.subject, with: String(localized: "Wtl:"))
            var header = String(localized: "---------- Weitergeleitete Nachricht ----------\n")
            header += String(localized: "Von: \(original.fromDisplay)\n")
            if !original.toLine.isEmpty { header += String(localized: "An: \(original.toLine)\n") }
            header += String(localized: "Datum: \(MailDates.detailLabel(original.receivedAt))\n")
            header += String(localized: "Betreff: \(original.subjectDisplay)\n\n")
            quotedBlock = header + original.quotableText
            attachments = original.forwardedParts.compactMap { part in
                guard let blobId = part.blobId else { return nil }
                return JMAPClient.OutgoingAttachment(
                    name: part.name ?? String(localized: "Anhang"), type: part.type ?? "application/octet-stream",
                    size: part.size ?? 0, content: .blob(id: blobId)
                )
            }
            originalAttachmentIds = attachments.map(\.id)
        }
        originalNewText = newText
        originalSubject = subject
    }

    // MARK: - Keeping the content on the device

    private func restore(_ compose: RestoredCompose) {
        let draft = compose.draft
        to = draft.to
        cc = draft.cc
        bcc = draft.bcc
        subject = draft.subject
        newText = draft.newText
        quotedBlock = draft.quotedBlock
        showCcBcc = draft.showCcBcc
        attachments = compose.attachments
        originalTo = draft.originalTo
        originalCc = draft.originalCc
        originalSubject = draft.originalSubject
        originalNewText = draft.originalNewText
        originalAttachmentIds = draft.originalAttachmentIds
    }

    /// What a change of has to be saved.
    private var savedFields: [String] {
        [to, cc, bcc, subject, newText, selectedIdentityId ?? ""] + attachments.map(\.id.uuidString)
    }

    private var currentDraft: ComposeDraft {
        ComposeDraft(
            id: composerId, accountId: initialAccountId, senderAccountId: selectedAccountId,
            identityOptionId: selectedIdentityId, mode: mode.withoutBody,
            to: to, cc: cc, bcc: bcc, subject: subject, newText: newText, quotedBlock: quotedBlock,
            showCcBcc: showCcBcc,
            attachments: attachments.map { attachment in
                var blobId: String?
                if case .blob(let id) = attachment.content { blobId = id }
                return .init(
                    id: attachment.id, name: attachment.name, type: attachment.type,
                    size: attachment.size, blobId: blobId
                )
            },
            originalTo: originalTo, originalCc: originalCc, originalSubject: originalSubject,
            originalNewText: originalNewText, originalAttachmentIds: originalAttachmentIds,
            sending: outgoingSend.record
        )
    }

    /// While sending or saving, `persistAttempt` takes care of it: what the attempt has led
    /// to is only known to `outgoingSend` once it is over.
    private func saveOnDevice() {
        guard didPrefill, !isBusy else { return }
        if hasChanges {
            autosave.save(currentDraft, attachments: attachments)
        } else {
            autosave.clear(id: composerId)
        }
    }

    /// Before a request that sends or saves the mail goes out, see `OutgoingSend.Record`.
    private func persistAttempt() async {
        await autosave.save(currentDraft, attachments: attachments)?.value
    }

    /// Fills in whom a reply goes to. Runs a second time once the account's aliases are
    /// known, which "reply all" has to leave out too - unless the user has already
    /// changed the recipients or picked another sender.
    private func prefillRecipients() {
        guard case .reply(let original, let all) = mode, !isBusy, selectedAccountId == initialAccountId,
              to == originalTo, cc == originalCc else { return }
        var own = Set(identityOptions.filter { $0.accountId == initialAccountId }.map { $0.displayEmail.lowercased() })
        own.insert(app.email(accountId: initialAccountId).lowercased())
        let recipients = AddressInput.replyRecipients(to: original, all: all, own: own)
        to = recipients.to.joined(separator: ", ")
        cc = recipients.cc.joined(separator: ", ")
        originalTo = to
        originalCc = cc
        // Nobody should get a copy the sender can't see in the window.
        if !cc.isEmpty { showCcBcc = true }
    }

    private func quoteHeader(_ original: Email) -> String {
        let sender = original.from?.first
        let address = sender?.email.map { " <\($0)>" } ?? ""
        return String(localized: "Am \(MailDates.detailLabel(original.receivedAt)) schrieb \(sender?.displayName ?? String(localized: "Unbekannt"))\(address):\n\n")
    }

    private func quoted(_ original: Email) -> String {
        original.quotableText
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }
            .joined(separator: "\n")
    }

    private static func prefixed(_ subject: String?, with prefix: String) -> String {
        let base = subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let replyPrefixes = ["re:"]
        let forwardPrefixes = ["wtl:", "fw:", "fwd:"]
        let knownPrefixes = prefix.lowercased() == "re:" ? replyPrefixes : forwardPrefixes
        if knownPrefixes.contains(where: { base.lowercased().hasPrefix($0) }) { return base }
        return base.isEmpty ? prefix : "\(prefix) \(base)"
    }

    // MARK: - Sending

    private func handleCancel() {
        if hasChanges {
            showDiscardDialog = true
        } else {
            dismiss()
        }
    }

    private func outgoingMail() -> JMAPClient.OutgoingMail {
        var original: Email?
        if case .reply(let o, _) = mode { original = o }
        return JMAPClient.OutgoingMail(
            to: AddressInput.parse(to),
            cc: AddressInput.parse(cc),
            bcc: AddressInput.parse(bcc),
            subject: subject,
            body: composedBody,
            inReplyTo: original?.messageId,
            references: (original?.references ?? []) + (original?.messageId ?? []),
            attachments: attachments
        )
    }

    /// The sending account's client, or nil after telling the user that it is gone.
    private func sendingClient(accountId: String) -> JMAPClient? {
        if let client = app.client(accountId: accountId) { return client }
        errorMessage = String(localized: "Das Absenderkonto ist nicht mehr eingerichtet. Wähle einen anderen Absender.")
        return nil
    }

    private func discard() {
        Task { [autosave, composerId, outgoingSend] in
            await autosave.finish(id: composerId)
            await outgoingSend.discardCopies()
        }
        dismiss()
    }

    private func saveDraft() {
        // The account is fixed here: the sender can still be switched while this runs.
        let accountId = selectedAccountId
        guard let client = sendingClient(accountId: accountId) else { return }
        isSavingDraft = true
        errorMessage = nil
        Task {
            // Files still being read belong in the draft too.
            let loads = pendingAttachmentLoads
            for load in loads { await load.value }
            pendingAttachmentLoads.removeAll { load in loads.contains(load) }
            // One of them couldn't be read: closing now would hide that, and the draft
            // would silently lack the file.
            guard errorMessage == nil else {
                isSavingDraft = false
                return
            }
            do {
                if let message = attachmentLimitMessage(for: attachments) {
                    throw JMAPError.invalid(message)
                }
                let identity = try await resolveIdentity(accountId: accountId)
                guard let drafts = app.mailbox(role: "drafts", accountId: accountId) else {
                    throw JMAPError.invalid(String(localized: "Kein Entwürfe-Postfach auf dem Server gefunden."))
                }
                let composed = outgoingMail()
                let content = OutgoingSend.Content(
                    mail: composed, accountId: accountId, identity: identity,
                    isSigned: app.smimeCert(accountId: accountId) != nil
                )
                if try await outgoingSend.wasAlreadySent(content, persist: persistAttempt) {
                    playSendFeedback()
                } else {
                    try await outgoingSend.saveDraft(
                        content, through: client, draftsMailboxId: drafts.id, persist: persistAttempt
                    ) { messageId in
                        let mail = try await resolvingAttachments(of: composed, sendingFrom: accountId)
                        return try await client.saveDraft(
                            mail, identity: identity, draftsMailboxId: drafts.id, messageId: messageId,
                            progress: uploadReporter(for: mail, signed: false)
                        )
                    }
                }
                await autosave.finish(id: composerId)
                await app.refreshMailboxes()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isSavingDraft = false
            uploadProgress = nil
            saveOnDevice()
        }
    }

    private func send() {
        let accountId = selectedAccountId
        guard canSend, let client = sendingClient(accountId: accountId) else { return }
        let cert = app.smimeCert(accountId: accountId)
        if let message = attachmentLimitMessage(for: attachments, signed: cert != nil) {
            errorMessage = message
            return
        }
        let composed = outgoingMail()
        isSending = true
        Task {
            do {
                let identity = try await resolveIdentity(accountId: accountId)
                guard let drafts = app.mailbox(role: "drafts", accountId: accountId) else {
                    throw JMAPError.invalid(String(localized: "Kein Entwürfe-Postfach auf dem Server gefunden."))
                }
                guard let sent = app.mailbox(role: "sent", accountId: accountId) else {
                    throw JMAPError.invalid(String(localized: "Kein Gesendet-Postfach auf dem Server gefunden."))
                }
                let content = OutgoingSend.Content(
                    mail: composed, accountId: accountId, identity: identity, isSigned: cert != nil
                )
                try await outgoingSend.send(
                    content, through: client, draftsMailboxId: drafts.id, sentMailboxId: sent.id,
                    persist: persistAttempt
                ) { messageId in
                    let mail = try await resolvingAttachments(of: composed, sendingFrom: accountId)
                    let progress = uploadReporter(for: mail, signed: cert != nil)
                    if let cert {
                        return try await client.importSigned(
                            mail, identity: identity, cert: cert, draftsMailboxId: drafts.id, messageId: messageId,
                            progress: progress
                        )
                    }
                    return try await client.saveDraft(
                        mail, identity: identity, draftsMailboxId: drafts.id, messageId: messageId, progress: progress
                    )
                }
                await autosave.finish(id: composerId)
                playSendFeedback()
                await app.refreshMailboxes()
                isSending = false
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isSending = false
            }
            uploadProgress = nil
            saveOnDevice()
        }
    }

    /// Mirrors Mail's confirmation after a server-confirmed submission. All user-facing
    /// compose modes converge here, including signed sends, while drafts and failed sends
    /// deliberately skip feedback.
    private func playSendFeedback() {
        AudioServicesPlaySystemSound(Self.mailSentSoundID)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}
