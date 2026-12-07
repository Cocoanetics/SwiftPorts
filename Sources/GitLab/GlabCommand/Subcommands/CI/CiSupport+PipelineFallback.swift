import Foundation
import ForgeKit
import GitLab

/// Ports of upstream `ciutils.GetBranch` / `GetPipelineWithFallback`,
/// used where glab resolves a job by name (`ci trigger`).
extension CiSupport {
    /// Explicit `--branch`, else the cwd's branch, else the project's
    /// default branch — and `main` when even that lookup fails.
    static func branchOrDefault(
        _ branch: String?,
        repo: RepositoryReference,
        client: APIClient,
        gitClient: any ForgeKit.GitClient
    ) async -> String {
        if let branch, !branch.isEmpty { return branch }
        if let cwd = try? await gitClient.currentBranch(), !cwd.isEmpty {
            return cwd
        }
        let project: Project? = try? await client.get("projects/\(repo.encodedPath)")
        if let defaultBranch = project?.defaultBranch, !defaultBranch.isEmpty {
            return defaultBranch
        }
        return "main"
    }

    /// The latest pipeline for `branch` when it has jobs; otherwise the
    /// head pipeline of the branch's merge request (merged-results
    /// pipelines), falling back to the branch pipeline when that fails.
    static func pipelineWithFallback(
        repo: RepositoryReference,
        client: APIClient,
        branch: String
    ) async throws -> Pipeline {
        let path = "projects/\(repo.encodedPath)"
        let latest: Pipeline? = try? await client.get(
            "\(path)/pipelines/latest",
            query: [URLQueryItem(name: "ref", value: branch)])
        if let latest {
            let jobs: [Job]? = try? await client.get(
                "\(path)/pipelines/\(latest.id)/jobs",
                query: [URLQueryItem(name: "per_page", value: "1")])
            if let jobs, !jobs.isEmpty { return latest }
        }

        let mergeRequest: MergeRequest
        do {
            mergeRequest = try await mergeRequestForBranch(repo: repo, client: client, branch: branch)
        } catch {
            if let latest { return latest }
            throw CiSupportError.pipelineLookup(
                "no pipeline found for branch \(branch) and failed to find associated merge request: "
                    + error.localizedDescription)
        }
        guard let head = mergeRequest.headPipeline else {
            if let latest { return latest }
            throw CiSupportError.pipelineLookup(
                "no pipeline found. It might not exist yet. Check your pipeline configuration")
        }
        do {
            return try await client.get("\(path)/pipelines/\(head.id)")
        } catch {
            if let latest { return latest }
            throw error
        }
    }

    /// Upstream `getMRForBranch`, without its interactive picker: more
    /// than one match is an error listing the candidates.
    private static func mergeRequestForBranch(
        repo: RepositoryReference,
        client: APIClient,
        branch: String
    ) async throws -> MergeRequest {
        let path = "projects/\(repo.encodedPath)/merge_requests"
        let candidates: [MergeRequest]
        do {
            candidates = try await client.get(path, query: [
                URLQueryItem(name: "source_branch", value: branch),
                URLQueryItem(name: "per_page", value: "30")
            ])
        } catch {
            throw CiSupportError.pipelineLookup(
                "failed to get merge requests for \"\(branch)\": \(error.localizedDescription)")
        }
        guard let first = candidates.first else {
            throw CiSupportError.pipelineLookup("no merge request available for \"\(branch)\"")
        }
        guard candidates.count == 1 else {
            let names = candidates.map {
                "!\($0.iid) (\(branch)) by @\($0.author?.username ?? "")"
            }
            throw CiSupportError.pipelineLookup(
                "merge request ID number required. Possible matches:\n\n"
                    + names.joined(separator: "\n"))
        }
        do {
            return try await client.get("\(path)/\(first.iid)")
        } catch {
            throw CiSupportError.pipelineLookup(
                "failed to get merge request details: \(error.localizedDescription)")
        }
    }
}
