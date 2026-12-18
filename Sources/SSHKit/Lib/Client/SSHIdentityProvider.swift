/// Identities a host hands SSHKit for one connection, in addition to `ssh_config`'s
/// `IdentityFile`s, given the host as the caller named it (the `Host` pattern `ssh_config`
/// matches, before `HostName`). They are ordered the way `ssh(1)`'s `pubkey_prepare` orders agent
/// keys: offered first, in order, then the identity files whose public key none of them has.
/// With `IdentitiesOnly yes`, only those matching an `IdentityFile` are offered.
public typealias SSHIdentityProvider = @Sendable (_ host: String) async throws -> [SSHPrivateKey]
