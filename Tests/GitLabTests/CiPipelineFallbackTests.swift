#if !os(Android)  // GlabCommand is dropped on Android (ArgumentParser scanner cycle)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ForgeKit
import Testing
@testable import GitLab
@testable import GlabCommand

/// `ci trigger`'s job-name lookup: upstream `ciutils.GetBranch` and
/// `GetPipelineWithFallback`.
extension HTTPMockedNetworkTests {
    private static func pipelineJSON(_ id: Int, ref: String) -> String {
        """
        {"id": \(id), "project_id": 7, "sha": "abc", "ref": "\(ref)", "status": "manual",
         "web_url": "https://gitlab.com/group/repo/-/pipelines/\(id)"}
        """
    }

    private static func mergeRequestJSON(headPipeline: String) -> String {
        """
        {"id": 1, "iid": 11, "project_id": 7, "title": "T", "state": "opened",
         "target_branch": "main", "source_branch": "feature", "labels": [],
         "author": {"id": 100, "username": "alice"},
         "web_url": "https://gitlab.com/group/repo/-/merge_requests/11",
         "head_pipeline": \(headPipeline)}
        """
    }

    /// Route GETs by the URL's path suffix; unknown paths return 404.
    private static func route(_ routes: [(String, String)]) {
        MockURLProtocol.handler = { request in
            let url = request.url!
            let path = url.absoluteString.components(separatedBy: "?")[0]
            let body = routes.first { path.hasSuffix($0.0) }?.1
            let response = HTTPURLResponse(
                url: url, statusCode: body == nil ? 404 : 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            return (response, Data((body ?? #"{"message":"404 Not Found"}"#).utf8))
        }
    }

    private func fallbackClient() -> APIClient {
        APIClient(configuration: Configuration(), session: MockURLProtocol.session())
    }

    @Test func pipelineFallsBackToMergeRequestHeadPipelineWhenBranchPipelineHasNoJobs() async throws {
        Self.route([
            ("/projects/group%2Frepo/pipelines/latest", Self.pipelineJSON(100, ref: "feature")),
            ("/projects/group%2Frepo/pipelines/100/jobs", "[]"),
            ("/projects/group%2Frepo/merge_requests", "[\(Self.mergeRequestJSON(headPipeline: "null"))]"),
            ("/projects/group%2Frepo/merge_requests/11",
             Self.mergeRequestJSON(headPipeline: Self.pipelineJSON(200, ref: "refs/merge-requests/11/merge"))),
            ("/projects/group%2Frepo/pipelines/200", Self.pipelineJSON(200, ref: "refs/merge-requests/11/merge"))
        ])
        let pipeline = try await CiSupport.pipelineWithFallback(
            repo: RepositoryReference(pathSegments: ["group", "repo"]),
            client: fallbackClient(), branch: "feature")
        #expect(pipeline.id == 200)
    }

    @Test func pipelineKeepsBranchPipelineWhenNoMergeRequestExists() async throws {
        Self.route([
            ("/projects/group%2Frepo/pipelines/latest", Self.pipelineJSON(100, ref: "feature")),
            ("/projects/group%2Frepo/pipelines/100/jobs", "[]"),
            ("/projects/group%2Frepo/merge_requests", "[]")
        ])
        let pipeline = try await CiSupport.pipelineWithFallback(
            repo: RepositoryReference(pathSegments: ["group", "repo"]),
            client: fallbackClient(), branch: "feature")
        #expect(pipeline.id == 100)
    }

    @Test func branchFallsBackToProjectDefaultBranchWithoutLocalCheckout() async throws {
        Self.route([
            ("/projects/group%2Frepo", """
                {"id": 7, "name": "repo", "path": "repo", "path_with_namespace": "group/repo",
                 "default_branch": "trunk", "visibility": "private", "web_url": "https://gitlab.com/group/repo"}
                """)
        ])
        let repo = RepositoryReference(pathSegments: ["group", "repo"])
        let branch = await CiSupport.branchOrDefault(
            nil, repo: repo, client: fallbackClient(), gitClient: NoGitClient())
        #expect(branch == "trunk")
        let explicit = await CiSupport.branchOrDefault(
            "release", repo: repo, client: fallbackClient(), gitClient: NoGitClient())
        #expect(explicit == "release")
    }
}
#endif
