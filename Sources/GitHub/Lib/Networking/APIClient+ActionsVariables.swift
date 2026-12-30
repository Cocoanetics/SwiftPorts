import Foundation
import HTTPTypes

extension APIClient {
    /// One repository variable
    /// (`GET /repos/{o}/{r}/actions/variables/{name}`).
    ///
    /// Throws ``APIError/notFound(url:)`` on a 404, which GitHub sends both
    /// for a variable that does not exist and to a token that may not read
    /// variables. ``actionsVariables(repo:)`` tells the two apart.
    public func actionsVariable(
        repo: RepositoryReference,
        name: String
    ) async throws -> ActionsVariable {
        try await get("\(Self.actionsVariablesPath(repo))/\(name)")
    }

    /// Every repository variable (`GET /repos/{o}/{r}/actions/variables`),
    /// following `Link: rel="next"` to the last page.
    public func actionsVariables(
        repo: RepositoryReference
    ) async throws -> [ActionsVariable] {
        var url: URL? = makeURL(
            path: Self.actionsVariablesPath(repo),
            query: [URLQueryItem(name: "per_page", value: "100")])
        var collected: [ActionsVariable] = []
        while let next = url {
            try Task.checkCancellation()
            let response = try await raw(method: .get, path: next.absoluteString)
            let page = try decode(ActionsVariableList.self, from: response)
            collected.append(contentsOf: page.variables)
            url = response.nextPageURL
        }
        return collected
    }

    /// Creates a repository variable
    /// (`POST /repos/{o}/{r}/actions/variables`).
    ///
    /// Never overwrites: when the name is taken, GitHub's 409 is thrown as
    /// ``APIError/http(status:message:url:)``.
    public func createActionsVariable(
        repo: RepositoryReference,
        name: String,
        value: String
    ) async throws {
        try await send(
            method: .post,
            path: Self.actionsVariablesPath(repo),
            body: ActionsVariableCreateRequest(name: name, value: value))
    }

    /// Replaces the value of an existing repository variable
    /// (`PATCH /repos/{o}/{r}/actions/variables/{name}`).
    public func updateActionsVariable(
        repo: RepositoryReference,
        name: String,
        value: String
    ) async throws {
        try await send(
            method: .patch,
            path: "\(Self.actionsVariablesPath(repo))/\(name)",
            body: ActionsVariableUpdateRequest(value: value))
    }

    /// Deletes a repository variable
    /// (`DELETE /repos/{o}/{r}/actions/variables/{name}`).
    public func deleteActionsVariable(
        repo: RepositoryReference,
        name: String
    ) async throws {
        try await delete("\(Self.actionsVariablesPath(repo))/\(name)")
    }

    private static func actionsVariablesPath(_ repo: RepositoryReference) -> String {
        "repos/\(repo.slug)/actions/variables"
    }
}
