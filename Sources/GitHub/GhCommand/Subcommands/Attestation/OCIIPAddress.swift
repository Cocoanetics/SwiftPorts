import Foundation

/// go-containerregistry v0.22.1's ipaddr.Parse: literal addresses only, including
/// inet_aton IPv4 spellings, IPv6 zones and IPv4-mapped IPv6. Never resolves DNS.
enum OCIIPAddress {
    static func isPrivateOrLinkLocal(_ host: String) -> Bool {
        let literal = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        let value = String(literal.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)[0])
        if !value.contains(":") {
            return legacyIPv4(value).map(privateIPv4) ?? false
        }
        guard let groups = ipv6(value) else { return false }
        if groups.prefix(5).allSatisfy({ $0 == 0 }), groups[5] == 0xffff {
            return privateIPv4(UInt32(groups[6]) << 16 | UInt32(groups[7]))
        }
        let first = groups[0]
        return (groups.dropLast().allSatisfy { $0 == 0 } && groups[7] <= 1)
            || first & 0xfe00 == 0xfc00 || first & 0xffc0 == 0xfe80 || first & 0xff0f == 0xff02
    }

    private static func privateIPv4(_ address: UInt32) -> Bool {
        let first = address >> 24, second = address >> 16 & 0xff
        return address == 0 || first == 127 || first == 10
            || (first == 172 && (16...31).contains(second)) || (first == 192 && second == 168)
            || (first == 169 && second == 254) || address >> 8 == 0xe00000
    }

    private static func legacyIPv4(_ value: String) -> UInt32? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var address: UInt32 = 0
        for (index, part) in parts.enumerated() {
            let bits = index == parts.count - 1 ? 8 * (4 - index) : 8
            guard let number = ipv4Part(String(part)), UInt64(number) < UInt64(1) << bits else { return nil }
            address |= index == parts.count - 1 ? number : number << (8 * (3 - index))
        }
        return address
    }

    /// strconv.ParseUint(part, 0, bits): prefixes select hex/binary/octal,
    /// otherwise decimal; underscores are allowed between digits or after a prefix.
    private static func ipv4Part(_ text: String) -> UInt32? {
        var digits = text.lowercased(), radix = 10, prefixed = false
        for (prefix, base) in [("0x", 16), ("0b", 2), ("0o", 8), ("0", 8)] where digits.hasPrefix(prefix) {
            if prefix == "0", digits.count == 1 { break }
            digits.removeFirst(prefix.count)
            radix = base
            prefixed = true
            break
        }
        if prefixed, digits.hasPrefix("_") { digits.removeFirst() }
        let alphabet = String("0123456789abcdef".prefix(radix))
        let groups = digits.split(separator: "_", omittingEmptySubsequences: false)
        guard groups.allSatisfy({ !$0.isEmpty && $0.allSatisfy(alphabet.contains) }) else { return nil }
        return UInt32(groups.joined(), radix: radix)
    }

    private static func ipv6(_ text: String) -> [UInt16]? {
        var value = text
        if value.contains(".") {
            guard let colon = value.lastIndex(of: ":") else { return nil }
            let dotted = value[value.index(after: colon)...].split(separator: ".", omittingEmptySubsequences: false)
            guard dotted.count == 4, dotted.allSatisfy({ part in
                !part.isEmpty && (part.count == 1 || part.first != "0")
                    && part.allSatisfy({ $0 >= "0" && $0 <= "9" }) && UInt8(part) != nil
            }) else { return nil }
            let octets = dotted.compactMap { UInt16($0) }
            value = String(value[...colon]) + String(octets[0] << 8 | octets[1], radix: 16) + ":"
                + String(octets[2] << 8 | octets[3], radix: 16)
        }
        let sides = value.components(separatedBy: "::")
        guard sides.count <= 2 else { return nil }
        func groups(_ side: String) -> [UInt16]? {
            if side.isEmpty { return [] }
            let parts = side.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && $0.count <= 4 && $0.allSatisfy({
                "0123456789abcdefABCDEF".contains($0)
            }) }) else { return nil }
            return parts.compactMap { UInt16($0, radix: 16) }
        }
        guard let left = groups(sides[0]) else { return nil }
        if sides.count == 1 { return left.count == 8 ? left : nil }
        guard let right = groups(sides[1]), left.count + right.count < 8 else { return nil }
        return left + Array(repeating: 0, count: 8 - left.count - right.count) + right
    }
}
