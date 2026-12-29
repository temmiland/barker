import UIKit

@MainActor
enum MessagePrinter {
    static func present(email: Email, resolvedHTML: String?, allowsRemoteContent: Bool) -> Bool {
        guard UIPrintInteractionController.isPrintingAvailable else { return false }

        let controller = UIPrintInteractionController.shared
        let printInfo = UIPrintInfo(dictionary: nil)
        printInfo.outputType = .general
        printInfo.jobName = email.subjectDisplay
        printInfo.duplex = .longEdge
        controller.printInfo = printInfo

        let formatter = UIMarkupTextPrintFormatter(
            markupText: MessagePrintDocument.html(
                email: email, resolvedHTML: resolvedHTML, allowsRemoteContent: allowsRemoteContent
            )
        )
        formatter.perPageContentInsets = MessagePrintDocument.pageInsets
        controller.printFormatter = formatter

        if UIDevice.current.userInterfaceIdiom == .pad {
            guard let sourceView = presentationView else { return false }
            let sourceRect = CGRect(
                x: sourceView.bounds.midX,
                y: sourceView.bounds.midY,
                width: 1,
                height: 1
            )
            return controller.present(from: sourceRect, in: sourceView, animated: true)
        }

        return controller.present(animated: true)
    }

    private static var presentationView: UIView? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController?
            .view
    }
}

/// The same document the print dialog would show, rendered into a PDF file so a whole
/// selection can be shared as mails instead of as attachments (#86).
///
/// Deliberately the print path and not `WKWebView.createPDF`: that one captures the
/// web view's content as a single endless page, while `UIPrintPageRenderer` breaks it
/// onto real sheets - which is what "gedruckt" in #86 asks for, and what „Drucken"
/// (#57) already hands a printer for a single mail.
@MainActor
enum MessagePDFRenderer {
    /// A4 in points (72 dpi), the paper `UIPrintInfo` defaults to here. The print
    /// dialog lets the user pick another format; a file has no such dialog, so this
    /// is the one place the size is decided.
    private static let pageSize = CGSize(width: 595.2, height: 841.8)

    /// Writes `email` as a PDF into `directory`, named after its subject. Returns nil
    /// if it could not be rendered or written - the caller counts that as a failed
    /// mail, the same as a body that never arrived.
    static func write(email: Email, resolvedHTML: String?, into directory: URL) -> URL? {
        guard let data = data(email: email, resolvedHTML: resolvedHTML) else { return nil }
        let target = freeURL(named: filename(for: email), in: directory)
        guard (try? data.write(to: target, options: .atomic)) != nil else { return nil }
        return target
    }

    /// One directory per export, like the uncached attachment path in `SyncEngine`:
    /// file names then only have to be unique within a single share, and the system
    /// clears the temporary directory on its own.
    static func makeExportDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PDFs", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func data(email: Email, resolvedHTML: String?) -> Data? {
        let formatter = UIMarkupTextPrintFormatter(
            markupText: MessagePrintDocument.html(email: email, resolvedHTML: resolvedHTML)
        )
        formatter.perPageContentInsets = MessagePrintDocument.pageInsets

        let renderer = UIPrintPageRenderer()
        renderer.addPrintFormatter(formatter, startingAtPageAt: 0)
        // `paperRect` and `printableRect` are read-only: the print system fills them in
        // from the printer the user picked. There is no print job here, so they are set
        // through KVC instead - the renderer paginates against them and reports zero
        // pages while they are empty. This is the standard, widely-used trick for
        // getting `UIPrintPageRenderer` to paginate outside of an actual print job;
        // there is no public API for it. Accepted risk, not fixed here: if a future
        // OS ever made these keys KVC-non-compliant, `setValue(_:forKey:)` would raise
        // an uncatchable Objective-C exception - `try?` cannot help with that, and
        // catching it would need Objective-C exception-handling shims this codebase
        // doesn't otherwise carry, which is disproportionate for a failure mode no
        // iOS version has ever shown.
        let page = CGRect(origin: .zero, size: pageSize)
        renderer.setValue(NSValue(cgRect: page), forKey: "paperRect")
        renderer.setValue(NSValue(cgRect: page), forKey: "printableRect")

        let pageCount = renderer.numberOfPages
        guard pageCount > 0 else { return nil }

