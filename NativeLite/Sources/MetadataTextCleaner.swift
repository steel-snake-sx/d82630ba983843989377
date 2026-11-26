import Foundation

/// Normalizes catalog descriptions, episode titles, and stream quality labels
/// by removing BBCode (`[character=...]...[/character]`), HTML tags (`<span>`, `<img>`),
/// and HTML entities (`&quot;`, `&mdash;`, `&#...;`).
enum MetadataTextCleaner {
    static func clean(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        var text = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Convert line-break / paragraph HTML & BBCode markers before stripping tags.
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>|</p>|</div>|\[br\]"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)\[img\][^\[]*\[/img\]"#, with: "", options: .regularExpression)

        // Strip Shikimori & generic BBCode tags while preserving their inner readable text.
        text = text.replacingOccurrences(
            of: #"\[/?(?:character|anime|manga|person|ranobe|url|b|i|u|s|spoiler|quote|center|right|left|size|color|code|list)(?:=[^\]]*)?\]"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )

        // Strip HTML tags.
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)

        // Decode entities (after stripping tags so `&lt;` stays readable text instead of becoming a tag).
        text = decodeHTMLEntities(text)

        // Normalize per-line horizontal whitespace and limit blank lines.
        let lines = text
            .components(separatedBy: "\n")
            .map { line in
                line.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
        text = lines.joined(separator: "\n")
        text = text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanQualityLabel(_ raw: String) -> String {
        let tag = #"<(?:!--[\s\S]*?--|/?[a-zA-Z][\w:-]*(?:[^"'<>]|"[^"]*"|'[^']*')*)>"#
        var text = raw
        // Labels can contain markup encoded once by the provider and again by
        // its JSON/HTML adapter. Strip decoded markup before displaying it.
        for _ in 0..<3 {
            let next = decodeHTMLEntities(text.replacingOccurrences(of: tag, with: " ", options: .regularExpression))
            if next == text { break }
            text = next
        }
        text = text.replacingOccurrences(of: tag, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
        let named: [(String, String)] = [
            ("&nbsp;", " "),
            ("&#160;", " "),
            ("&quot;", "\""),
            ("&apos;", "'"),
            ("&#39;", "'"),
            ("&#039;", "'"),
            ("&laquo;", "«"),
            ("&raquo;", "»"),
            ("&mdash;", "—"),
            ("&ndash;", "–"),
            ("&hellip;", "…"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&amp;", "&")
        ]
        for (entity, replacement) in named {
            if out.localizedCaseInsensitiveContains(entity) {
                out = out.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
            }
        }
        guard out.contains("&#"),
              let regex = try? NSRegularExpression(pattern: #"&#(x[0-9a-fA-F]+|\d+);"#) else {
            return out
        }
        let ns = out as NSString
        let matches = regex.matches(in: out, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return out }
        let mutable = NSMutableString(string: out)
        for match in matches.reversed() {
            let code = ns.substring(with: match.range(at: 1))
            let scalarValue: UInt32? = if code.hasPrefix("x") || code.hasPrefix("X") {
                UInt32(code.dropFirst(), radix: 16)
            } else {
                UInt32(code, radix: 10)
            }
            if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                mutable.replaceCharacters(in: match.range, with: String(scalar))
            }
        }
        return mutable as String
    }
}
