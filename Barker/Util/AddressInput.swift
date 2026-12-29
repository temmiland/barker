import Foundation

/// Reads the address fields of Compose and works out whom a reply goes to.
enum AddressInput {
    /// The addresses in `raw`, separated by commas or semicolons. Pasted entries such as
    /// `Anna <anna@example.com>` or `"Doe, John" <john@example.com>` are taken apart into
    /// name and address: everything after this treats `email` as the bare address.
    static func parse(_ raw: String) -> [EmailAddress] {
        var entries: [Substring] = []
        var start = raw.startIndex
        for index in delimiters(in: raw) {
            entries.append(raw[start..<index])
            start = raw.index(after: index)
        }
        entries.append(raw[start...])
        return entries
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map(address(from:))
    }

    /// The last separator between two addresses - what follows it is still being typed.
    static func lastDelimiter(in raw: String) -> String.Index? {
        delimiters(in: raw).last
    }

    /// Whether `address` can be sent to at all. Not a full check - the server has the
    /// final say - but enough to catch a half-typed or wrongly separated entry.
    static func isPlausible(_ address: EmailAddress) -> Bool {
        guard let email = address.email, let at = email.lastIndex(of: "@"),
              at != email.startIndex, email.index(after: at) != email.endIndex else { return false }
        return !email.contains { $0.isWhitespace || "<>,;\"".contains($0) }
    }

    /// Whom a reply to `original` goes to. `own` are the lowercased addresses of the
    /// replying account. Nobody is listed twice, and a reply to a mail the user sent goes
    /// to its recipients rather than back to the user.
    static func replyRecipients(
        to original: Email, all: Bool, own: Set<String>
    ) -> (to: [String], cc: [String]) {
        func addresses(_ list: [EmailAddress]?) -> [String] {
            (list ?? []).compactMap(\.email)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        var seen = Set<String>()
        func unseen(_ list: [String]) -> [String] {
            list.filter { seen.insert($0.lowercased()).inserted }
        }
        func isOwn(_ address: String) -> Bool { own.contains(address.lowercased()) }

        let replyTo = addresses(original.replyTo)
        var targets = replyTo.isEmpty ? addresses(original.from) : replyTo
        if targets.allSatisfy(isOwn) {
            let recipients = addresses(original.to).filter { !isOwn($0) }
            if !recipients.isEmpty { targets = recipients }
        }
        let to = unseen(targets)
        guard all else { return (to, []) }
        let others = (addresses(original.to) + addresses(original.cc)).filter { !isOwn($0) }
        return (to, unseen(others))
    }

    /// Commas and semicolons outside of quotes and angle brackets.
    private static func delimiters(in raw: String) -> [String.Index] {
        var result: [String.Index] = []
        var isQuoted = false
        var isEscaped = false
        var isBracketed = false
        for index in raw.indices {
            let character = raw[index]
            if isEscaped {
                isEscaped = false
            } else if isQuoted {
                if character == "\\" { isEscaped = true }
                if character == "\"" { isQuoted = false }
            } else {
                switch character {
                case "\"": isQuoted = true
                case "<": isBracketed = true
                case ">": isBracketed = false
                case ",", ";": if !isBracketed { result.append(index) }
                default: break
                }
            }
        }
        return result
    }

    private static func address(from entry: String) -> EmailAddress {
        guard entry.hasSuffix(">"), let open = entry.lastIndex(of: "<") else {
            return EmailAddress(name: nil, email: entry)
        }
        let email = entry[entry.index(after: open)...].dropLast()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var name = entry[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
            name = String(name.dropFirst().dropLast())
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        return EmailAddress(name: name.isEmpty ? nil : name, email: email)
    }
}
