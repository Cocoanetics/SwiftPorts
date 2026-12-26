import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HTTPTypes
import Testing
@testable import GitLab

@Suite(.serialized)
struct WindowsStreamingTraceTests {
    /// Temporary matrix: old/small payload, pipelining on/off, Foundation/plain
    /// socket. Windows deliberately fails so diagnostic code cannot merge.
    @Test(.timeLimit(.minutes(10)), arguments: Array(0..<16))
    func traceBothEnds(setup: Int) async throws {
        #if os(Windows)
        let repetitions = 1_000
        #else
        let repetitions = 2
        #endif
        let small = setup & 1 != 0
        let pipelining = setup & 2 != 0
        let actualAPI = setup & 8 != 0
        let plain = !actualAPI && setup & 4 != 0
        let serverTracing = !actualAPI || setup & 4 == 0
        let label = "small=\(small) pipelining=\(pipelining) plain=\(plain) "
            + "actualAPI=\(actualAPI) serverTracing=\(serverTracing)"
        var failures = 0
        for iteration in 0..<repetitions {
            let trace = StreamingTransferTrace()
            let chunk = Data(repeating: 0x61, count: (small ? 8 : 64) * 1_024)
            let limit = (small ? 16 : 256) * 1_024
            let flushed = TestLockedBox(0)
            let server = try await GenericPackageLoopbackServer.startStreaming(
                chunks: Array(repeating: chunk, count: 64), pauseAfterBytes: limit + chunk.count,
                flushed: flushed, finished: StreamingWriteFinish(), trace: serverTracing ? trace : nil,
                pipeliningAssistance: pipelining)
            let passed: Bool
            if actualAPI {
                passed = await apiReceivesPastLimit(url: server.url, limit: limit, trace: trace)
            } else if plain {
                do {
                    let count = try await PlainStreamingClient.receive(from: server.url, limit: limit, trace: trace)
                    passed = count > limit
                } catch {
                    trace.record("plain client result: \(error)")
                    passed = false
                }
            } else {
                passed = await foundationReceivesPastLimit(url: server.url, limit: limit, trace: trace)
            }
            trace.record("test passed=\(passed), server flushed: \(flushed.withLock { $0 })")
            // Record the result before cleanup, which itself closes the connection.
            trace.record("test cleanup begins")
            await server.stop()
            if !passed { failures += 1 }
            if iteration == 0 || (!passed && failures <= 5) {
                print("STREAM TRACE \(label) iteration=\(iteration)\n\(trace.report)")
            }
        }
        let summary = "STREAM SUMMARY \(label): \(repetitions - failures)/\(repetitions) passed"
        print(summary)
        #if os(Windows)
        Issue.record("TEMPORARY #365 diagnostic merge guard. \(summary)")
        #else
        #expect(failures == 0, "\(summary)")
        #endif
    }

    #if os(Windows)
    /// Negative control: restore the old fixture with buffers too small to hold
    /// the prefix and prevent the client from reading until the server closes.
    @Test(.timeLimit(.minutes(1)))
    func oldFixtureClosesBeforeTheLimitUnderForcedPressure() async throws {
        let trace = StreamingTransferTrace()
        let reached = StreamingWriteFinish()
        let flushed = TestLockedBox(0)
        let server = try await GenericPackageLoopbackServer.startStreaming(
            chunks: Array(repeating: Data(repeating: 0x61, count: 64 * 1_024), count: 64),
            pauseAfterBytes: 320 * 1_024, flushed: flushed, reachedPause: reached,
            finished: StreamingWriteFinish(), trace: trace,
            initialSendBufferBytes: 1_024, reserveSendBuffer: false)
        do {
            let client = try await StalledHTTPClient.connect(to: server.url, receiveBufferBytes: 1_024)
            do {
                let sent = try await reached.value()
                #expect(sent < 256 * 1_024)
            } catch {
                await client.stop()
                throw error
            }
            await client.stop()
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
        print("FORCED OLD FIXTURE\n\(trace.report)")
        #expect(trace.report.contains("server flush 65536: failure"))
    }

    @Test(.timeLimit(.minutes(10)))
    func finalStreamingRepetitions() async throws {
        for _ in 0..<50 {
            try await BoundedRawResponseTests().streamedBodyPastTheLimitIsCancelled()
        }
        print("FINAL FIX: completed 50 consecutive streaming-test invocations")
        for _ in 0..<1_000 {
            try await BoundedRawResponseTests().streamedBodyPastTheLimitIsCancelled()
        }
        print("FINAL FIX: completed another 1,000 consecutive streaming-test invocations")
    }
    #endif

    private func apiReceivesPastLimit(url: URL, limit: Int, trace: StreamingTransferTrace) async -> Bool {
        let api = APIClient(
            configuration: Configuration(host: "gitlab.example.com", token: "gl-secret"),
            session: URLSession(configuration: .ephemeral))
        do {
            _ = try await api.raw(
                method: .get,
                path: url.appendingPathComponent("projects/1/jobs/2/artifacts/big.log").absoluteString,
                maxResponseBytes: limit)
            trace.record("actual API unexpectedly returned response")
        } catch APIError.responseTooLarge(_, let expected, _) {
            trace.record("actual API responseTooLarge, expected: \(String(describing: expected))")
            return expected == nil
        } catch {
            trace.record("actual API failure: \(error)")
        }
        return false
    }

    private func foundationReceivesPastLimit(url: URL, limit: Int, trace: StreamingTransferTrace) async -> Bool {
        let delegate = TracingBoundedResponseDelegate(limit: limit, trace: trace)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let outcome = await Task {
            try await delegate.bounded.load(URLRequest(url: url), in: session)
        }.result
        trace.record("client result: \(outcome)")
        trace.record("client session cleanup begins")
        session.invalidateAndCancel()
        if case .success(.tooLarge(announced: nil)) = outcome { return true }
        return false
    }
}
