import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

struct StreamingWriteFailureTests {
    @Test(.timeLimit(.minutes(1)))
    func inactiveBeforeFailedWritePreservesTheError() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let finished = StreamingWriteFinish()
        let reachedPause = StreamingWriteFinish()
        do {
            let server = try await ServerBootstrap(group: group)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                            withPipeliningAssistance: false)
                        try channel.pipeline.syncOperations.addHandler(FailingStreamingWriteHandler())
                        try channel.pipeline.syncOperations.addHandler(GenericPackageStreamingHandler(
                            chunks: [Data([0x61])], pauseAfterBytes: 1, flushed: TestLockedBox(0),
                            reachedPause: reachedPause, finished: finished))
                    }
                }
                .bind(host: "127.0.0.1", port: 0).get()
            do {
                let port = try #require(server.localAddress?.port)
                let url = try #require(URL(string: "http://127.0.0.1:\(port)"))
                let client = try await StalledHTTPClient.connect(to: url)
                await #expect(throws: ChannelError.operationUnsupported) { try await finished.value() }
                await #expect(throws: ChannelError.operationUnsupported) { try await reachedPause.value() }
                await client.stop()
            } catch {
                try? await server.close().get()
                throw error
            }
            try await server.close().get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
        try await group.shutdownGracefully()
    }
}
