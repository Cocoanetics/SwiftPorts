import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GitLab

extension HTTPMockedNetworkTests {
    private static let playedJobJSON = """
    {
      "id": 1234,
      "name": "release",
      "stage": "deploy",
      "status": "pending",
      "ref": "main",
      "tag": false,
      "web_url": "https://gitlab.com/group/repo/-/jobs/1234",
      "pipeline": { "id": 9877, "ref": "main", "status": "manual" }
    }
    """

    private func jobsClient() -> APIClient {
        APIClient(configuration: Configuration(), session: MockURLProtocol.session())
    }

    @Test func playJobPostsJobVariablesAttributesAndDecodesJob() async throws {
        let seen = TestLockedBox<(String?, String?, Data)>((nil, nil, Data()))
        MockURLProtocol.handler = { request in
            seen.withLock {
                $0 = (request.httpMethod, request.url?.absoluteString, requestBodyData(request))
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            return (response, Data(Self.playedJobJSON.utf8))
        }
        let repo = RepositoryReference(pathSegments: ["group", "repo"])
        let job = try await jobsClient().playJob(
            project: repo, jobID: 1234,
            variables: [.init(key: "VERSION", value: "1.2.3")])

        #expect(job.id == 1234)
        #expect(job.name == "release")
        #expect(job.status == .pending)
        #expect(job.ref == "main")
        #expect(job.webUrl.absoluteString == "https://gitlab.com/group/repo/-/jobs/1234")
        let (method, url, body) = seen.withLock { $0 }
        #expect(method == "POST")
        #expect(url?.hasSuffix("projects/group%2Frepo/jobs/1234/play") == true)
        // swift-corelibs-foundation may not expose the body stream to a
        // URLProtocol; assert on the body only where it is readable.
        if !body.isEmpty {
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let vars = try #require(json["job_variables_attributes"] as? [[String: String]])
            #expect(vars == [["key": "VERSION", "value": "1.2.3"]])
        }
    }

    @Test func jobPlayRequestEncoding() throws {
        let full = JobPlayRequest(variables: [.init(key: "A", value: "1", variableType: .file)])
        let json = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder.gitLab().encode(full)) as? [String: Any])
        let vars = try #require(json["job_variables_attributes"] as? [[String: String]])
        #expect(vars == [["key": "A", "value": "1", "variable_type": "file"]])

        let bare = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder.gitLab().encode(JobPlayRequest())) as? [String: Any])
        #expect(bare.isEmpty)
    }
}
