import NIOCore
import NIOSSH

final class ServerAuthenticationDelegate: NIOSSHServerUserAuthenticationDelegate {
    private let policy: InProcessSSHServer.AuthenticationPolicy
    private let channel: Channel

    init(policy: InProcessSSHServer.AuthenticationPolicy, channel: Channel) {
        self.policy = policy
        self.channel = channel
    }

    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .publicKey }

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        switch self.policy {
        case .acceptAnyPublicKey:
            responsePromise.succeed(.success)
        case .rejectAll:
            responsePromise.succeed(.failure)
        case .holdResponse(let requested):
            self.channel.closeFuture.whenComplete { _ in
                responsePromise.fail(ChannelError.alreadyClosed)
            }
            requested()
        }
    }
}
