import WebKit
import XCTest
@testable import Barker

/// The reading pane renders HTML written by whoever sent the mail (audit S1, S2).
@MainActor
final class HTMLMessageViewSecurityTests: XCTestCase {
    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Error>?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            continuation?.resume()
            continuation = nil
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            continuation?.resume(throwing: error)
            continuation = nil
        }

        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
        ) {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }

    private let scriptedMail = """
        <p>Hallo</p>
        <script>document.title = 'mail script ran'</script>
        <img src="x" onerror="document.title = 'mail handler ran'">
        """

    /// Loads `html` the way the reader does and returns `document.title`, read by an
    /// app-side script - which must keep working with mail scripts switched off.
    private func titleAfterLoading(_ html: String, configuration: WKWebViewConfiguration) async throws -> String? {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiter.continuation = continuation
            webView.loadHTMLString(html, baseURL: nil)
        }
        // Give an inline event handler (onerror) the chance to fire before reading.
        try await Task.sleep(for: .milliseconds(300))
        return try await webView.evaluateJavaScript("document.title") as? String
    }

    func testDefaultConfigurationRunsMailScripts() async throws {
        // Control: WebKit's default configuration - what the reader used before - runs them.
        let title = try await titleAfterLoading(
            "<title>untouched</title>" + scriptedMail, configuration: WKWebViewConfiguration()
        )
        XCTAssertNotEqual(title, "untouched")
    }

    func testReaderNeverRunsMailScriptsButKeepsItsOwn() async throws {
        let html = HTMLMessageView.wrap("<title>untouched</title>" + scriptedMail, dark: false)
        let title = try await titleAfterLoading(html, configuration: HTMLMessageView.makeConfiguration())
        // The app-side read worked (non-nil) and saw the page as the mail left it.
        XCTAssertEqual(title, "untouched")
    }

    func testNavigationStaysOnTheMail() throws {
        let web = try XCTUnwrap(URL(string: "https://example.com/phish"))
        let blank = try XCTUnwrap(URL(string: "about:blank"))
        let anchor = try XCTUnwrap(URL(string: "about:blank#footer"))
        let inline = try XCTUnwrap(URL(string: "data:text/html,<p>x</p>"))
        let mailto = try XCTUnwrap(URL(string: "mailto:someone@example.com"))
        typealias D = HTMLMessageView.NavigationDecision

        // The reader's own load and in-page anchors.
        XCTAssertEqual(HTMLMessageView.navigationDecision(url: blank, navigationType: .other, isMainFrame: true), D.allow)
        XCTAssertEqual(HTMLMessageView.navigationDecision(url: anchor, navigationType: .linkActivated, isMainFrame: true), D.allow)
        // Tapped links leave the app, as before.
        XCTAssertEqual(HTMLMessageView.navigationDecision(url: web, navigationType: .linkActivated, isMainFrame: true), D.openExternally(web))
        XCTAssertEqual(HTMLMessageView.navigationDecision(url: mailto, navigationType: .linkActivated, isMainFrame: true), D.openExternally(mailto))
        // Meta refresh / script redirect, form submission and remote frames are refused.
        XCTAssertEqual(HTMLMessageView.navigationDecision(url: web, navigationType: .other, isMainFrame: true), D.cancel)
        XCTAssertEqual(HTMLMessageView.navigationDecision(url: web, navigationType: .formSubmitted, isMainFrame: true), D.cancel)
        XCTAssertEqual(HTMLMessageView.navigationDecision(url: web, navigationType: .other, isMainFrame: false), D.cancel)
        // Inline data frames may render, but never replace the whole page.
        XCTAssertEqual(HTMLMessageView.navigationDecision(url: inline, navigationType: .other, isMainFrame: false), D.allow)
        XCTAssertEqual(HTMLMessageView.navigationDecision(url: inline, navigationType: .other, isMainFrame: true), D.cancel)
        XCTAssertEqual(HTMLMessageView.navigationDecision(url: nil, navigationType: .other, isMainFrame: true), D.cancel)
    }
}
