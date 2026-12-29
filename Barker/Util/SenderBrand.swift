import SwiftUI
import UIKit

/// A locally known sender brand: everything `SenderAvatar` needs to draw a
/// recognisable mark instead of two initials.
///
/// Deliberately *not* derived from the sender's site at runtime. Fetching a
/// favicon (or asking a logo service) would tell the sender - and whatever CDN
/// sits in front of them - exactly when their mail was read, which is the
/// tracking-pixel problem a mail client exists to avoid, and it would put
/// network I/O into every row of the message list. The mapping ships with the
/// app instead.
struct SenderBrand {
    let name: String
    /// SF Symbol: vector, themeable, no asset catalogue to maintain and no
    /// question about redrawing someone's registered logo.
    let symbol: String
    /// The circle behind the glyph. This carries most of the recognition - a
    /// grey parcel says "some shipment", an orange one says "Amazon".
    let fill: Color
    /// White or near-black, whichever stands off `fill`. Derived from the fill
    /// rather than hand-written per brand, so the two cannot drift apart.
    let foreground: Color
}

extension Email {
    /// The sender's brand, or nil to keep the neutral initials avatar.
    var senderBrand: SenderBrand? { SenderBrands.brand(for: from?.first?.email) }
}

/// The bundled domain -> brand table.
enum SenderBrands {

    // MARK: - Lookup

    static func brand(for address: String?) -> SenderBrand? {
        guard var labels = hostLabels(of: address) else { return nil }
        // Match on label boundaries only, longest suffix first:
        //   mail.amazon.de       -> amazon.de  (a real subdomain of the brand)
        //   notamazon.de         -> no match   (never a substring match)
        //   amazon.de.geizhh.com -> no match   (brand is not the registrable tail)
        // A brand mark reads as a trust signal, so a lookalike domain must not be
        // able to borrow one: when in doubt this returns nil and we show initials.
        while labels.count > 1 {
            if let brand = byDomain[labels.joined(separator: ".")] { return brand }
            labels.removeFirst()
        }
        return nil
    }

    /// The address' host, lowercased and split into its labels - or nil when it
    /// isn't a plain hostname.
    ///
    /// The labels are validated, not just split. A `From` header is entirely
    /// attacker-controlled and nothing ever checks it against DNS, so without
    /// this `noreply@.amazon.de` and `noreply@amazon..de` would both collapse to
    /// `amazon.de` - `split` drops empty components by default - and hand a
    /// phishing mail the genuine Amazon mark.
    private static func hostLabels(of address: String?) -> [Substring]? {
        guard let address, let at = address.lastIndex(of: "@") else { return nil }
        var host = address[address.index(after: at)...].lowercased()
        // A fully qualified name may carry the single trailing root dot.
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, labels.allSatisfy(isHostLabel) else { return nil }
        return labels
    }

