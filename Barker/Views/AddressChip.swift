import SwiftUI

/// A single participant address (sender, "An", or "Kopie") rendered as plain text that
/// a long press turns into a menu - the preview shows display name plus raw address, the
/// menu offers copying the address, searching for it, and starting a new mail to it.
/// A plain tap does nothing; there is nowhere for it to navigate to here (#9).
struct AddressChip: View {
    let address: EmailAddress
    var font: Font = .body
    var color: Color = .secondary

    /// Nil hides "Suchen nach …" - the message list a search would land on isn't always
    /// the one on screen (a reminder-notification deep link shows a standalone model no
    /// list displays), so the action is omitted there rather than searching into nothing.
    var onSearch: ((String) -> Void)?
    var onCompose: (String) -> Void = { _ in }

    private var rawAddress: String? {
        guard let email = address.email?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty else { return nil }
        return email
    }

    var body: some View {
        let text = Text(address.displayName)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)

        if let rawAddress {
            text
                .contextMenu {
                    Button {
                        UIPasteboard.general.string = rawAddress
                    } label: {
                        Label(String(localized: "Adresse kopieren"), systemImage: "doc.on.doc")
                    }
                    if let onSearch {
                        Button {
                            onSearch(rawAddress)
                        } label: {
                            Label(String(localized: "Suchen nach \(rawAddress)"), systemImage: "magnifyingglass")
                        }
                    }
                    Button {
                        onCompose(rawAddress)
                    } label: {
                        Label(String(localized: "Neue E-Mail an \(rawAddress)"), systemImage: "square.and.pencil")
                    }
                } preview: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(address.displayName)
                            .font(.headline)
                        if rawAddress != address.displayName {
                            Text(rawAddress)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding()
                }
        } else {
            text
        }
    }
}
