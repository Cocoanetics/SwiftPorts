import Foundation

/// The distribution/reference parser followed by go-containerregistry's weak
/// name parsing, as used by gh 2.104.0. Keep the original name for display.
struct OCIReference: Sendable, Equatable {
    let original: String
    let registry: String
    let repository: String
    let identifier: String

    var context: String { registry + "/" + repository }
    var scope: String { "repository:\(repository):pull" }
    var isDigest: Bool { identifier.contains(":") }

    init(_ name: String) throws {
        let component = #"[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*"#
        let domainPart = #"(?:[a-zA-Z0-9]|[a-zA-Z0-9][a-zA-Z0-9-]*[a-zA-Z0-9])"#
        let domain = "(?:" + domainPart + "(?:\\." + domainPart + #")*|\[[a-fA-F0-9:]+\])(?::[0-9]+)?"#
        let pattern = "^((?:" + domain + "/)?" + component + "(?:/" + component
            + #")*)(?::([a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}))?"#
            + #"(?:@([A-Za-z][A-Za-z0-9]*(?:[-_+.][A-Za-z][A-Za-z0-9]*)*:[a-fA-F0-9]{32,}))?\z"#
        let regex = try NSRegularExpression(pattern: pattern)
        guard let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else {
            let lowercase = name.lowercased()
            let lowerMatches = regex.firstMatch(in: lowercase, range: NSRange(lowercase.startIndex..., in: lowercase))
            let reason = name.isEmpty ? "repository name must have at least one component"
                : lowerMatches != nil ? "repository name must be lowercase" : "invalid reference format"
            throw AttestationError("artifact \(name) is not a valid registry reference: \(reason)")
        }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: name).map { String(name[$0]) }
        }
        var path = group(1)!
        guard path.count <= 255 else {
            throw AttestationError("artifact \(name) is not a valid registry reference: "
                + "repository name must not be more than 255 characters")
        }
        var host = "index.docker.io"
        if let slash = path.firstIndex(of: "/") {
            let first = String(path[..<slash])
            if first == "localhost" || first.contains(".") || first.contains(":") {
                host = first == "docker.io" ? "index.docker.io" : first
                path = String(path[path.index(after: slash)...])
            }
        }
        if host == "index.docker.io", !path.contains("/") { path = "library/" + path }
        let digest = group(3)
        if let digest { try Self.validateDigest(digest, reference: name) }
        original = name
        registry = host
        repository = path
        identifier = digest ?? group(2) ?? "latest"
    }

    private static func validateDigest(_ digest: String, reference: String) throws {
        let parts = digest.split(separator: ":", maxSplits: 1).map(String.init)
        let length = ["sha256": 64, "sha384": 96, "sha512": 128][parts[0]]
        let reason: String?
        if length == nil { reason = "unsupported digest algorithm" }
        else if parts[1].count != length { reason = "invalid checksum digest length" }
        else if parts[1].range(of: "^[a-f0-9]+$", options: .regularExpression) == nil {
            reason = "invalid checksum digest format"
        } else { reason = nil }
        if let reason {
            throw AttestationError("artifact \(reference) is not a valid registry reference: \(reason)")
        }
    }

    /// go-containerregistry tries HTTPS first, with HTTP fallback for these
    /// local registries. A bare `localhost` (without a port) stays HTTPS.
    var allowsHTTP: Bool {
        let host = URL(string: "https://" + registry)?.host ?? registry
        if registry.hasPrefix("localhost:") || host.hasSuffix(".localhost")
            || host == "127.0.0.1" || host == "[::1]" || host == "::1" { return true }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
    }

    func url(_ path: String, scheme: String = "https") -> URL {
        URL(string: "\(scheme)://\(registry)/v2/\(path)")!
    }
}