    /// ASCII letters, digits and hyphens. Rejects empty labels, stray whitespace
    /// and the Cyrillic lookalikes that would otherwise reach the table.
    private static func isHostLabel(_ label: Substring) -> Bool {
        !label.isEmpty && label.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
        }
    }

    private static let byDomain: [String: SenderBrand] = {
        var result: [String: SenderBrand] = [:]
        for (domains, brand) in catalogue {
            for domain in domains { result[domain] = brand }
        }
        return result
    }()

    // MARK: - Catalogue

    /// Colours are the brands' own public colours. Bright ones (Amazon orange,
    /// DHL yellow) keep their colour and get a dark glyph automatically, see
    /// `glyph(on:)` - no entry ever specifies a glyph colour.
    ///
    /// A `dark:` value is given where the primary colour would otherwise sit too
    /// close to the dark list background (#1C1C1E) to read as a disc at all; it
    /// is a lighter tone from the same brand's palette, never a different hue.
    /// The floor is ~1.5:1, which is where the brightest brands already sit
    /// against white in light mode anyway (DHL yellow is 1.51) - asking for more
    /// would mean repainting brands rather than showing them.
    ///
    /// Consumer mailbox domains are **deliberately absent**: gmail.com,
    /// googlemail.com, outlook.com, hotmail.com, live.com, icloud.com, me.com,
    /// yahoo.com, gmx.de, web.de, t-online.de, proton.me. Mail from those comes
    /// from a person, not from the provider - stamping a Google or Microsoft
    /// logo on a friend's mail would be actively misleading, and worse than the
    /// initials it replaces. The corporate domains (google.com, microsoft.com,
    /// apple.com, telekom.de) are branded, because those really are the sender.
    private static let catalogue: [([String], SenderBrand)] = [

        // Retail
        (["amazon.de", "amazon.com", "amazon.co.uk", "amazon.fr", "amazon.it", "amazon.es"],
         make("Amazon", "shippingbox.fill", 0xFF_9900)),
        (["ebay.de", "ebay.com"], make("eBay", "tag.fill", 0xE5_3238)),
        (["otto.de"], make("Otto", "bag.fill", 0xD4_021D)),
        (["zalando.de", "zalando.com"], make("Zalando", "tshirt.fill", 0xFF_6900)),
        (["ikea.com", "ikea.de"], make("IKEA", "chair.fill", 0x00_58A3)),
        (["mediamarkt.de"], make("MediaMarkt", "tv.fill", 0xDF_0000)),
        (["saturn.de"], make("Saturn", "tv.fill", 0xEB_690B)),
        (["lidl.de"], make("Lidl", "cart.fill", 0x00_50AA)),
        (["etsy.com"], make("Etsy", "bag.fill", 0xF5_6400)),
        (["aliexpress.com"], make("AliExpress", "bag.fill", 0xE6_2E04)),

        // Shipping
        (["dhl.de", "dhl.com"], make("DHL", "shippingbox.fill", 0xFF_CC00)),
        (["deutschepost.de"], make("Deutsche Post", "envelope.fill", 0xFF_CC00)),
        (["dpd.de", "dpd.com"], make("DPD", "shippingbox.fill", 0xDC_0032)),
        (["ups.com"], make("UPS", "shippingbox.fill", 0x35_1C15, dark: 0x5C_3A28)),
        (["fedex.com"], make("FedEx", "shippingbox.fill", 0x4D_148C, dark: 0x7C_4DBE)),

        // Payment and banking
        (["paypal.com", "paypal.de"], make("PayPal", "creditcard.fill", 0x00_3087, dark: 0x00_70BA)),
        (["klarna.com", "klarna.de"], make("Klarna", "creditcard.fill", 0xFF_B3C7)),
        (["stripe.com"], make("Stripe", "creditcard.fill", 0x63_5BFF)),
        (["visa.com"], make("Visa", "creditcard.fill", 0x1A_1F71, dark: 0x2D_34A8)),
        (["mastercard.com"], make("Mastercard", "creditcard.fill", 0xEB_001B)),
        (["sparkasse.de"], make("Sparkasse", "building.columns.fill", 0xFF_0000)),
        (["ing.de"], make("ING", "building.columns.fill", 0xFF_6200)),

        // Travel
        (["lufthansa.com"], make("Lufthansa", "airplane", 0x05_164D, dark: 0x1C_3480)),
        (["bahn.de"], make("Deutsche Bahn", "tram.fill", 0xEC_0016)),
        (["flixbus.de", "flixbus.com"], make("FlixBus", "bus.fill", 0x73_D700)),
        (["booking.com"], make("Booking.com", "bed.double.fill", 0x00_3580, dark: 0x0A_57B8)),
        (["airbnb.com", "airbnb.de"], make("Airbnb", "house.fill", 0xFF_5A5F)),

        // Telecommunications and hosting
        (["telekom.de"], make("Telekom", "antenna.radiowaves.left.and.right", 0xE2_0074)),
        (["vodafone.de"], make("Vodafone", "antenna.radiowaves.left.and.right", 0xE6_0000)),
        (["o2online.de"], make("o2", "antenna.radiowaves.left.and.right", 0x00_19A5, dark: 0x2E_4BD8)),
        (["ionos.de", "ionos.com"], make("IONOS", "server.rack", 0x00_3D8F, dark: 0x15_60BD)),

        // Technology
        (["apple.com"], make("Apple", "app.fill", 0x1D_1D1F, dark: 0x51_5154)),
        (["google.com"], make("Google", "magnifyingglass", 0x42_85F4)),
        (["microsoft.com"], make("Microsoft", "square.grid.2x2.fill", 0x00_67B8)),
        (["github.com"], make("GitHub", "chevron.left.forwardslash.chevron.right",
                              0x24_292F, dark: 0x57_606A)),
        (["gitlab.com"], make("GitLab", "chevron.left.forwardslash.chevron.right", 0xFC_6D26)),
        (["dropbox.com"], make("Dropbox", "cloud.fill", 0x00_61FF)),
        (["notion.so", "notion.com"], make("Notion", "note.text", 0x19_1919, dark: 0x4D_4D4D)),
        (["figma.com"], make("Figma", "paintbrush.pointed.fill", 0xF2_4E1E)),
        (["slack.com"], make("Slack", "number", 0x4A_154B, dark: 0x6E_2470)),
        (["zoom.us"], make("Zoom", "video.fill", 0x2D_8CFF)),
        (["adobe.com"], make("Adobe", "doc.richtext.fill", 0xFA_0F00)),
        (["openai.com", "chatgpt.com"], make("OpenAI", "sparkles", 0x20_2123, dark: 0x56_5869)),
        (["anthropic.com", "claude.ai"], make("Anthropic", "sparkles", 0xD9_7757)),

        // Media and entertainment
        (["netflix.com"], make("Netflix", "play.rectangle.fill", 0xE5_0914)),
        (["spotify.com"], make("Spotify", "music.note", 0x1D_B954)),
        (["youtube.com"], make("YouTube", "play.rectangle.fill", 0xFF_0000)),
        (["disneyplus.com"], make("Disney+", "play.rectangle.fill", 0x11_3CCF)),
        (["twitch.tv"], make("Twitch", "video.fill", 0x91_46FF)),
        (["steampowered.com", "steamcommunity.com"],
         make("Steam", "gamecontroller.fill", 0x1B_2838, dark: 0x3C_5069)),
        (["playstation.com"], make("PlayStation", "gamecontroller.fill", 0x00_70D1)),
        (["nintendo.com", "nintendo.de"], make("Nintendo", "gamecontroller.fill", 0xE6_0012)),

        // Social
        (["linkedin.com"], make("LinkedIn", "person.2.fill", 0x0A_66C2)),
        (["facebook.com", "facebookmail.com"], make("Facebook", "person.2.fill", 0x18_77F2)),
        (["instagram.com"], make("Instagram", "camera.fill", 0xC1_3584)),
        (["whatsapp.com"], make("WhatsApp", "message.fill", 0x25_D366)),
        (["reddit.com", "redditmail.com"],
         make("Reddit", "bubble.left.and.bubble.right.fill", 0xFF_4500)),
        (["discord.com", "discordapp.com"], make("Discord", "message.fill", 0x58_65F2)),
        (["x.com", "twitter.com"], make("X", "bubble.left.fill", 0x14_171A, dark: 0x53_6471)),

        // Everyday services
        (["uber.com"], make("Uber", "car.fill", 0x1F_1F1F, dark: 0x54_5454)),
        (["lieferando.de"], make("Lieferando", "fork.knife", 0xFF_8000)),
    ]

    // MARK: - Colours

    /// Builds a brand and derives its glyph colour from the fill's luminance,
    /// separately for light and dark mode.
    private static func make(
        _ name: String, _ symbol: String, _ light: UInt32, dark: UInt32? = nil
    ) -> SenderBrand {
        let darkFill = dark ?? light
        return SenderBrand(
            name: name,
            symbol: symbol,
            fill: dynamic(light: light, dark: darkFill),
            foreground: dynamic(light: glyph(on: light), dark: glyph(on: darkFill))
        )
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        guard light != dark else { return Color(UIColor(rgb: light)) }
        return Color(UIColor { traits in
            UIColor(rgb: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    /// White for as long as it clears WCAG's 3:1 bar for non-text content,
    /// otherwise near-black. Bright brand colours end up with the dark glyph,
    /// which is also how those brands draw their own marks.
    private static func glyph(on fill: UInt32) -> UInt32 {
        (1.05 / (luminance(fill) + 0.05)) >= 3 ? 0xFF_FFFF : 0x1C_1C1E
    }

    /// WCAG relative luminance of an 0xRRGGBB value.
    private static func luminance(_ rgb: UInt32) -> Double {
        let channels = [16, 8, 0].map { shift -> Double in
            let value = Double((rgb >> UInt32(shift)) & 0xFF) / 255
            return value <= 0.040_45 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
    }
}

private extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}
