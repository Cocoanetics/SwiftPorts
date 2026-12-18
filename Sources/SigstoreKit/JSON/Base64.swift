import Foundation

/// Base64 the way the Go side reads and writes it.
enum Base64 {
    /// protojson's bytes decoding: standard or URL-safe alphabet, with or
    /// without `=` padding.
    static func decodeLenient(_ text: String) -> Data? {
        var normalized = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        if normalized.contains("=") {
            return Data(base64Encoded: normalized)
        }
        let remainder = normalized.utf8.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { normalized += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: normalized)
    }

    /// Go's `base64.StdEncoding.DecodeString`: padded standard alphabet only.
    static func decodeStandard(_ text: String) -> Data? {
        guard text.utf8.count % 4 == 0,
              !text.contains("-"), !text.contains("_")
        else { return nil }
        return Data(base64Encoded: text)
    }
}
