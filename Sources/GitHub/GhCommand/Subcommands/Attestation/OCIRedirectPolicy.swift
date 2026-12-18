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
    private let sandbox: Sandbox?

    init(origin: URL, realmRegistry: String?, insecure: Bool) {
        self.origin = origin
        self.realmRegistry = realmRegistry
        self.insecure = insecure
        // URLSession invokes delegates outside the caller's task-local shell.
        self.sandbox = Shell.current.sandbox
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let authorization = task.currentRequest?.value(forHTTPHeaderField: "Authorization")
        Task { completionHandler(await redirectedRequest(request, authorization: authorization)) }
    }

    private func redirectedRequest(_ request: URLRequest, authorization: String?) async -> URLRequest? {
        guard let url = request.url else { return nil }
        do { try await sandbox?.authorize(url) } catch { return nil }
        if let realmRegistry {
            guard (try? Self.validateRealm(url, registry: realmRegistry, insecure: insecure)) != nil else { return nil }
        } else if url.host != origin.host, Self.isPrivateAddress(url.host ?? "") { return nil }
        var safe = request
        if url.host != origin.host || url.port != origin.port || url.scheme != origin.scheme {
            safe.setValue(nil, forHTTPHeaderField: "Authorization")
        } else {
            // Darwin strips this from proposed redirects even on the same origin.
            // Read the preceding request, not the original, so a cross-origin
            // hop permanently drops credentials even if the chain returns here.
            safe.setValue(authorization, forHTTPHeaderField: "Authorization")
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
        OCIIPAddress.isPrivateOrLinkLocal(host)
    }
}
