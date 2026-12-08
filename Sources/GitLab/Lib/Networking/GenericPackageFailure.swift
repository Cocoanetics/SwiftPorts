import Foundation

/// Only fixed diagnostics, numeric codes/counts and the configured authority may reach public error payloads.
/// In particular, do not wrap an arbitrary NSError (its userInfo can contain secrets).
enum GenericPackageFailure: Error, LocalizedError {
    case invalidRoute
    case invalidCredential
    case redirectRejected
    case authorizationDenied
    case invalidResponse
    case network(code: Int, upload: Bool)

    var apiError: APIError { .transport(underlying: self) }

    var errorDescription: String? {
        switch self {
        case .invalidRoute: return "Invalid generic-package host or path components."
        case .invalidCredential: return "Invalid generic-package credential header."
        case .redirectRejected: return "Generic-package redirect rejected."
        case .authorizationDenied: return "Generic-package network access denied."
        case .invalidResponse: return "Invalid generic-package response."
        case .network(let code, let upload):
            let suffix = upload
                ? " Upload outcome may be unknown; download and compare bytes before publishing again."
                : ""
            return "Generic-package transport failed (code \(code)).\(suffix)"
        }
    }

    static func http(_ status: Int, url: URL, uploadByteCount: Int?) -> APIError {
        // The original route is validated before transfer. Never use a redirected
        // storage URL, response text or any private path components here.
        var safe = URLComponents()
        safe.scheme = url.scheme
        safe.host = url.host
        safe.port = url.port
        safe.path = "/api/v4/packages/generic"
        guard let safeURL = safe.url else { return invalidRoute.apiError }
        if status == 413, let uploadByteCount {
            let message = "Generic-package request body (\(uploadByteCount) bytes) exceeded a size limit."
                + " A reverse proxy body limit may be the cause."
            return .http(status: status, message: message, url: safeURL)
        }
        switch status {
        case 401: return .unauthenticated(url: safeURL)
        case 404: return .notFound(url: safeURL)
        default: return .http(status: status, message: "Generic-package request failed", url: safeURL)
        }
    }
}
