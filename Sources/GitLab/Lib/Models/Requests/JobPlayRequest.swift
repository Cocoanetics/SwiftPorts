import Foundation

/// Body for `POST /projects/:id/jobs/:job_id/play`.
public struct JobPlayRequest: Codable, Sendable {
    public var jobVariablesAttributes: [PipelineCreateRequest.Variable]?

    /// Empty `variables` are omitted from the encoded body.
    public init(variables: [PipelineCreateRequest.Variable] = []) {
        self.jobVariablesAttributes = variables.isEmpty ? nil : variables
    }
}
