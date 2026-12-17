import Foundation

/// Go's `json.Compact`: the document with insignificant whitespace
/// removed and everything else — member order, escapes, number spelling —
/// left as written. The input must be valid JSON.
public enum JSONCompact {
    public static func compact(_ data: Data) throws -> Data {
        _ = try JSONValue.parse(data)
        var out = Data()
        out.reserveCapacity(data.count)
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                out.append(byte)
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0D:
                continue
            case UInt8(ascii: "\""):
                inString = true
                out.append(byte)
            default:
                out.append(byte)
            }
        }
        return out
    }
}
