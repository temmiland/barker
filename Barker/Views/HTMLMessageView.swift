import SwiftUI
import WebKit

/// User preference (see the message detail view's overflow menu) for how a mail's colors are
/// handled in dark mode. Filter-based inversion distorts saturated colors (confirmed on a real
/// mail: a bright yellow button came out as muddy dark brown), so `.automatic` only inverts
/// mails without that risk (see `HTMLMessageView.isComplexHTML`) and shows the rest in their
/// real colors, like Apple Mail's reading pane.
enum HTMLColorMode: String, CaseIterable, Identifiable {
    case inverted
    case invertedWithExceptions
    case automatic
    case original

    var id: String { rawValue }

    var label: String {
        switch self {
        case .inverted: return String(localized: "Immer angepasst (invertiert)")
        case .invertedWithExceptions: return String(localized: "Invertiert, außer für gewählte Absender")
        case .automatic: return String(localized: "Automatisch")
        case .original: return String(localized: "Immer Original-Farben")
        }
    }
}

/// Renders an email's HTML body in a non-scrolling WKWebView, whose height
/// is reported back to SwiftUI (like the message view in Mail).
struct HTMLMessageView: UIViewRepresentable {
    let html: String
    @Binding var height: CGFloat
    /// Whether content wider than the viewport is shown at natural size with horizontal
    /// scrolling (`true`) or shrunk to fit the full width with no scrolling (`false`, the
    /// default). Ignored when the content doesn't actually overflow.
    @Binding var isExpanded: Bool
    /// Set by the Coordinator after each measurement - whether this mail's content is
    /// actually wider than the viewport, i.e. whether the expand toggle is relevant at all.
    @Binding var canExpand: Bool
    let colorMode: HTMLColorMode
    /// Whether the mail may load images and other content from the web - see
    /// `RemoteContentPolicy`.
    let allowsRemoteContent: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    /// Resolves `colorMode` against the current system appearance and, for `.automatic`,
    /// this specific mail's complexity - the actual invert-vs-not decision every other part of
    /// this view acts on. `.invertedWithExceptions` is a meta-mode the message detail view
    /// always resolves down to `.inverted`/`.original` per mail before it reaches here (this
    /// view has no notion of "sender") - falls back to `.inverted`'s behavior just so the
    /// switch stays exhaustive, but that branch should never actually run.
    private func shouldInvert(systemDark: Bool) -> Bool {
        guard systemDark else { return false }
        switch colorMode {
        case .automatic: return !Self.isComplexHTML(html)
        case .original: return false
        case .inverted, .invertedWithExceptions: return true
        }
    }

