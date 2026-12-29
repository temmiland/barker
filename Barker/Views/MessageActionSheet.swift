import SwiftUI

struct MessageActionSheet: View {
    enum Action {
        case reply
        case replyAll
        case forward
        case delete
        case toggleFlag
        case toggleSeen
        case reminder
        case move
        case moveToJunk
        case archive
        case print
    }

    @Environment(\.dismiss) private var dismiss

    /// Whether `SenderAvatar` is hidden - checked here too, not just inside
    /// `SenderAvatar` itself, so hiding it actually closes up this `HStack`'s
    /// `spacing` instead of leaving it reserved around a zero-size view (#87
    /// follow-up).
    @AppStorage(MailPreferences.hideAvatarsKey, store: MailPreferences.store)
    private var hideAvatars = false

    let email: Email
    let reminderDate: Date?
    let showsMoveToJunk: Bool
    let showsArchive: Bool
    let onAction: (Action) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                header
                primaryActions
                statusActions
                reminderActions
                mailboxActions
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 28)
        }
    }

    private var reminderActions: some View {
        actionGroup {
            actionRow(
                reminderDate == nil ? String(localized: "Erinnerung erstellen") : String(localized: "Erinnerung bearbeiten"),
                systemImage: reminderDate == nil ? "bell" : "bell.fill",
                action: .reminder
            )
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            if !hideAvatars {
                SenderAvatar(email: email, size: 44)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(email.fromDisplay)
                    .font(.headline)
                    .lineLimit(1)
                Text(email.subjectDisplay)
                    .font(.subheadline)
                    .lineLimit(1)
                if let preview = email.previewDisplay {
                    Text(preview)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .accessibilityLabel(String(localized: "Schließen"))
        }
        .padding(.horizontal, 4)
    }

    private var primaryActions: some View {
        Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                primaryAction(String(localized: "Antworten"), systemImage: "arrowshape.turn.up.left.fill", action: .reply)
                primaryAction(String(localized: "Allen antworten"), systemImage: "arrowshape.turn.up.left.2.fill", action: .replyAll)
            }
            GridRow {
                primaryAction(String(localized: "Weiterleiten"), systemImage: "arrowshape.turn.up.right.fill", action: .forward)
                primaryAction(String(localized: "Löschen"), systemImage: "trash", role: .destructive, action: .delete)
            }
        }
    }

    private var statusActions: some View {
        actionGroup {
            actionRow(
                email.isFlagged ? String(localized: "Markierung entfernen") : String(localized: "Markieren"),
                systemImage: email.isFlagged ? "flag.slash" : "flag",
                action: .toggleFlag
            )
            Divider().padding(.leading, 52)
            actionRow(
                email.isUnread ? String(localized: "Als gelesen markieren") : String(localized: "Als ungelesen markieren"),
                systemImage: email.isUnread ? "envelope.open" : "envelope.badge",
                action: .toggleSeen
            )
            Divider().padding(.leading, 52)
            actionRow(String(localized: "Drucken"), systemImage: "printer", action: .print)
        }
    }

    private var mailboxActions: some View {
        actionGroup {
            actionRow(String(localized: "E-Mail bewegen …"), systemImage: "folder", action: .move)
            if showsMoveToJunk {
                Divider().padding(.leading, 52)
                actionRow(String(localized: "In „Werbung“ bewegen"), systemImage: "xmark.bin", action: .moveToJunk)
            }
            if showsArchive {
                Divider().padding(.leading, 52)
                actionRow(String(localized: "E-Mail archivieren"), systemImage: "archivebox", action: .archive)
            }
        }
    }

    private func primaryAction(
        _ title: String,
        systemImage: String,
        role: ButtonRole? = nil,
        action: Action
    ) -> some View {
        Button(role: role) {
            onAction(action)
        } label: {
            VStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .frame(height: 24)
                Text(title)
                    .font(.subheadline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 68)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(role == .destructive ? Color.red : Color.primary)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func actionRow(_ title: String, systemImage: String, action: Action) -> some View {
        Button {
            onAction(action)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.body)
                    .frame(width: 24)
                Text(title)
                Spacer()
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func actionGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
