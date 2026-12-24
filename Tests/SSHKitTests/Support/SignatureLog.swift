#if os(macOS) || os(Linux)
import SSHKit

/// The requests an agent's `onSignature` heard of, in order.
actor SignatureLog {
    private(set) var requests: [SSHAgentSignatureRequest] = []

    func append(_ request: SSHAgentSignatureRequest) {
        requests.append(request)
    }
}
#endif
