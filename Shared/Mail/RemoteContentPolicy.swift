import Foundation

/// Keeps a mail's HTML from contacting other servers just by being displayed. A remote
/// image (often an invisible tracking pixel) tells the sender when a mail was opened and
/// from which IP address.
///
/// The blocking is done by WebKit through a Content Security Policy, not by searching the
/// HTML for addresses: a policy also covers CSS backgrounds, `@import`, fonts, `srcset`,
/// media and every way to disguise a URL. Images carried by the mail itself still show,
/// since `CIDImageResolver` turns them into `data:` URIs.
enum RemoteContentPolicy {
    /// Has to come before anything from the mail. A policy in the mail's own HTML can only
    /// tighten this one, and once DNS prefetching is off, a later tag can't turn it back on.
    static let blockingMetaTags = """
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; \
        img-src data:; media-src data:; font-src data:; style-src 'unsafe-inline'">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        """

    /// For documents with remote content allowed that end up where scripts can't be switched
    /// off through a `WKWebViewConfiguration`, i.e. in print. `blockingMetaTags` covers
    /// scripts already.
    static let scriptBlockingMetaTag = """
        <meta http-equiv="Content-Security-Policy" content="script-src 'none'; object-src 'none'; frame-src 'none'">
        """

    /// Makes elements do nothing that the policy doesn't fully cover. It blocks what a
    /// `<link>` loads, but not the connection `rel="preconnect"` or `rel="dns-prefetch"`
    /// opens. The document in a frame's `srcdoc` can hold such a link too, in a spelling
    /// (`&lt;link`) that isn't recognized here, so frames lose that attribute.
    static func disableConnectingElements(_ html: String) -> String {
        replace(#"<link(?=[\s/>])"#, in: html, with: "<param")
            .replacingOccurrences(of: #"srcdoc(?=\s*+=)"#, with: "data-srcdoc", options: [.regularExpression, .caseInsensitive])
    }

    /// Makes the mail's own `<meta>` elements do nothing, above all
    /// `http-equiv="refresh"`: the policy doesn't cover navigation.
    static func disableMetaElements(_ html: String) -> String {
        replace(#"<meta(?=[\s/>])"#, in: html, with: "<param")
    }

    /// `<param>` has no function outside of `<object>`, shows nothing and needs no closing
    /// tag, just like the elements it stands in for.
    private static func replace(_ tag: String, in html: String, with replacement: String) -> String {
        html.replacingOccurrences(of: tag, with: replacement, options: [.regularExpression, .caseInsensitive])
    }

    /// A mail as a document of its own, for places that show it without a wrapper.
    static func blockingDocument(_ html: String) -> String {
        "<!doctype html>\n" + blockingMetaTags + disableConnectingElements(html)
    }

    private static let remoteReferencePattern: NSRegularExpression? = {
        let remote = #"(?:https?:)?//"#
        let quote = #"(?:["']|&quot;|&#39;|&apos;)?+"#
        // Runs on whatever the sender wrote: `*+` and leaving out `<` keep the search from
        // starting over at every tag or space, which takes minutes for a mail made for that.
        return try? NSRegularExpression(pattern: [
            #"(?<![\w-])(?:src|srcset|background|poster)\s*+=\s*+["']?+\s*+"# + remote,
            #"<image\b[^<>]*\bhref\s*+=\s*+["']?+\s*+"# + remote,
            #"<link\b(?=[^<>]*\bstylesheet\b)[^<>]*\bhref\s*+=\s*+["']?+\s*+"# + remote,
            #"<base\b[^<>]*\bhref\s*+=\s*+["']?+\s*+"# + remote,
            #"\burl\(\s*+"# + quote + #"\s*+"# + remote,
            #"@import\s++"# + quote + #"\s*+"# + remote,
        ].joined(separator: "|"), options: [.caseInsensitive])
    }()

    /// Whether to offer loading remote content for this mail. Only decides about the
    /// button: a reference this misses is still blocked.
    static func hasRemoteContent(_ html: String) -> Bool {
        guard let remoteReferencePattern else { return true }
        let range = NSRange(html.startIndex..., in: html)
        return remoteReferencePattern.firstMatch(in: html, range: range) != nil
    }
}
