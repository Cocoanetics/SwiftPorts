import NIOCore
import NIOSSH

final class ServerAuthenticationDelegate: NIOSSHServerUserAuthenticationDelegate {
    private let policy: InProcessSSHServer.AuthenticationPolicy
    private let parked: ParkedAuthenticationResponses

    init(policy: InProcessSSHServer.AuthenticationPolicy, parked: ParkedAuthenticationResponses) {
        self.policy = policy
        self.parked = parked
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
        case .stall:
            self.parked.park(responsePromise)
        }
    }
}
