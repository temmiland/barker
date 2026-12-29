import SwiftUI

struct MessageContextPreview: View {
    let app: AppState
    let email: Email
    let accountId: String

    @State private var detail: Email?
    @State private var resolvedHTML: String?
    @State private var webHeight: CGFloat = 60
    @State private var htmlIsExpanded = false
    @State private var htmlCanExpand = false
    @State private var isLoading = true
    @AppStorage(MailPreferences.colorModeKey, store: MailPreferences.store) private var htmlColorMode: HTMLColorMode = .automatic
    @AppStorage(MailPreferences.exceptionSendersKey, store: MailPreferences.store) private var exceptionSendersRaw = ""
    /// Checked here too, not just inside `SenderAvatar` itself, so hiding it
    /// actually closes up the header `HStack`'s `spacing` instead of leaving it
    /// reserved around a zero-size view (#87 follow-up).
    @AppStorage(MailPreferences.hideAvatarsKey, store: MailPreferences.store) private var hideAvatars = false

    private var effectiveColorMode: HTMLColorMode {
        guard htmlColorMode == .invertedWithExceptions else { return htmlColorMode }
        let exceptionSenders = Set(MailPreferences.senderExceptions(exceptionSendersRaw))
        let sender = (detail ?? email).from?.first?.email?
            .trimmingCharacters(in: .whitespaces).lowercased()
        return sender.map(exceptionSenders.contains) == true ? .original : .inverted
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(email.subjectDisplay)
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(alignment: .top, spacing: 12) {
                    if !hideAvatars {
                        SenderAvatar(email: email)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(email.fromDisplay)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                        if !email.toLine.isEmpty {
                            Text(String(localized: "An: \(email.toLine)"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(MailDates.listLabel(email.receivedAt))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Divider()

                if let html = resolvedHTML ?? detail?.bestHTML {
                    HTMLMessageView(
                        html: html, height: $webHeight, isExpanded: $htmlIsExpanded,
                        canExpand: $htmlCanExpand, colorMode: effectiveColorMode,
                        allowsRemoteContent: false
                    )
                        .frame(height: webHeight)
                } else if let text = detail?.bestText {
                    QuoteFormattedText(text)
                } else if let preview = email.previewDisplay {
                    Text(preview)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                } else {
                    ContentUnavailableView(String(localized: "Keine Vorschau verfügbar"), systemImage: "doc.plaintext")
                }
            }
            .padding(16)
        }
        .frame(width: 340, height: 420)
        .background(Color(.systemBackground))
        .task(id: email.id) {
            await loadBody()
        }
    }

    private func loadBody() async {
        isLoading = true
        resolvedHTML = nil
        defer { isLoading = false }
        let client = app.client(accountId: accountId)
        detail = try? await SyncEngine.shared.body(
            client: client,
            accountId: accountId,
            emailId: email.id
        )
        if let detail, let html = detail.bestHTML, let client {
            resolvedHTML = await CIDImageResolver.resolve(
                html: html, email: detail, client: client, limits: .app
            ).html
        }
    }
}
