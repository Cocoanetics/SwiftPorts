import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GitLab

/// TEMPORARY (#365): removed before the pull request is ready. On Windows it
/// always records an issue, so it cannot be merged by accident.
@Suite(.serialized)
struct Issue365WindowsEvidenceTests {
    private static let isWindows: Bool = {
        #if os(Windows)
        true
        #else
        false
        #endif
    }()
    private static let oldChunk = Data(repeating: 0x61, count: 64 * 1_024)
    private static let oldLimit = 256 * 1_024

    @Test(.timeLimit(.minutes(1)), arguments: 0..<50)
    func streamedBody(run: Int) async throws {
        try await BoundedRawResponseTests().streamedBodyPastTheLimitIsCancelled()
    }

    @Test(.timeLimit(.minutes(1)), arguments: 0..<50)
    func stalledClient(run: Int) async throws {
        try await BoundedRawResponseTests().streamingServerOutlastsAClientThatHasNotReadYet()
    }

    @Test(.enabled(if: isWindows), .timeLimit(.minutes(5)))
    func oldSizes() async throws {
        var outcomes: [String: Int] = [:]
        for _ in 0..<50 { outcomes[try await oldRun(stalled: false), default: 0] += 1 }
        let stalled = try await oldRun(stalled: true)
        Issue.record("EVIDENCE365 slow-or-fast client: \(outcomes) stalled client: \(stalled)")
    }

    private func oldRun(stalled: Bool) async throws -> String {
        let flushed = TestLockedBox(0)
        let reachedPause = StreamingWriteFinish()
        let finished = StreamingWriteFinish()
        let server = try await GenericPackageLoopbackServer.startStreaming(
            chunks: Array(repeating: Self.oldChunk, count: 64),
            pauseAfterBytes: Self.oldLimit + Self.oldChunk.count,
            flushed: flushed, reachedPause: reachedPause, finished: finished)
        var client = "stalled"
        if stalled {
            let connection = try await StalledHTTPClient.connect(to: server.url)
            _ = try? await reachedPause.value()
            await connection.stop()
        } else {
            let api = APIClient(
                configuration: Configuration(host: "gitlab.example.com", token: "t"),
                session: URLSession(configuration: .ephemeral))
            do {
                _ = try await api.raw(
                    method: .get, path: server.url.appendingPathComponent("a.log").absoluteString,
                    maxResponseBytes: Self.oldLimit)
                client = "complete"
            } catch APIError.responseTooLarge {
                client = "responseTooLarge"
            } catch APIError.transport(let error) {
                client = "transport(\(error.localizedDescription))"
            }
        }
        let ending: String
        do {
            _ = try await finished.value()
            ending = "no write error"
        } catch {
            ending = "write error \(error) after \(flushed.withLock { $0 }) bytes"
        }
        await server.stop()
        return "client \(client), server \(ending)"
    }
}
