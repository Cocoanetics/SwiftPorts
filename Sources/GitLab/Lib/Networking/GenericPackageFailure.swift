import Foundation

/// Only fixed diagnostics and numeric codes may reach public error payloads.
/// In particular, do not wrap an arbitrary NSError (its userInfo can contain secrets).
enum GenericPackageFailure: Error, LocalizedError {
    case invalidRoute
    case invalidCredential
    case redirectRejected
    case authorizationDenied
    case invalidResponse
    case network(code: Int, upload: Bool)

    static let safeURL = URL(string: "https://gitlab.invalid/api/v4/packages/generic")!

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

    static func http(_ status: Int) -> APIError {
        switch status {
        case 401: return .unauthenticated(url: safeURL)
        case 404: return .notFound(url: safeURL)
        default: return .http(status: status, message: "Generic-package request failed", url: safeURL)
        }
    }
}
