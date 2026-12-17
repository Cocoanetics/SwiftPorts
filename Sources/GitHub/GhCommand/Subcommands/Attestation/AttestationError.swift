import Foundation

/// An error carrying the exact text upstream gh prints for it.
struct AttestationError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    /// `fmt.Errorf("<context>: %v", underlying)`.
    init(_ context: String, _ underlying: Error) {
        self.message = "\(context): \(Self.text(of: underlying))"
    }

    var description: String { message }
    var errorDescription: String? { message }

    static func text(of error: Error) -> String {
        switch error {
        case let attestation as AttestationError: return attestation.message
        case let custom as CustomStringConvertible: return custom.description
        default: return error.localizedDescription
        }
    }

    /// `api.ErrNoAttestationsFound`.
    static let noAttestationsFound = AttestationError("no attestations found")
}
