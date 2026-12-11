import Foundation

/// One entry of a job's `artifacts` array — the archive, metadata,
/// trace and report files GitLab stores for the job. `fileType` stays
/// a plain string so report kinds added by newer GitLab versions still
/// decode.
public struct JobArtifact: Codable, Sendable {
    public let fileType: String
    public let size: Int?
    public let filename: String
    public let fileFormat: String?
}
