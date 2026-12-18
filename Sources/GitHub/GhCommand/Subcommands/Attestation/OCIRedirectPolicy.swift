import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ShellKit

/// Match go-containerregistry's credential boundaries and literal-IP SSRF guards.
final class OCIRedirectPolicy: NSObject, URLSessionTaskDelegate {
    let origin: URL
    let realmRegistry: String?
    let insecure: Bool

    init(origin: URL, realmRegistry: String?, insecure: Bool) {
        self.origin = origin
        self.realmRegistry = realmRegistry
        self.insecure = insecure
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let url = request.url else { return nil }
        do { try await Shell.authorize(url) } catch { return nil }
        if let realmRegistry {
            guard (try? Self.validateRealm(url, registry: realmRegistry, insecure: insecure)) != nil else { return nil }
        } else if url.host != origin.host, Self.isPrivateAddress(url.host ?? "") { return nil }
        var safe = request
        if url.host != origin.host || url.port != origin.port || url.scheme != origin.scheme {
            safe.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return safe
    }

    static func validateRealm(_ url: URL, registry: String, insecure: Bool) throws {
        guard url.scheme == "https" || (insecure && url.scheme == "http") else {
            throw AttestationError("invalid realm in www-authenticate: realm scheme \"\(url.scheme ?? "")\" "
                + "not allowed; must be https (or http for insecure registries)")
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host else {
            throw AttestationError("invalid realm in www-authenticate: missing host")
        }
        let authority = host + (components.port.map { ":\($0)" } ?? "")
        if authority != registry, isPrivateAddress(host) {
            throw AttestationError("invalid realm in www-authenticate: realm host \"\(host)\" "
                + "is a private or link-local address")
        }
    }

    static func isPrivateAddress(_ host: String) -> Bool {
        let value = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if value.contains(":") {
            return value == "::1" || value == "::" || value.hasPrefix("fc") || value.hasPrefix("fd")
                || value.hasPrefix("fe8") || value.hasPrefix("fe9") || value.hasPrefix("fea") || value.hasPrefix("feb")
                || (value.hasPrefix("::ffff:") && isPrivateAddress(String(value.dropFirst(7))))
        }
        let octets = value.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        return [0, 10, 127].contains(octets[0]) || (octets[0] == 169 && octets[1] == 254)
            || (octets[0] == 172 && (16...31).contains(octets[1])) || (octets[0] == 192 && octets[1] == 168)
    }
}
