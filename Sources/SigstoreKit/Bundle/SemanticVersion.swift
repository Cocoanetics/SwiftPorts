import Foundation

/// The `golang.org/x/mod/semver` subset bundle media types need:
/// `vMAJOR[.MINOR[.PATCH]][-prerelease][+build]`, where a missing minor or
/// patch counts as zero.
enum SemanticVersion {
    private struct Parsed {
        var numbers: [String]
        var prerelease: String
    }

    static func isValid(_ version: String) -> Bool {
        parse(version) != nil
    }

    /// -1, 0 or 1. An invalid version sorts before every valid one, and
    /// two invalid versions are equal.
    static func compare(_ lhs: String, _ rhs: String) -> Int {
        let left = parse(lhs), right = parse(rhs)
        switch (left, right) {
        case (nil, nil): return 0
        case (nil, _): return -1
        case (_, nil): return 1
        case let (left?, right?):
            for index in 0..<3 {
                let order = compareNumeric(left.numbers[index], right.numbers[index])
                if order != 0 { return order }
            }
            return comparePrerelease(left.prerelease, right.prerelease)
        }
    }

    private static func parse(_ version: String) -> Parsed? {
        guard version.hasPrefix("v") else { return nil }
        var rest = Substring(version.dropFirst())
        if let plus = rest.firstIndex(of: "+") {
            let build = rest[rest.index(after: plus)...]
            guard isIdentifierList(build) else { return nil }
            rest = rest[..<plus]
        }
        var prerelease = ""
        if let dash = rest.firstIndex(of: "-") {
            let tail = rest[rest.index(after: dash)...]
            guard isIdentifierList(tail) else { return nil }
            prerelease = String(tail)
            rest = rest[..<dash]
        }
        let parts = rest.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard (1...3).contains(parts.count), parts.allSatisfy(isNumber) else { return nil }
        // A shorthand (`v1`, `v1.2`) may not carry a prerelease or build.
        if parts.count < 3, !prerelease.isEmpty || version.contains("+") { return nil }
        return Parsed(numbers: parts + Array(repeating: "0", count: 3 - parts.count), prerelease: prerelease)
    }

    private static func isNumber(_ text: String) -> Bool {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return text == "0" || !text.hasPrefix("0")
    }

    private static func isIdentifierList(_ text: Substring) -> Bool {
        let identifiers = text.split(separator: ".", omittingEmptySubsequences: false)
        return !identifiers.isEmpty && identifiers.allSatisfy { identifier in
            !identifier.isEmpty && identifier.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    private static func compareNumeric(_ lhs: String, _ rhs: String) -> Int {
        if lhs.count != rhs.count { return lhs.count < rhs.count ? -1 : 1 }
        return lhs == rhs ? 0 : (lhs < rhs ? -1 : 1)
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Int {
        if lhs == rhs { return 0 }
        if lhs.isEmpty { return 1 }
        if rhs.isEmpty { return -1 }
        let left = lhs.split(separator: "."), right = rhs.split(separator: ".")
        for (l, r) in zip(left, right) where l != r {
            let lNumeric = l.allSatisfy(\.isNumber), rNumeric = r.allSatisfy(\.isNumber)
            switch (lNumeric, rNumeric) {
            case (true, true): return compareNumeric(String(l), String(r))
            case (true, false): return -1
            case (false, true): return 1
            case (false, false): return l < r ? -1 : 1
            }
        }
        return left.count < right.count ? -1 : (left.count == right.count ? 0 : 1)
    }
}
