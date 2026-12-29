import UIKit
import UserNotifications
import UserNotificationsUI
import WebKit

/// Renders the real HTML body on long-press of a mail notification, loaded via JMAP.
///
/// Which mail: `NotificationService` tags every notification it builds with the mail's id
/// and its account (`NotificationTag`), and this extension reads exactly that mail.
/// Only notifications delivered without a tag (built before the tags existed) fall back to re-deriving the newest unread inbox mail - which, with a newer
/// mail in between, is a different one than the notification was about.
class NotificationViewController: UIViewController, UNNotificationContentExtension, WKNavigationDelegate {
    /// Taken over from the storyboard template (outlet connection remains), no
    /// longer used here - the web view handles the display.
    @IBOutlet var label: UILabel?

    private let webView: WKWebView = {
        let config = WKWebViewConfiguration()
        // Mail HTML can contain third-party code - deliberately render only
        // layout and the mail's own images here, no JavaScript execution. Remote
        // content is blocked in `load(html:)`.
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.scrollView.isScrollEnabled = true
        // Holding a link down would otherwise load its page into a preview of its own.
        view.allowsLinkPreview = false
        return view
    }()

    private var loadTask: Task<Void, Never>?
    private var notificationId: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        label?.isHidden = true
        webView.navigationDelegate = self
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    func didReceive(_ notification: UNNotification) {
        let content = notification.request.content
        notificationId = notification.request.identifier
        let changedAccountIds = content.userInfo["changedAccounts"] as? [String]
        let tag = NotificationTag(userInfo: content.userInfo)
        // Also called for a further notification while this view is open. The mail before it
        // must not turn up under it if it takes longer to load.
        loadTask?.cancel()
        loadTask = Task {
            let accounts = KeychainStore(accessGroup: KeychainStore.sharedAccessGroup).loadAccounts()
            guard let tag else {
                await showNewestUnread(candidates: JMAPClient.candidateAccounts(
                    from: accounts, changedAccountIds: changedAccountIds
                ))
                return
            }
            for account in JMAPClient.notificationAccounts(
                tag: tag, changedAccountIds: changedAccountIds, in: accounts
            ) {
                let client = JMAPClient(account: account)
                guard let detail = try? await client.fetchEmail(id: tag.emailId) else {
                    if Task.isCancelled { return }
                    continue
                }
                load(html: await CIDImageResolver.resolve(
                    html: detail.renderableHTML, email: detail, client: client, limits: .notificationPreview
                ).html)
                return
            }
            // Deleted since, or unreachable: what the notification itself says is still
            // about the right mail - another mail's body would not be.
            load(html: placeholderHTML([content.subtitle, content.body].filter { !$0.isEmpty }.joined(separator: "\n\n")))
        }
    }

    /// For notifications without a mail tag - see the type's doc comment.
    private func showNewestUnread(candidates: [StoredAccount]) async {
        guard let (account, newest) = await JMAPClient.findNewestUnread(candidates: candidates) else {
            load(html: placeholderHTML(String(localized: "Keine Vorschau verfügbar.")))
            return
        }
        let client = JMAPClient(account: account)
        do {
            let detail = try await client.fetchEmail(id: newest.id)
            load(html: await CIDImageResolver.resolve(
                html: detail.renderableHTML, email: detail, client: client, limits: .notificationPreview
            ).html)
        } catch {
            // At least show the already-known short preview instead of nothing.
            load(html: newest.renderableHTML)
        }
    }

    private func placeholderHTML(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let shown = escaped.isEmpty ? String(localized: "Keine Vorschau verfügbar.") : escaped
        return "<html><body style=\"font-family:-apple-system,sans-serif;padding:16px;color:#888;white-space:pre-wrap;\">\(shown)</body></html>"
    }

    /// Does nothing on behalf of a task that a newer notification has replaced.
    @MainActor
    private func load(html: String) {
        guard !Task.isCancelled else { return }
        webView.loadHTMLString(RemoteContentPolicy.blockingDocument(html), baseURL: nil)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        switch PreviewNavigation.decide(
            url: navigationAction.request.url, navigationType: navigationAction.navigationType
        ) {
        case .allow:
            decisionHandler(.allow)
        case .cancel:
            decisionHandler(.cancel)
        case .openExternally(let url):
            decisionHandler(.cancel)
            openExternally(url)
        }
    }

    /// Directly if iOS lets this extension do that, otherwise by way of the app - see
    /// `PreviewLink`.
    private func openExternally(_ url: URL) {
        guard let context = extensionContext, let notificationId else { return }
        context.open(url) { opened in
            guard !opened else { return }
            Task { @MainActor in
                let link = PreviewLink(url: url, notificationId: notificationId, tappedAt: Date())
                KeychainStore(accessGroup: KeychainStore.sharedAccessGroup).savePreviewLink(link)
                context.performNotificationDefaultAction()
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Without JavaScript, the content height can't be measured via evaluateJavaScript -
        // but WebKit's own layout already knows it via scrollView.contentSize.
        let height = min(max(webView.scrollView.contentSize.height, 120), 500)
        preferredContentSize = CGSize(width: view.bounds.width, height: height)
    }
}
