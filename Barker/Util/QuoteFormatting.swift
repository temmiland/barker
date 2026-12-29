import SwiftUI

/// A contiguous paragraph of plaintext email content with its quote depth
/// (number of leading `>`, as `ComposeView.quoted()` itself generates them when replying).
struct QuoteParagraph: Identifiable {
    /// The position in the text. Stays the same when the same text is parsed again, which
    /// Compose does on every keystroke - a random id rebuilt the whole quote each time.
    let id: Int
    let depth: Int
    let text: String
}

/// Parses raw plaintext mail content into paragraphs, detecting classic
/// `>` quotes (RFC 3676 convention) so they can be visually set apart from new
/// text when reading and replying (see ComposeView) - previously the entire
/// body ended up unformatted in a single `Text`.
enum QuoteFormatting {
    static func parseParagraphs(_ text: String) -> [QuoteParagraph] {
        var paragraphs: [QuoteParagraph] = []
        var currentDepth = 0
        var currentLines: [String] = []

        func flush() {
            guard !currentLines.isEmpty else { return }
            paragraphs.append(QuoteParagraph(id: paragraphs.count, depth: currentDepth, text: currentLines.joined(separator: "\n")))
            currentLines = []
        }

        for rawLine in text.components(separatedBy: "\n") {
            let (depth, content) = stripQuoteMarkers(rawLine)
            if content.trimmingCharacters(in: .whitespaces).isEmpty {
                flush()
                continue
            }
            if !currentLines.isEmpty && depth != currentDepth {
                flush()
            }
            currentDepth = depth
            currentLines.append(content)
        }
        flush()
        return paragraphs
    }

    private static func stripQuoteMarkers(_ line: String) -> (depth: Int, content: String) {
        var depth = 0
        var rest = Substring(line)
        while rest.first == ">" {
            depth += 1
            rest = rest.dropFirst()
            if rest.first == " " { rest = rest.dropFirst() }
        }
        return (depth, String(rest))
    }
}

/// Renders parsed plaintext with paragraph spacing and indented, color-differentiated
/// quote paragraphs - visually modeled after the `blockquote` styling in HTMLMessageView,
/// so that read HTML and plaintext mails feel consistent.
struct QuoteFormattedText: View {
    private let paragraphs: [QuoteParagraph]

    init(_ text: String) {
        paragraphs = QuoteFormatting.parseParagraphs(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(paragraphs) { paragraph in
                if paragraph.depth > 0 {
                    HStack(alignment: .top, spacing: 8) {
                        Rectangle()
                            .fill(Color(.systemGray3))
                            .frame(width: 2)
                        Text(paragraph.text)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.leading, CGFloat(paragraph.depth - 1) * 12)
                } else {
                    Text(paragraph.text)
                        .font(.body)
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
