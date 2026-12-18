import Foundation

/// WWW-Authenticate's quoted parameter syntax (commas may occur in values).
struct OCIRegistryChallenge {
    let scheme: String
    let parameters: [String: String]

    init?(_ header: String) {
        guard let start = header.range(of: #"\b(Bearer|Basic)\b"#, options: [.regularExpression, .caseInsensitive])
        else { return nil }
        scheme = header[start].lowercased()
        let text = String(header[start.upperBound...])
        let regex = try? NSRegularExpression(pattern: #"([a-zA-Z_]+)\s*=\s*(?:"((?:\\.|[^"\\])*)"|([^\s,]+))"#)
        var fields: [String: String] = [:]
        for match in regex?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
            let valueRange = Range(match.range(at: 2), in: text) ?? Range(match.range(at: 3), in: text)
            guard let key = Range(match.range(at: 1), in: text), let value = valueRange else { continue }
            fields[text[key].lowercased()] = String(text[value])
                .replacingOccurrences(of: #"\""#, with: "\"").replacingOccurrences(of: #"\\"#, with: #"\"#)
        }
        parameters = fields
    }
}
