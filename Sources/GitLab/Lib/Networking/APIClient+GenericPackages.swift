import Foundation

extension APIClient {
    /// Upload exact bytes with a single PUT, requiring 201 Created.
    ///
    /// All coordinates are raw strings: `project` is a decimal ID or namespace path,
    /// never `RepositoryReference.encodedPath`. Filename slashes delimit directories.
    /// Explicit credentials override the configured token (sent as PRIVATE-TOKEN).
    /// No upload is retried or redirected. An interrupted upload may have succeeded;
    /// download and compare before publishing again. GitLab permits duplicates by
    /// default: this is not an atomic create-if-absent operation.
    public func uploadGenericPackage(
        project: String, packageName: String, packageVersion: String, fileName: String,
        data: Data, credential: GenericPackageCredential? = nil
    ) async throws {
        let url = try GenericPackageRoute.url(
            host: configuration.host, project: project, packageName: packageName,
            packageVersion: packageVersion, fileName: fileName)
        let selected = credential ?? configuration.token.map(GenericPackageCredential.privateToken)
        _ = try await packageTransport.transfer(
            url: url, data: data, credential: selected, secrets: packageSecrets(selected))
    }

    /// Download complete, memory-buffered bytes, requiring 200 OK.
    ///
    /// Coordinates and credentials follow `uploadGenericPackage`. Anonymous downloads
    /// are supported. GETs have at most five retries and five redirects per attempt;
    /// cross-origin redirects permanently discard credentials for this operation.
    /// Callers must calculate and verify remote SHA-256 before advancing a tap formula;
    /// object-storage downloads need not contain GitLab checksum headers.
    /// Package transfers inherit the injected URLSession's configuration, not its delegate.
    public func downloadGenericPackage(
        project: String, packageName: String, packageVersion: String, fileName: String,
        credential: GenericPackageCredential? = nil
    ) async throws -> Data {
        let url = try GenericPackageRoute.url(
            host: configuration.host, project: project, packageName: packageName,
            packageVersion: packageVersion, fileName: fileName)
        let selected = credential ?? configuration.token.map(GenericPackageCredential.privateToken)
        return try await packageTransport.transfer(
            url: url, data: nil, credential: selected, secrets: packageSecrets(selected))
    }

    private func packageSecrets(_ selected: GenericPackageCredential?) -> [String] {
        [configuration.token, selected?.header.value].compactMap { $0 }
    }
}
