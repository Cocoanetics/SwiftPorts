import Foundation

extension APIClient {
    /// Runs a `manual` job (`POST /projects/:id/jobs/:job_id/play`), as
    /// `glab ci trigger` does.
    public func playJob(
        projectIDOrEncodedPath project: String,
        jobID: Int,
        variables: [PipelineCreateRequest.Variable] = []
    ) async throws -> Job {
        try await send(
            method: .post,
            path: "projects/\(project)/jobs/\(jobID)/play",
            body: JobPlayRequest(variables: variables))
    }

    /// Runs a `manual` job by repository reference.
    public func playJob(
        project: RepositoryReference,
        jobID: Int,
        variables: [PipelineCreateRequest.Variable] = []
    ) async throws -> Job {
        try await playJob(
            projectIDOrEncodedPath: project.encodedPath,
            jobID: jobID,
            variables: variables)
    }
}
