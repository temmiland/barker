import SwiftUI

/// Filter sheet like in iOS Mail: Include / Addressed / extra toggles.
struct FilterSheet: View {
    @ObservedObject var model: MessageListModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section(String(localized: "Einschließlich")) {
                    checkRow(title: String(localized: "Ungelesen"), isOn: $model.criteria.unread) {
                        Image(systemName: "envelope.badge.fill")
                            .foregroundStyle(.blue)
                    }
                    checkRow(title: String(localized: "Markiert"), isOn: $model.criteria.flagged) {
                        Image(systemName: "flag.fill")
                            .foregroundStyle(.orange)
                    }
                }

                Section(String(localized: "Adressiert")) {
                    checkRow(title: String(localized: "An: Mich"), isOn: $model.criteria.toMe) {
                        badge(String(localized: "AN"))
                    }
                    checkRow(title: String(localized: "Kopie: An mich"), isOn: $model.criteria.ccMe) {
                        badge(String(localized: "Kopie"))
                    }
                }

                Section {
                    Toggle(isOn: $model.criteria.onlyAttachments) {
                        iconLabel(String(localized: "Nur E‑Mails mit Anhängen")) {
                            Image(systemName: "paperclip")
                                .foregroundStyle(.blue)
                        }
                    }
                    Toggle(isOn: .constant(false)) {
                        iconLabel(String(localized: "Nur von VIP")) {
                            Image(systemName: "star.fill")
                                .foregroundStyle(.blue)
                        }
                    }
                    .disabled(true)
                    Toggle(isOn: $model.criteria.onlyToday) {
                        iconLabel(String(localized: "Nur heute gesendete E‑Mails")) {
                            Image(systemName: "calendar")
                                .foregroundStyle(.blue)
                        }
                    }
                } footer: {
                    Text(String(localized: "„Nur von VIP“ folgt, sobald es VIPs in Barker gibt."))
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(String(localized: "Filter"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .tint(.blue)
                    .accessibilityLabel(String(localized: "Fertig"))
                }
            }
        }
        .tint(.blue)
    }

    // MARK: - Building blocks

    private func checkRow(
        title: String,
        isOn: Binding<Bool>,
        @ViewBuilder icon: () -> some View
    ) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 12) {
                icon()
                    .frame(width: 40, alignment: .leading)
                Text(title)
                    .foregroundStyle(Color.primary)
                Spacer()
                if isOn.wrappedValue {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(.blue)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    private func iconLabel(_ title: String, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 12) {
            icon()
                .frame(width: 40, alignment: .leading)
            Text(title)
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.secondary, lineWidth: 1)
            )
    }
}
