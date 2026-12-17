import Foundation

/// An error from parsing or verifying Sigstore material. The message
/// follows sigstore-go's wording, including its `context: cause` chaining,
/// so a caller printing it reads what upstream would print.
public struct SigstoreError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    /// `context: <underlying message>` — Go's `fmt.Errorf("%s: %w", …)`.
    public init(_ context: String, _ underlying: Error) {
        self.message = "\(context): \(Self.text(of: underlying))"
    }

    public var description: String { message }
    public var errorDescription: String? { message }

    static func text(of error: Error) -> String {
        if let sigstore = error as? SigstoreError { return sigstore.message }
        return String(describing: error)
    }
}
