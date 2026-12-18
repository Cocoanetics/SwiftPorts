/// Identities a host hands SSHKit for one connection, in addition to `ssh_config`'s
/// `IdentityFile`s, given the host as the caller named it (the `Host` pattern `ssh_config`
/// matches, before `HostName`). They are ordered the way `ssh(1)`'s `pubkey_prepare` orders agent
/// keys: those whose public key an `IdentityFile` names first, then the others, each in the given
/// order, then the identity files none of them matched. With `IdentitiesOnly yes`, only those
/// matching an `IdentityFile` are offered.
public typealias SSHIdentityProvider = @Sendable (_ host: String) async throws -> [SSHPrivateKey]
