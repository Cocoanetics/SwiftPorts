import Foundation

/// sigstore-go's `TimestampVerificationResult`: a time an observer (a
/// transparency log or a timestamp authority) vouched for.
public struct VerifiedTimestamp: Sendable, Equatable {
    /// `Tlog` or `TimestampAuthority`.
    public var type: String
    public var uri: String
    public var timestamp: Date

    public init(type: String, uri: String, timestamp: Date) {
        self.type = type
        self.uri = uri
        self.timestamp = timestamp
    }

    /// Go prints a log's integrated time (`time.Unix`) in the local zone
    /// and an RFC 3161 generation time (parsed from UTC) in UTC.
    func json(localTimeZone: TimeZone, escapeHTML: Bool) -> String {
        let zone = type == "TimestampAuthority" ? TimeZone(secondsFromGMT: 0)! : localTimeZone
        return "{\"type\":\(JSONText.goString(type, escapeHTML: escapeHTML)),"
            + "\"uri\":\(JSONText.goString(uri, escapeHTML: escapeHTML)),"
            + "\"timestamp\":\"\(RFC3339.goString(timestamp, timeZone: zone))\"}"
    }
}
