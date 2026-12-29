import SwiftUI

struct SenderAvatar: View {
    let email: Email
    var size: CGFloat = 44

    @AppStorage(MailPreferences.hideAvatarsKey, store: MailPreferences.store)
    private var hideAvatars = false

    var body: some View {
        if hideAvatars {
            // A defensive fallback, not the primary mechanism: `EmptyView` still
            // occupies a child slot, so an enclosing `HStack` still reserves its
            // `spacing` on both sides of it - every current call site instead
            // checks `MailPreferences.hideAvatarsKey` itself and omits this view
            // from its `HStack` entirely, the way Mail's own "Show Contact Photos"
            // toggle actually closes up the row rather than leaving a blank gap.
            // This only guards a future call site that forgets to do the same.
            EmptyView()
        } else {
            avatar
        }
    }

    private var avatar: some View {
        // Resolved once: this sits on the message list's scroll path, and the
        // lookup parses and splits the address every time it is called.
        let brand = email.senderBrand

        return Circle()
            .fill(background(brand))
            .frame(width: size, height: size)
            .overlay { mark(brand) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(brand?.name ?? "")
            // The initials only repeat the sender name standing right next to
            // them, so they stay decorative. A brand name is derived from the
            // address instead, which no call site speaks otherwise - both the
            // list row and the detail header show `displayName`, so a mail
            // titled "Bestellbestätigung" from amazon.de says "Amazon" nowhere.
            .accessibilityHidden(brand == nil)
    }

    /// Flat, deliberately: the glyph colour is chosen from this exact value, and
    /// a gradient would lighten the top of the circle out from under that
    /// calculation - four brands sit within 0.15 of the 3:1 contrast bar. The
    /// unbranded avatar keeps the grey gradient it has always had.
    private func background(_ brand: SenderBrand?) -> AnyShapeStyle {
        guard let brand else {
            return AnyShapeStyle(
                LinearGradient(
                    colors: [Color(.systemGray2), Color(.systemGray)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        return AnyShapeStyle(brand.fill)
    }

    @ViewBuilder
    private func mark(_ brand: SenderBrand?) -> some View {
        if let brand {
            Image(systemName: brand.symbol)
                .font(.system(size: size * 0.42, weight: .medium))
                .foregroundStyle(brand.foreground)
        } else {
            Text(email.initials)
                .font(.system(size: size * 0.4, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }
}
