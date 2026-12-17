import Foundation

/// JSON literals the way gh's Go encoders write them, so `--format json`
/// and `gh attestation download` output compare byte for byte.
///
/// Two encoders are involved upstream: protobuf's `protojson` (bundles,
/// in-toto statements) and `encoding/json` (everything else). They agree
/// on control characters; `encoding/json` additionally escapes U+2028 and
/// U+2029 always, and `<`, `>`, `&` unless HTML escaping is turned off.
public enum JSONText {
    /// A string literal as `protojson` writes it.
    public static func protoString(_ string: String) -> String {
        quoted(string, goExtras: false, escapeHTML: false)
    }

    /// A string literal as `encoding/json` writes it.
    public static func goString(_ string: String, escapeHTML: Bool) -> String {
        quoted(string, goExtras: true, escapeHTML: escapeHTML)
    }

    /// Applies `encoding/json`'s HTML escaping to already encoded JSON —
    /// what `json.Marshal` does to the `json.RawMessage` it compacts.
    /// Only string contents can hold these characters.
    public static func htmlEscaped(_ json: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in json.unicodeScalars {
            switch scalar {
            case "<": out.append(contentsOf: "\\u003c".unicodeScalars)
            case ">": out.append(contentsOf: "\\u003e".unicodeScalars)
            case "&": out.append(contentsOf: "\\u0026".unicodeScalars)
            case "\u{2028}": out.append(contentsOf: "\\u2028".unicodeScalars)
            case "\u{2029}": out.append(contentsOf: "\\u2029".unicodeScalars)
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    private static func quoted(_ string: String, goExtras: Bool, escapeHTML: Bool) -> String {
        var out = String.UnicodeScalarView()
        out.append("\"")
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out.append(contentsOf: "\\\"".unicodeScalars)
            case "\\": out.append(contentsOf: "\\\\".unicodeScalars)
            case "\u{08}": out.append(contentsOf: "\\b".unicodeScalars)
            case "\u{0C}": out.append(contentsOf: "\\f".unicodeScalars)
            case "\n": out.append(contentsOf: "\\n".unicodeScalars)
            case "\r": out.append(contentsOf: "\\r".unicodeScalars)
            case "\t": out.append(contentsOf: "\\t".unicodeScalars)
            case "<", ">", "&":
                if escapeHTML {
                    out.append(contentsOf: unicodeEscape(scalar.value).unicodeScalars)
                } else {
                    out.append(scalar)
                }
            case "\u{2028}", "\u{2029}":
                if goExtras {
                    out.append(contentsOf: unicodeEscape(scalar.value).unicodeScalars)
                } else {
                    out.append(scalar)
                }
            default:
                if scalar.value < 0x20 {
                    out.append(contentsOf: unicodeEscape(scalar.value).unicodeScalars)
                } else {
                    out.append(scalar)
                }
            }
        }
        out.append("\"")
        return String(out)
    }

    private static func unicodeEscape(_ value: UInt32) -> String {
        let hex = String(value, radix: 16)
        return "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
    }

    /// A float64 as `protojson` and `encoding/json` print it: shortest
    /// round-trip digits, plain notation unless the magnitude is below
    /// 1e-6 or at least 1e21, and `e-07` shortened to `e-7`.
    public static func goFloat(_ value: Double) -> String {
        guard value.isFinite else { return value.isNaN ? "\"NaN\"" : (value < 0 ? "\"-Infinity\"" : "\"Infinity\"") }
        if value == 0 { return value.sign == .minus ? "-0" : "0" }
        let sign = value < 0 ? "-" : ""
        let magnitude = Swift.abs(value)
        var text = "\(magnitude)"
        var exponent = 0
        if let marker = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            exponent = Int(text[text.index(after: marker)...]) ?? 0
            text = String(text[..<marker])
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        let integerPart = String(parts[0])
        let fractionPart = parts.count > 1 ? String(parts[1]) : ""
        var digits = integerPart + fractionPart
        var point = integerPart.count + exponent
        while digits.count > 1, digits.hasPrefix("0") {
            digits.removeFirst()
            point -= 1
        }
        while digits.count > 1, digits.hasSuffix("0") {
            digits.removeLast()
        }
        if magnitude < 1e-6 || magnitude >= 1e21 {
            let mantissa = digits.count > 1 ? "\(digits.prefix(1)).\(digits.dropFirst())" : digits
            let power = point - 1
            var exponentText = String(Swift.abs(power))
            if exponentText.count < 2 { exponentText = "0" + exponentText }
            if power < 0, exponentText.count == 2, exponentText.hasPrefix("0") {
                exponentText.removeFirst()
            }
            return "\(sign)\(mantissa)e\(power < 0 ? "-" : "+")\(exponentText)"
        }
        if point <= 0 {
            return "\(sign)0.\(String(repeating: "0", count: -point))\(digits)"
        }
        if point >= digits.count {
            return "\(sign)\(digits)\(String(repeating: "0", count: point - digits.count))"
        }
        let split = digits.index(digits.startIndex, offsetBy: point)
        return "\(sign)\(digits[..<split]).\(digits[split...])"
    }
}
