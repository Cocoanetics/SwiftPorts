import Crypto
import Foundation
import ShellKit

/// gh's `artifact.DigestedArtifact`: the file being verified, named by
/// its `file://` URL, and its hex digest.
struct DigestedArtifact: Sendable, Equatable {
    let url: String
    let digest: String
    let algorithm: String

    /// `sha256:<hex>`.
    var digestWithAlgorithm: String { "\(algorithm):\(digest)" }

    /// `artifact.NewDigestedArtifact`: only an explicit OCI scheme selects
    /// registry resolution. The digest algorithm flag applies to files only.
    static func digest(
        _ reference: String, algorithm: String, registry: OCIRegistryClient
    ) async throws -> DigestedArtifact {
        if reference.hasPrefix("oci://") {
            return try await registry.digest(String(reference.dropFirst(6)))
        }
        return try await digestLocalFile(reference, algorithm: algorithm)
    }

    /// The digest decoded from hex (`BuildDigestPolicyOption`).
    var digestBytes: Data {
        var bytes = [UInt8]()
        var index = digest.startIndex
        while let next = digest.index(index, offsetBy: 2, limitedBy: digest.endIndex), index < digest.endIndex {
            bytes.append(UInt8(digest[index..<next], radix: 16) ?? 0)
            index = next
        }
        return Data(bytes)
    }

    /// `artifact.NewDigestedArtifact` for a local file (`path` or
    /// `file://path`). Errors read like upstream's.
    static func digestLocalFile(_ reference: String, algorithm: String) async throws -> DigestedArtifact {
        var path = reference
        if reference.hasPrefix("file://") {
            guard let url = URL(string: reference), !url.path.isEmpty || reference == "file://" else {
                throw AttestationError("failed to parse reference URI: parse \"\(reference)\": invalid URI for request")
            }
            path = url.path
            #if os(Windows)
            // Windows paths use backslashes, without the URI's leading slash.
            path = path.replacingOccurrences(of: "/", with: "\\")
            if path.hasPrefix("\\") { path.removeFirst() }
            #endif
        }
        path = GoPath.clean(path)
        let file = Shell.resolve(path)
        try await Shell.authorize(file)
        guard let handle = FileHandle(forReadingAtPath: file.path) else {
            throw AttestationError("failed to open local artifact: open \(path): \(GoPath.openError(file.path))")
        }
        defer { try? handle.close() }
        var sha256 = SHA256()
        var sha512 = SHA512()
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            } catch {
                throw AttestationError(
                    "failed to calculate local artifact digest: failed to calculate digest: read \(path): "
                        + "\(GoPath.readError(file.path))")
            }
            if chunk.isEmpty { break }
            if algorithm == "sha512" { sha512.update(data: chunk) } else { sha256.update(data: chunk) }
        }
        let digest = algorithm == "sha512" ? Data(sha512.finalize()) : Data(sha256.finalize())
        return DigestedArtifact(
            url: "file://\(path)",
            digest: digest.map { String(format: "%02x", $0) }.joined(),
            algorithm: algorithm)
    }
}
