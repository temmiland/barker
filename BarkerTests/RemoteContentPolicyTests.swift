import Network
import os
import WebKit
import XCTest
@testable import Barker

/// Opening a mail must not contact any server the sender chose.
@MainActor
final class RemoteContentPolicyTests: XCTestCase {
    /// Counts connections and closes them unanswered: being contacted at all is the leak.
    private final class ConnectionCounter: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "ConnectionCounter")
        private let connections = OSAllocatedUnfairLock(initialState: 0)
        var count: Int { connections.withLock { $0 } }

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
        }

        /// Starts listening and returns `http://127.0.0.1:<port>`.
        func start() async throws -> String {
            listener.newConnectionHandler = { [connections] connection in
                connections.withLock { $0 += 1 }
                connection.cancel()
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                @Sendable func resumeOnce(_ result: Result<Void, Error>) {
                    guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                    continuation.resume(with: result)
                }
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: resumeOnce(.success(()))
                    case .failed(let error): resumeOnce(.failure(error))
                    default: break
                    }
                }
                listener.start(queue: queue)
            }
            return "http://127.0.0.1:\(listener.port?.rawValue ?? 0)"
        }

        func stop() { listener.cancel() }
    }

    private struct LoadFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// Reports every way a load can end: a web view whose load fails or whose process dies
    /// never calls `didFinish`, and the test would wait for it until it is aborted.
    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Error>?

        func end(_ result: Result<Void, Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            end(.success(()))
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            end(.failure(error))
        }

        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
        ) {
            end(.failure(error))
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            end(.failure(LoadFailure(description: "the web content process ended")))
        }
    }

    private func load(_ html: String) async throws -> WKWebView {
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: HTMLMessageView.makeConfiguration()
        )
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            waiter.end(.failure(LoadFailure(description: "not loaded after 20 seconds")))
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiter.continuation = continuation
            webView.loadHTMLString(html, baseURL: nil)
        }
        // Resources that don't hold up the load event get the chance to start.
        try await Task.sleep(for: .milliseconds(500))
        return webView
    }

    /// One mail per way of reaching a server, so a leak names its cause.
    private func trackingMails(_ server: String) -> [String: String] {
        [
            "img": "<img src=\"\(server)/a.png\">",
            "srcset": "<img srcset=\"\(server)/a.png 1x\">",
            "entity-encoded img": "<img src=\"\(server.replacingOccurrences(of: "http", with: "&#104;ttp"))/a.png\">",
            "inline background": "<div style=\"background-image:url(\(server)/a.png)\">x</div>",
            "style block": "<style>p { background: url('\(server)/a.png') }</style><p>x</p>",
            "import": "<style>@import '\(server)/a.css';</style><p>x</p>",
            "stylesheet": "<link rel=\"stylesheet\" href=\"\(server)/a.css\">",
            "preconnect": "<link rel=\"preconnect\" href=\"\(server)\">",
            "preconnect in a frame": "<iframe srcdoc=\"&lt;link rel=preconnect href=\(server)&gt;\"></iframe>",
            "background attribute": "<table background=\"\(server)/a.png\"><tr><td>x</td></tr></table>",
            "video poster": "<video poster=\"\(server)/a.png\"></video>",
            "own policy": """
                <meta http-equiv="Content-Security-Policy" content="img-src *"><img src="\(server)/a.png">
                """,
        ]
    }

    func testBlockedMailContactsNoServer() async throws {
        let counter = try ConnectionCounter()
        defer { counter.stop() }
        let server = try await counter.start()
        for (name, mail) in trackingMails(server).sorted(by: { $0.key < $1.key }) {
            let documents = [
                "reader": HTMLMessageView.wrap(mail, dark: false),
                // As the notification preview shows it, with the mail being a full document.
                "preview": RemoteContentPolicy.blockingDocument(
                    "<!doctype html><html><head><title>x</title></head><body>\(mail)</body></html>"
                ),
            ]
            for (place, html) in documents {
                let before = counter.count
                do {
                    _ = try await load(html)
                } catch {
                    // Seen once on a CI runner: a load that never ended. A mail that didn't
                    // load proves nothing, so it has to load the second time.
                    print("Loading again: \(place): \(name): \(error)")
                    do {
                        _ = try await load(html)
                    } catch {
                        XCTFail("\(place): \(name): \(error)")
                    }
                }
                XCTAssertEqual(counter.count, before, "\(place): \(name)")
            }
        }
    }

    /// Whatever stands in for a disabled element must not swallow the mail after it.
    func testDisabledElementsKeepTheMailsStructure() async throws {
        let webView = try await load(HTMLMessageView.wrap(
            "<META http-equiv=refresh content=\"0;url=about:blank#left\"><link rel=x href=y><p id=\"text\">Hallo</p>", dark: false
        ))
        let result = try await webView.evaluateJavaScript(
            "document.getElementById('text').parentElement.id + '|' + location.hash"
        ) as? String
        XCTAssertEqual(result, "barker-body-wrap|")
    }

    /// Searching these used to take minutes, on the main thread.
    func testMailMadeToStallTheSearchIsHandledQuickly() {
        let start = Date()
        for unit in ["<link ", "<image ", "<base ", "<meta name ", "url(   ", "@media ", "@media (prefers-color-scheme:dark){"] {
            let html = String(repeating: unit, count: 200_000 / unit.count)
            _ = RemoteContentPolicy.hasRemoteContent(html)
            _ = HTMLMessageView.prepare(html, allowsRemoteContent: false)
        }
        _ = RemoteContentPolicy.hasRemoteContent("<img src=" + String(repeating: " ", count: 200_000))
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    /// Control for the test above, and what "Bilder laden" does.
    func testAllowedMailLoadsRemoteImage() async throws {
        let counter = try ConnectionCounter()
        defer { counter.stop() }
        let server = try await counter.start()
        _ = try await load(HTMLMessageView.wrap(
            "<img src=\"\(server)/a.png\">", dark: false, allowsRemoteContent: true
        ))
        XCTAssertGreaterThan(counter.count, 0)
    }

    func testBlockingKeepsTheMailsOwnImagesAndStyles() async throws {
        let pixel = "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"
        let webView = try await load(HTMLMessageView.wrap(
            "<style>p { color: rgb(1, 2, 3) }</style><p style=\"margin-top: 7px\">x</p><img src=\"\(pixel)\">",
            dark: false
        ))
        let result = try await webView.evaluateJavaScript("""
            (function() {
                var style = getComputedStyle(document.querySelector('p'));
                return [document.querySelector('img').naturalWidth, style.color, style.marginTop].join('|');
            })()
            """) as? String
        XCTAssertEqual(result, "1|rgb(1, 2, 3)|7px")
    }

    func testPrintedMailCarriesThePolicyUnlessAllowed() throws {
        let email = try JSONDecoder().decode(Email.self, from: Data(#"{"id": "e1"}"#.utf8))
        let html = "<img src=\"https://example.com/a.png\">"
        XCTAssertTrue(MessagePrintDocument.html(email: email, resolvedHTML: html)
            .contains(RemoteContentPolicy.blockingMetaTags))
        let allowed = MessagePrintDocument.html(
            email: email, resolvedHTML: html + "<meta http-equiv=\"refresh\" content=\"0;url=https://example.com\">",
            allowsRemoteContent: true
        )
        XCTAssertFalse(allowed.contains(RemoteContentPolicy.blockingMetaTags))
        // Print has neither the reader's script switch nor its navigation check.
        XCTAssertTrue(allowed.contains(RemoteContentPolicy.scriptBlockingMetaTag))
        XCTAssertFalse(allowed.contains("<meta http-equiv=\"refresh\""))
    }

    func testRemoteContentIsDetected() {
        let remote = [
            "<img src=\"https://example.com/a.png\">",
            "<IMG alt='x' SRC = 'HTTP://example.com/a.png'>",
            "<img src=//example.com/a.png>",
            "<img srcset=\"https://example.com/a.png 2x\">",
            "<td background=\"https://example.com/a.png\">",
            "<div style=\"background:url(&quot;https://example.com/a.png&quot;)\">",
            "<style>@import \"https://example.com/a.css\";</style>",
            "<link href=\"https://example.com/a.css\" rel=\"stylesheet\">",
            "<svg><image xlink:href=\"https://example.com/a.png\"/></svg>",
            "<base href=\"https://example.com/\"><img src=\"a.png\">",
        ]
        for html in remote { XCTAssertTrue(RemoteContentPolicy.hasRemoteContent(html), html) }

        let local = [
            "<p>Hallo</p>",
            "<a href=\"https://example.com\">https://example.com</a>",
            "<img src=\"cid:logo@example.com\">",
            "<img src=\"data:image/png;base64,AAAA\">",
            "<img data-src=\"https://example.com/a.png\">",
            "<link rel=\"canonical\" href=\"https://example.com\">",
        ]
        for html in local { XCTAssertFalse(RemoteContentPolicy.hasRemoteContent(html), html) }
    }
}