        return UIGraphicsPDFRenderer(bounds: page).pdfData { context in
            for index in 0..<pageCount {
                context.beginPage()
                renderer.drawPage(at: index, in: page)
            }
        }
    }

    /// The subject as a file name. With `type: nil`, `AttachmentFilename` never
    /// appends an extension of its own - it only sanitizes and truncates - so a
    /// subject that already ends in ".pdf" (a forwarded scan, say) would otherwise
    /// come out as "….pdf.pdf" once ".pdf" is added here on top.
    private static func filename(for email: Email) -> String {
        let base = AttachmentFilename.make(name: email.subjectDisplay, type: nil)
        return base.lowercased().hasSuffix(".pdf") ? base : "\(base).pdf"
    }

    /// A whole export shares one directory, so two mails with the same subject - a
    /// thread, typically - would otherwise overwrite each other, and the share sheet
    /// would be handed the same file twice.
    private static func freeURL(named name: String, in directory: URL) -> URL {
        let base = (name as NSString).deletingPathExtension
        var candidate = directory.appendingPathComponent(name)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base) \(index).pdf")
            index += 1
        }
        return candidate
    }
}

enum MessagePrintDocument {
    /// The margins of the printed page, shared by the print dialog and the PDF export
    /// so a shared file looks like what the printer would put out (#86).
    static let pageInsets = UIEdgeInsets(top: 36, left: 36, bottom: 36, right: 36)

    static func html(email: Email, resolvedHTML: String?, allowsRemoteContent: Bool = false) -> String {
        let body: String
        if let html = resolvedHTML ?? email.bestHTML {
            body = HTMLMessageView.prepare(html, allowsRemoteContent: allowsRemoteContent)
        } else if let text = email.bestText {
            body = "<div class=\"plain-text\">\(escape(text))</div>"
        } else {
            body = "<p class=\"empty\">\(escape(String(localized: "Kein Nachrichteninhalt")))</p>"
        }

        let rows = [
            headerRow(String(localized: "Von"), addresses: email.from),
            headerRow(String(localized: "An"), addresses: email.to),
            headerRow(String(localized: "Kopie"), addresses: email.cc),
            headerRow(String(localized: "Blindkopie"), addresses: email.bcc),
            headerRow(String(localized: "Datum"), value: MailDates.detailLabel(email.receivedAt)),
            headerRow(String(localized: "Betreff"), value: email.subjectDisplay)
        ].compactMap { $0 }.joined()

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        \(allowsRemoteContent ? RemoteContentPolicy.scriptBlockingMetaTag : RemoteContentPolicy.blockingMetaTags)
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        :root { color-scheme: light; }
        @page { margin: 0; }
        html, body {
            margin: 0;
            padding: 0;
            background: #ffffff !important;
            color: #000000 !important;
            font-family: -apple-system, "Helvetica Neue", Arial, sans-serif;
            font-size: 11pt;
            line-height: 1.4;
            overflow-wrap: anywhere;
            -webkit-text-size-adjust: 100%;
        }
        *, *::before, *::after { box-sizing: border-box; }
        .message-header {
            width: 100%;
            margin: 0 0 16pt;
            padding: 0 0 12pt;
            border-bottom: 0.5pt solid #c7c7cc;
            border-collapse: collapse;
        }
        .message-header th {
            width: 54pt;
            padding: 1pt 8pt 1pt 0;
            color: #636366;
            font-weight: normal;
            text-align: right;
            vertical-align: top;
            white-space: nowrap;
        }
        .message-header td { padding: 1pt 0; vertical-align: top; }
        .message-body, .message-body * {
            max-width: 100% !important;
            background-color: transparent !important;
            color: #000000 !important;
            text-shadow: none !important;
        }
        .message-body table { table-layout: fixed !important; }
        .message-body img, .message-body video, .message-body svg {
            height: auto !important;
            object-fit: contain;
        }
        .message-body pre, .message-body code, .plain-text {
            white-space: pre-wrap;
            overflow-wrap: anywhere;
            word-break: break-word;
        }
        .message-body a { color: #0645ad !important; }
        .empty { color: #636366 !important; font-style: italic; }
        </style>
        </head>
        <body>
            <table class="message-header">\(rows)</table>
            <main class="message-body">\(body)</main>
        </body>
        </html>
        """
    }

    private static func headerRow(_ label: String, addresses: [EmailAddress]?) -> String? {
        let value = (addresses ?? []).map { address in
            let name = address.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let email = address.email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if name.isEmpty { return email }
            if email.isEmpty { return name }
            return "\(name) <\(email)>"
        }
        .filter { !$0.isEmpty }
        .joined(separator: ", ")
        return headerRow(label, value: value)
    }

    private static func headerRow(_ label: String, value: String) -> String? {
        guard !value.isEmpty else { return nil }
        return "<tr><th>\(escape(label)):</th><td>\(escape(value))</td></tr>"
    }

    private static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
