import Foundation

extension JSONValue {
    /// Canonical JSON as TUF signs it (go-securesystemslib `cjson`): keys
    /// sorted bytewise, no whitespace, only `"` and `\` escaped in strings,
    /// integers only.
    public func canonicalText() throws -> String {
        var out = ""
        try writeCanonical(into: &out)
        return out
    }

    private func writeCanonical(into out: inout String) throws {
        switch self {
        case .null: out += "null"
        case .bool(let value): out += value ? "true" : "false"
        case .number(let text):
            guard Int64(text) != nil || UInt64(text) != nil else {
                throw SigstoreError("can't canonicalize floating point number \(text)")
            }
            out += text
        case .string(let string): out += Self.canonicalString(string)
        case .array(let elements):
            out += "["
            for (index, element) in elements.enumerated() {
                if index > 0 { out += "," }
                try element.writeCanonical(into: &out)
            }
            out += "]"
        case .object(let members):
            out += "{"
            for (index, key) in Self.sortedKeys(members).enumerated() {
                if index > 0 { out += "," }
                out += Self.canonicalString(key)
                out += ":"
                try members[key]!.writeCanonical(into: &out)
            }
            out += "}"
        }
    }

    private static func canonicalString(_ string: String) -> String {
        "\"" + string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Keys in Go's `sort.Strings` order (bytewise UTF-8).
    static func sortedKeys(_ members: [String: JSONValue]) -> [String] {
        members.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// The value as `protojson` writes a `google.protobuf.Struct` /
    /// `Value`: map keys sorted, numbers re-printed as float64.
    public func protoStructText() -> String {
        var out = ""
        writeProtoStruct(into: &out)
        return out
    }

    private func writeProtoStruct(into out: inout String) {
        switch self {
        case .null: out += "null"
        case .bool(let value): out += value ? "true" : "false"
        case .number(let text): out += JSONText.goFloat(Double(text) ?? 0)
        case .string(let string): out += JSONText.protoString(string)
        case .array(let elements):
            out += "["
            for (index, element) in elements.enumerated() {
                if index > 0 { out += "," }
                element.writeProtoStruct(into: &out)
            }
            out += "]"
        case .object(let members):
            out += "{"
            for (index, key) in Self.sortedKeys(members).enumerated() {
                if index > 0 { out += "," }
                out += JSONText.protoString(key)
                out += ":"
                members[key]!.writeProtoStruct(into: &out)
            }
            out += "}"
        }
    }

    /// Compact JSON with sorted keys and `encoding/json` string escaping —
    /// how Go re-encodes a decoded `map[string]any`.
    public func compactText(escapeHTML: Bool = false) -> String {
        var out = ""
        writeCompact(into: &out, escapeHTML: escapeHTML)
        return out
    }

    private func writeCompact(into out: inout String, escapeHTML: Bool) {
        switch self {
        case .null: out += "null"
        case .bool(let value): out += value ? "true" : "false"
        case .number(let text): out += text
        case .string(let string): out += JSONText.goString(string, escapeHTML: escapeHTML)
        case .array(let elements):
            out += "["
            for (index, element) in elements.enumerated() {
                if index > 0 { out += "," }
                element.writeCompact(into: &out, escapeHTML: escapeHTML)
            }
            out += "]"
        case .object(let members):
            out += "{"
            for (index, key) in Self.sortedKeys(members).enumerated() {
                if index > 0 { out += "," }
                out += JSONText.goString(key, escapeHTML: escapeHTML)
                out += ":"
                members[key]!.writeCompact(into: &out, escapeHTML: escapeHTML)
            }
            out += "}"
        }
    }
}