    /// Mail HTML is written by whoever sent the mail, so its own scripts never run. The
    /// layout measurement further down is the app's own script (`evaluateJavaScript`),
    /// which `allowsContentJavaScript` deliberately leaves working.
    static func makeConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.dataDetectorTypes = [.link, .phoneNumber]
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        return configuration
    }

    enum NavigationDecision: Equatable {
        case allow
        case cancel
        case openExternally(URL)
    }

    /// Which navigations a mail may cause. The document this view loads itself
    /// (`loadHTMLString` without a base URL, i.e. `about:blank`), jumps to anchors inside
    /// it and inline `data:` frames stay; a tapped link leaves for the system, like in
    /// Mail. Anything else - a meta refresh, a submitted form, a frame pointing at a web
    /// page - would put a page of the sender's choosing into Barker's own reading pane,
    /// looking like the mail itself, so it is refused.
    static func navigationDecision(
        url: URL?, navigationType: WKNavigationType, isMainFrame: Bool
    ) -> NavigationDecision {
        let scheme = url?.scheme?.lowercased()
        if scheme == "about" { return .allow }
        if navigationType == .linkActivated, let url { return .openExternally(url) }
        if scheme == "data", !isMainFrame { return .allow }
        return .cancel
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: Self.makeConfiguration())
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.isOpaque = true
        // Forces `@media (prefers-color-scheme: dark)` to never match inside the mail's own
        // CSS - belt-and-suspenders alongside `stripDarkModeMediaQueries` below, which does
        // the actual, reliable work (this alone did not reliably suppress the media query in
        // practice on real mail HTML).
        webView.overrideUserInterfaceStyle = .light
        webView.navigationDelegate = context.coordinator
        load(currentSource(context), into: webView, coordinator: context.coordinator)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        webView.overrideUserInterfaceStyle = .light
        let source = currentSource(context)
        if context.coordinator.source != source {
            load(source, into: webView, coordinator: context.coordinator)
        } else if context.coordinator.lastIsExpanded != isExpanded {
            context.coordinator.lastIsExpanded = isExpanded
            context.coordinator.applyLayout(webView, expanded: isExpanded)
        }
    }

    /// Everything the loaded page depends on. Compared instead of the finished page:
    /// SwiftUI calls `updateUIView` for every state change around it, and preparing a mail
    /// with megabytes of inlined images each time would stall the main thread.
    struct Source: Equatable {
        let html: String
        let colorMode: HTMLColorMode
        let systemDark: Bool
        let allowsRemoteContent: Bool
    }

    private func currentSource(_ context: Context) -> Source {
        Source(
            html: html, colorMode: colorMode, systemDark: context.environment.colorScheme == .dark,
            allowsRemoteContent: allowsRemoteContent
        )
    }

    private func load(_ source: Source, into webView: WKWebView, coordinator: Coordinator) {
        let dark = shouldInvert(systemDark: source.systemDark)
        coordinator.source = source
        coordinator.isDark = dark
        // `didFinish` lays the new page out for the current value. Left at an older one, the
        // next tap on the expand button would be taken for no change.
        coordinator.lastIsExpanded = isExpanded
        webView.backgroundColor = dark ? .black : .white
        webView.loadHTMLString(Self.wrap(html, dark: dark, allowsRemoteContent: allowsRemoteContent), baseURL: nil)
    }

    /// HTML mails bring their own colors (usually designed for light mode). Instead of
    /// rewriting the CSS rules ourselves, the whole page is inverted via filter in dark mode
    /// (like Safari's reader mode) - the text becomes "negative" instead of disappearing
    /// behind a light box. `hue-rotate(180deg)` then realigns hues (e.g. links); images/videos
    /// are inverted a second time so photos don't look like a negative. A mail's own
    /// `background-image` (e.g. a hero banner styled via CSS rather than an `<img>` tag - seen
    /// in LinkedIn mails) needs the exact same treatment, since it's just as much a photo as an
    /// `<img>` is; `[style*="background-image"]` catches it regardless of which element it's on.
    /// Saturated, non-white/black/gray *background-color* elements (buttons, colored nav bars -
    /// the still-nameable-yellow-and-navy-not-mud in a real Amazon mail) get the same exemption,
    /// but computed dynamically per element via JS in `Coordinator.brandedBackgroundScript`
    /// instead of a CSS selector - unlike `background-image`, plain `background-color` is used
    /// for the vast majority of a mail's ordinary white/black page structure too, which must
    /// still invert normally, so this can't be a blanket selector.
    ///
    /// The exemptions must not add up: a photo inside an exempt element is already shown in
    /// its real colors, and a filter of its own would turn it back into a negative.
    static func wrap(_ body: String, dark: Bool, allowsRemoteContent: Bool = false) -> String {
        let invertCSS = dark ? """
        html { filter: invert(1) hue-rotate(180deg); background: #ffffff; }
        img, video, [style*="background-image"], [data-barker-original] { filter: invert(1) hue-rotate(180deg); }
        :is([style*="background-image"], [data-barker-original])
            :is(img, video, [style*="background-image"], [data-barker-original]) { filter: none; }
        """ : ""
        let body = Self.prepare(body, allowsRemoteContent: allowsRemoteContent)
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        \(allowsRemoteContent ? "" : RemoteContentPolicy.blockingMetaTags)
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
        <style>
        :root { color-scheme: light; }
        html, body {
            max-width: 100%;
            overflow-x: hidden;
        }
        body {
            font-family: -apple-system, "Helvetica Neue", sans-serif;
            font-size: 17px;
            line-height: 1.4;
            margin: 0;
            padding: 12px 0;
            background: #ffffff;
            color: #000000;
            word-wrap: break-word;
            -webkit-text-size-adjust: 100%;
        }
        #barker-body-wrap {
            max-width: 100%;
        }
        img, video, table, pre, code { max-width: 100%; }
        img { height: auto; }
        pre, code { white-space: pre-wrap; word-break: break-word; }
        blockquote { margin: 0 0 0 8px; padding-left: 8px; border-left: 2px solid #8e8e93; color: #636366; }
        \(invertCSS)
        </style>
        </head>
        <body><div id="barker-body-wrap">\(body)</div></body>
        </html>
        """
    }

    /// Applies the source-level cleanup shared by on-screen and print rendering. Keeping this
    /// in one path ensures future compatibility fixes affect every HTML presentation.
    ///
    /// Blocking remote content also needs `RemoteContentPolicy.blockingMetaTags` in the head
    /// of the document the result goes into.
    static func prepare(_ html: String, allowsRemoteContent: Bool) -> String {
        // A mail's own HTML is a full document in its own right and often carries its own
        // <meta viewport>, which - embedded as a second, competing viewport tag inside the
        // wrapper document - can throw off WKWebView's layout viewport and make the whole page
        // scale/zoom to fit instead of laying out at device width. And a <meta refresh> would
        // leave the page; the reader refuses that navigation, but printing has nobody to ask.
        let html = RemoteContentPolicy.disableMetaElements(
            allowsRemoteContent ? html : RemoteContentPolicy.disableConnectingElements(html)
        )
        // Some mails (e.g. Amazon's) ship their own `@media (prefers-color-scheme: dark)`
        // rules with `!important`. Barker's own rendering assumes it starts from the mail's
        // normal, light-mode-designed colors, so those rules have to be removed at the source.
        return stripDarkModeMediaQueries(html)
    }

    private static let backgroundColorPattern = try? NSRegularExpression(
        pattern: #"(background(?:-color)?|bgcolor)[^#]{0,20}#([0-9a-fA-F]{6}|[0-9a-fA-F]{3})\b"#,
        options: [.caseInsensitive]
    )

    /// Heuristic for `.automatic` color mode: a mail counts as "complex" (shown in its own real
    /// colors instead of being inverted) if it has a `background-image` - exactly as much a
    /// photo as an `<img>`, but unlike `<img>` not already covered by the img/video invert-
    /// exemption in `wrap()` - or any `background-color`/`bgcolor` that isn't close to plain
    /// white/black/gray. That's the same saturation/lightness check the per-element runtime
    /// exemption in `Coordinator.applyLayoutScript` uses, just run upfront here on the raw HTML
    /// text, since the color-mode decision has to be made before the page even loads (that
    /// per-element check still runs too, as a second layer, for whatever a mail classified
    /// simple here still ends up inverting). `<img>` tags themselves are deliberately NOT a
    /// signal - they already invert-and-cancel correctly via the existing CSS rule, so their
    /// mere presence doesn't indicate any risk (confirmed: naively treating any `<img>` as
    /// "complex" flagged every single one of five real captured mails, most with no reported
    /// color problem at all). Verified against those five real mails with this signal set:
    /// correctly flagged the ones with an actual color-distortion or background-image report,
    /// left the one with only a width complaint (Twitch) classified as simple.
    static func isComplexHTML(_ html: String) -> Bool {
        if html.range(of: "background-image", options: .caseInsensitive) != nil { return true }
        guard let backgroundColorPattern else { return false }
        let range = NSRange(html.startIndex..., in: html)
        for match in backgroundColorPattern.matches(in: html, range: range) {
            guard match.numberOfRanges > 2, let hexRange = Range(match.range(at: 2), in: html) else { continue }
            if Self.isSaturatedHexColor(String(html[hexRange])) { return true }
        }
        return false
    }

    private static func isSaturatedHexColor(_ hex: String) -> Bool {
        let expanded = hex.count == 3 ? hex.map { "\($0)\($0)" }.joined() : hex
        guard expanded.count == 6, let rgb = UInt32(expanded, radix: 16) else { return false }
        let r = Double((rgb >> 16) & 0xFF) / 255
        let g = Double((rgb >> 8) & 0xFF) / 255
        let b = Double(rgb & 0xFF) / 255
        let maxV = max(r, g, b), minV = min(r, g, b)
        guard maxV != minV else { return false }
        let l = (maxV + minV) / 2
        let s = l > 0.5 ? (maxV - minV) / (2 - maxV - minV) : (maxV - minV) / (maxV + minV)
        return s > 0.2 && l > 0.12 && l < 0.9
    }

    /// Any media query up to its `{`. Whether it is about dark mode is checked separately,
    /// and `@` ends the match: in a single pattern, a mail made of nothing but "@media" would
    /// be searched to its end from each of them, which freezes the app for minutes.
    private static let mediaQueryOpenPattern = try? NSRegularExpression(
        pattern: #"@media[^{@]*+\{"#, options: [.caseInsensitive]
    )
    private static let darkConditionPattern = #"prefers-color-scheme\s*+:\s*+dark"#
    /// Each block that is never closed costs a search to the end of the mail. Real mails have
    /// one at most, where they were cut off.
    private static let maxUnclosedMediaQueries = 4

    /// Removes every `@media (prefers-color-scheme: dark) { ... }` block, brace-balanced so a
    /// block containing multiple nested rules (each with their own `{ }`) is removed in full
    /// rather than truncated at the first inner `}`. Runs in a single pass over the whole
    /// string rather than repeatedly re-searching after each removal, since real templates can
    /// carry hundreds of these (seen: 419 separate blocks in one real mail).
    static func stripDarkModeMediaQueries(_ html: String) -> String {
        guard let mediaQueryOpenPattern else { return html }
        var html = html
        html.makeContiguousUTF8()
        let fullRange = NSRange(html.startIndex..., in: html)
        let matches = mediaQueryOpenPattern.matches(in: html, range: fullRange)
        guard !matches.isEmpty else { return html }

        var removeRanges: [Range<String.Index>] = []
        var unclosed = 0
        for match in matches {
            guard let openRange = Range(match.range, in: html),
                  // Inside a block that is removed anyway.
                  openRange.lowerBound >= removeRanges.last?.upperBound ?? html.startIndex,
                  String(html[openRange]).range(
                    of: darkConditionPattern, options: [.regularExpression, .caseInsensitive]
                  ) != nil else { continue }
            guard let closeIndex = Self.matchingBraceIndex(in: html.utf8, after: openRange.upperBound) else {
                // No balanced close found - leave this block alone rather than guess, since
                // guessing wrong could delete everything after it.
                unclosed += 1
                if unclosed == maxUnclosedMediaQueries { break }
                continue
            }
            removeRanges.append(openRange.lowerBound..<closeIndex)
        }

        var result = ""
        result.reserveCapacity(html.count)
        var cursor = html.startIndex
        for range in removeRanges {
            result += html[cursor..<range.lowerBound]
            cursor = range.upperBound
        }
        result += html[cursor...]
        return result
    }

    /// Scans forward from just after a block's opening `{` (depth 1) to find the index right
    /// after its matching closing `}`, tracking string/comment state so a `{`/`}` inside a CSS
    /// string literal (e.g. `content: "{"`) or a `/* comment */` isn't mistaken for a real
    /// block delimiter - naively counting every brace character either truncates the match
    /// early (stray unbalanced `}` left in the untouched remainder) or, if a string contains an
    /// unmatched `{`, runs past the actual end of the block with no correct place to stop.
    /// Returns `nil` if no balanced close is found before the end of the string, so the caller
    /// can leave that block untouched instead of guessing.
    private static func matchingBraceIndex(in html: String.UTF8View, after start: String.Index) -> String.Index? {
        var depth = 1
        var index = start
        var stringQuote: UInt8?
        var inComment = false
        while index < html.endIndex {
            let char = html[index]
            if inComment {
                if char == UInt8(ascii: "*"), html.index(after: index) < html.endIndex,
                   html[html.index(after: index)] == UInt8(ascii: "/") {
                    inComment = false
                    index = html.index(index, offsetBy: 2)
                } else {
                    index = html.index(after: index)
                }
                continue
            }
            if let quote = stringQuote {
                if char == UInt8(ascii: "\\") {
                    index = html.index(index, offsetBy: 2, limitedBy: html.endIndex) ?? html.endIndex
                } else {
                    if char == quote { stringQuote = nil }
                    index = html.index(after: index)
                }
                continue
            }
            switch char {
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                stringQuote = char
            case UInt8(ascii: "/") where html.index(after: index) < html.endIndex
                && html[html.index(after: index)] == UInt8(ascii: "*"):
                inComment = true
                index = html.index(index, offsetBy: 2)
                continue
            case UInt8(ascii: "{"):
                depth += 1
            case UInt8(ascii: "}"):
                depth -= 1
                if depth == 0 { return html.index(after: index) }
            default:
                break
            }
            index = html.index(after: index)
        }
        return nil
    }

    private struct LayoutResult: Decodable {
        let height: CGFloat
        let overflows: Bool
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let parent: HTMLMessageView
        var source: Source?
        var lastIsExpanded: Bool
        var isDark = false

        init(_ parent: HTMLMessageView) {
            self.parent = parent
            self.lastIsExpanded = parent.isExpanded
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            applyLayout(webView, expanded: parent.isExpanded)
            // Re-measure in case images change the height/width afterward.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak webView] in
                guard let webView else { return }
                self.applyLayout(webView, expanded: self.parent.isExpanded)
            }
        }

        /// A mail's own CSS occasionally sets `html`/`body { height: 100% }` (common in
        /// templates that also target real browsers/desktop clients) - since that resolves
        /// against this WKWebView's own (still small, self-adjusting) frame, it pins the
        /// page to a tiny height instead of letting it grow to fit content. Forcing both back
        /// to `auto` - `!important` so it wins even over the mail's own `!important` rules -
        /// right before measuring neutralizes that without touching the mail's markup/CSS.
        ///
        /// `expanded == false` (the default): content wider than the viewport is shrunk via
        /// `zoom` to fit exactly, so nothing needs horizontal scrolling, matching the toggle
        /// this view exposes via `canExpand`/`isExpanded` (see #39 follow-up - `overflow-x:
        /// auto` alone left wide mails technically viewable but still requiring horizontal
        /// scrolling for every line). `zoom` (not `transform: scale`) is used deliberately -
        /// unlike `transform`, it's part of layout, so the shrunk content's own `scrollHeight`
        /// already reflects the scaled-down height with no separate compensation needed.
        /// `expanded == true`: natural size, horizontal scroll restored if still needed.
        ///
        /// When `dark`, also exempts saturated, non-white/black/gray background-color
        /// elements (buttons, colored nav bars) from the page-wide invert filter, the same way
        /// `img`/`video`/`[style*="background-image"]` already are via CSS in `wrap()` - but
        /// computed per element here instead of via a selector, since plain background-color is
        /// used for the vast majority of a mail's ordinary white/black page structure too
        /// (which must still invert normally), so it can't be a blanket CSS rule. `invert(1)
        /// hue-rotate(180deg)` distorts saturated colors unevenly - yellows/golds in particular
        /// come out as muddy dark brown instead of anything resembling the original (confirmed
        /// against a real mail: a `#FFD916` button rendered as `#583200`) - exempting these
        /// elements renders them in their real, undistorted color instead, like a photo.
        private static let applyLayoutScript = """
        (function(expanded, dark) {
            var doc = document.documentElement;
            var wrap = document.getElementById('barker-body-wrap');
            doc.style.setProperty('height', 'auto', 'important');
            document.body.style.setProperty('height', 'auto', 'important');
            wrap.style.zoom = 1;
            wrap.style.overflowX = 'hidden';
            var viewportWidth = doc.clientWidth;
            var naturalWidth = wrap.scrollWidth;
            var overflows = naturalWidth > viewportWidth + 1;
            if (expanded) {
                wrap.style.overflowX = overflows ? 'auto' : 'hidden';
            } else if (overflows && naturalWidth > 0) {
                wrap.style.zoom = viewportWidth / naturalWidth;
            }
            if (dark) {
                var candidates = wrap.querySelectorAll('[bgcolor], [style*="background"]');
                for (var i = 0; i < candidates.length; i++) {
                    var el = candidates[i];
                    var bg = getComputedStyle(el).backgroundColor;
                    var m = bg.match(/rgba?\\((\\d+),\\s*(\\d+),\\s*(\\d+)/);
                    if (!m) continue;
                    var r = parseInt(m[1], 10), g = parseInt(m[2], 10), b = parseInt(m[3], 10);
                    var mx = Math.max(r, g, b), mn = Math.min(r, g, b);
                    var l = (mx + mn) / 2 / 255;
                    var s = mx === mn ? 0 : (l > 0.5 ? (mx - mn) / (510 - mx - mn) : (mx - mn) / (mx + mn));
                    if (s > 0.2 && l > 0.12 && l < 0.9) {
                        el.setAttribute('data-barker-original', '');
                    }
                }
            }
            return JSON.stringify({height: doc.scrollHeight, overflows: overflows});
        })
        """

        func applyLayout(_ webView: WKWebView, expanded: Bool) {
            let script = "(\(Self.applyLayoutScript))(\(expanded), \(isDark));"
            webView.evaluateJavaScript(script) { value, _ in
                guard let json = value as? String, let data = json.data(using: .utf8),
                      let result = try? JSONDecoder().decode(LayoutResult.self, from: data) else { return }
                let newHeight = max(result.height, 40)
                DispatchQueue.main.async {
                    if abs(self.parent.height - newHeight) > 2 {
                        self.parent.height = newHeight
                    }
                    if self.parent.canExpand != result.overflows {
                        self.parent.canExpand = result.overflows
                    }
                }
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            switch HTMLMessageView.navigationDecision(
                url: navigationAction.request.url,
                navigationType: navigationAction.navigationType,
                isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true
            ) {
            case .allow:
                decisionHandler(.allow)
            case .cancel:
                decisionHandler(.cancel)
            case .openExternally(let url):
                // Links open outside the app, in Safari, like Mail does.
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
            }
        }
    }
}
