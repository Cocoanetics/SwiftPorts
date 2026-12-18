import Foundation
import ShellKit

/// `sshconnect2.c`'s `pubkey_prepare`, with caller-supplied identities in the agent's place.
enum SSHIdentityOrder {
    static func prepare(
        identities: [SSHPrivateKey], identityFiles: [String], identitiesOnly: Bool
    ) async throws -> (identities: [SSHPrivateKey], identityFiles: [String]) {
        guard !identities.isEmpty else { return ([], identityFiles) }
        var files: [(path: String, key: SSHPublicKey?)] = []
        for path in identityFiles {
            files.append((path, try await publicKey(ofIdentityFile: path)))
        }
        // Keys an `IdentityFile` names are preferred; the rest follow them (`TAILQ_CONCAT(preferred,
        // &agent)`), and the files nobody matched come last.
        var preferred: [SSHPrivateKey] = []
        var unmatched: [SSHPrivateKey] = []
        for identity in identities {
            if let index = files.firstIndex(where: { $0.key == identity.publicKey }) {
                files.remove(at: index)
                preferred.append(identity)
            } else if !identitiesOnly {
                unmatched.append(identity)
            }
        }
        return (preferred + unmatched, files.map(\.path))
    }

    /// `load_public_identity_files`: the public half without a passphrase, from `path.pub`, a
    /// public key line, or the private key file's unencrypted public section.
    private static func publicKey(ofIdentityFile path: String) async throws -> SSHPublicKey? {
        for candidate in [path + ".pub", path] {
            let url = Shell.resolve(SSHPath.expandingTilde(candidate))
            try await Shell.authorize(url)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if let key = (try? SSHPublicKey(openSSHLine: text)) ?? (try? SSHPublicKey(openSSHPrivateKeyFile: text)) {
                return key
            }
        }
        return nil
    }
}
