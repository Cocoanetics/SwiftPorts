import Foundation

/// A generic-package token. An explicit credential overrides `Configuration.token`.
/// Values are sent only in the selected header, never as URL parameters.
public enum GenericPackageCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case privateToken(String)
    case deployToken(String)
    case jobToken(String)

    public var description: String { "GenericPackageCredential([redacted])" }
    public var debugDescription: String { description }

    var header: (name: String, value: String) {
        switch self {
        case .privateToken(let token): return ("PRIVATE-TOKEN", token)
        case .deployToken(let token): return ("DEPLOY-TOKEN", token)
        case .jobToken(let token): return ("JOB-TOKEN", token)
        }
    }

    func validate() throws {
        guard !header.value.isEmpty,
              header.value.utf8.allSatisfy({ (32...126).contains($0) }) else {
            throw GenericPackageFailure.invalidCredential.apiError
        }
    }
}
