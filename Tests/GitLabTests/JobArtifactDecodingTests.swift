import Foundation
import Testing
@testable import GitLab

@Suite struct JobArtifactDecodingTests {
    private static func jobJSON(extra: String) -> Data {
        Data("""
        {
          "id": 333,
          "name": "build",
          "stage": "build",
          "status": "success",
          "web_url": "https://gitlab.com/group/repo/-/jobs/333"\(extra)
        }
        """.utf8)
    }

    @Test func decodesArtifactsAndExpiry() throws {
        let json = Self.jobJSON(extra: """
        ,
          "artifacts": [
            {"file_type": "archive", "size": 1024, "filename": "artifacts.zip", "file_format": "zip"},
            {"file_type": "metadata", "size": 186, "filename": "metadata.gz", "file_format": "gzip"},
            {"file_type": "trace", "size": 1500, "filename": "job.log", "file_format": null},
            {"file_type": "some_future_report", "size": 7, "filename": "report.json", "file_format": "raw"}
          ],
          "artifacts_expire_at": "2026-12-17T10:00:00.000Z"
        """)
        let job = try JSONDecoder.gitLab().decode(Job.self, from: json)
        let artifacts = try #require(job.artifacts)
        #expect(artifacts.map(\.fileType) == ["archive", "metadata", "trace", "some_future_report"])
        #expect(artifacts[0].size == 1024)
        #expect(artifacts[0].filename == "artifacts.zip")
        #expect(artifacts[0].fileFormat == "zip")
        #expect(artifacts[2].fileFormat == nil)
        #expect(job.artifactsExpireAt == Date(timeIntervalSince1970: 1_797_501_600))
    }

    @Test func missingArtifactsDecodeAsNil() throws {
        let job = try JSONDecoder.gitLab().decode(Job.self, from: Self.jobJSON(extra: ""))
        #expect(job.artifacts == nil)
        #expect(job.artifactsExpireAt == nil)
    }

    @Test func nullArtifactsAndEmptyListDecode() throws {
        let json = Self.jobJSON(extra: """
        ,
          "artifacts": [],
          "artifacts_expire_at": null
        """)
        let job = try JSONDecoder.gitLab().decode(Job.self, from: json)
        #expect(job.artifacts?.isEmpty == true)
        #expect(job.artifactsExpireAt == nil)
    }

    @Test func encodesSnakeCaseKeys() throws {
        let json = Self.jobJSON(extra: """
        ,
          "artifacts": [{"file_type": "archive", "size": 1024, "filename": "artifacts.zip", "file_format": "zip"}],
          "artifacts_expire_at": "2026-12-17T10:00:00Z"
        """)
        let job = try JSONDecoder.gitLab().decode(Job.self, from: json)
        let encoded = try JSONEncoder.gitLab().encode(job)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["artifacts_expire_at"] as? String == "2026-12-17T10:00:00Z")
        let artifact = try #require((object["artifacts"] as? [[String: Any]])?.first)
        #expect(artifact["file_type"] as? String == "archive")
        #expect(artifact["file_format"] as? String == "zip")
        #expect(artifact["filename"] as? String == "artifacts.zip")
        #expect(artifact["size"] as? Int == 1024)

        let roundTripped = try JSONDecoder.gitLab().decode(Job.self, from: encoded)
        #expect(roundTripped.artifacts?.first?.filename == "artifacts.zip")
        #expect(roundTripped.artifactsExpireAt == job.artifactsExpireAt)
    }
}
