/// sigstore-go's denial-of-service bounds (`internal/limits` and
/// `verify/signature.go`).
enum Limits {
    static let maxAllowedTlogEntries = 32
    static let maxAllowedTimestamps = 32
    static let maxAllowedSubjects = 1024
    static let maxAllowedSubjectDigests = 32
}
