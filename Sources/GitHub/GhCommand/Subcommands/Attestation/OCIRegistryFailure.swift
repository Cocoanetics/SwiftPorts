import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import SigstoreKit

/// Distribution error responses retain their codes for gh's auth diagnostics.
struct OCIRegistryFailure: Error, LocalizedError {
    let message: String
    let codes: [String]
    var errorDescription: String? { message }

    init(url: URL, status: Int, body: Data) {
        let errors = (try? JSONValue.parse(body))?.objectValue?["errors"]?.arrayValue ?? []
        codes = errors.compactMap { $0.objectValue?["code"]?.stringValue }
        let descriptions = errors.map { item in
            let code = item.objectValue?["code"]?.stringValue ?? "UNKNOWN"
            let text = item.objectValue?["message"]?.stringValue ?? ""
            return "\(code): \(text)"
        }
        message = "GET \(url.absoluteString): " + (descriptions.isEmpty
            ? "unexpected status code \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))"
            : descriptions.joined(separator: "; "))
    }
}
