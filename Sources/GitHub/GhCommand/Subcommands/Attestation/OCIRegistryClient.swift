import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GzipKit
import SigstoreKit
#if os(macOS) || os(Linux) || os(Windows)
import ZstdKit
#endif

/// The read-only go-containerregistry subset used by gh's attestation commands.
/// No image layers are fetched when resolving a subject, including image indexes.
actor OCIRegistryClient {
    let session: URLSession
    let credentials: @Sendable (OCIReference) async throws -> OCIRegistryCredential
    var authorizations: [String: String] = [:]
    var schemes: [String: String] = [:]
    var configs: [String: OCIRegistryCredential] = [:]

    init(
        session: URLSession = .shared,
        credentials: @escaping @Sendable (OCIReference) async throws -> OCIRegistryCredential = {
            try await OCIRegistryKeychain().resolve($0)
        }
    ) {
        self.session = session
        self.credentials = credentials
    }

    func digest(_ name: String) async throws -> DigestedArtifact {
        let reference = try OCIReference(name)
        do {
            let (body, response) = try await request(
                reference, path: "\(reference.repository)/manifests/\(reference.identifier)")
            let algorithm = reference.isDigest ? String(reference.identifier.split(separator: ":")[0]) : "sha256"
            var digest = try Self.hash(body, algorithm: algorithm)
            // Legacy signed schema 1 manifests have a canonical digest supplied
            // by the registry. Other Docker-Content-Digest headers are ignored.
            let mediaType = response.value(forHTTPHeaderField: "Content-Type")
            if mediaType == "application/vnd.docker.distribution.manifest.v1+prettyjws",
               let header = response.value(forHTTPHeaderField: "Docker-Content-Digest"),
               (try? OCIReference(reference.context + "@" + header)) != nil { digest = header }
            if reference.isDigest, digest != reference.identifier {
                throw AttestationError("manifest digest: \"\(digest)\" does not match requested digest: "
                    + "\"\(reference.identifier)\" for \"\(reference.original)\"")
            }
            let parts = digest.split(separator: ":", maxSplits: 1)
            return DigestedArtifact(url: "oci://" + name, digest: String(parts[1]), algorithm: String(parts[0]))
        } catch let error as OCIRegistryFailure {
            if error.codes.contains("UNAUTHORIZED") {
                throw AttestationError("remote registry authorization failed, please authenticate with the registry "
                    + "and try again")
            }
            if error.codes.contains("DENIED") {
                throw AttestationError("the provided token was denied access to the requested resource, please check "
                    + "the token's expiration and repository access")
            }
            throw AttestationError("failed to fetch remote image: \(error.message)")
        } catch {
            throw AttestationError("failed to fetch remote image", error)
        }
    }

    func attestations(_ artifact: DigestedArtifact) async throws -> [Attestation] {
        let reference = try OCIReference(String(artifact.url.dropFirst(6)))
        let descriptors: [JSONValue]
        do {
            let (body, response) = try await request(
                reference, path: "\(reference.repository)/referrers/\(artifact.digestWithAlgorithm)",
                accept: Self.indexMediaType, statuses: [200, 400, 404, 406])
            var index = body
            if response.statusCode != 200 || response.value(forHTTPHeaderField: "Content-Type") != Self.indexMediaType {
                let fallback = artifact.digestWithAlgorithm.replacingOccurrences(of: ":", with: "-")
                let (data, reply) = try await request(
                    reference, path: "\(reference.repository)/manifests/\(fallback)",
                    accept: Self.indexMediaType, statuses: [200, 404])
                index = reply.statusCode == 404 ? Data(#"{"manifests":[]}"#.utf8) : data
            }
            do {
                descriptors = try JSONValue.parse(index).objectValue?["manifests"]?.arrayValue ?? []
            } catch { throw AttestationError("error getting referrers manifest", error) }
        } catch {
            throw AttestationError("failed to fetch OCI attestations: error getting referrers", error)
        }
        var attestations: [Attestation] = []
        for descriptor in descriptors {
            guard descriptor.objectValue?["artifactType"]?.stringValue?.hasPrefix("application/vnd.dev.sigstore.bundle")
                    == true else { continue }
            let bytes: Data
            do { bytes = try await bundleLayer(reference, descriptor: descriptor) }
            catch { throw AttestationError("failed to fetch OCI attestations: error getting referrer image", error) }
            do { attestations.append(Attestation(bundle: try SigstoreBundle(json: bytes))) }
            catch { throw AttestationError("failed to fetch OCI attestations: error unmarshalling bundle", error) }
        }
        guard !attestations.isEmpty else {
            throw AttestationError("no attestations found in the OCI registry. Retry the command without the "
                + "--bundle-from-oci flag to check GitHub for the attestation")
        }
        return attestations
    }

    private func bundleLayer(_ reference: OCIReference, descriptor: JSONValue) async throws -> Data {
        let digest = descriptor.objectValue?["digest"]?.stringValue ?? ""
        _ = try OCIReference(reference.context + "@" + digest)
        let (manifest, _) = try await request(reference, path: "\(reference.repository)/manifests/\(digest)")
        try Self.check(manifest, digest: digest)
        let object = try JSONValue.parse(manifest).objectValue
        guard let layer = object?["layers"]?.arrayValue?.first?.objectValue else {
            throw AttestationError("no layers found")
        }
        let layerDigest = layer["digest"]?.stringValue ?? ""
        _ = try OCIReference(reference.context + "@" + layerDigest)
        let (body, _) = try await request(reference, path: "\(reference.repository)/blobs/\(layerDigest)")
        try Self.check(body, digest: layerDigest)
        if body.starts(with: [0x1f, 0x8b]) { return try await Zlib.decompress(body, wrap: .gzip) }
        #if os(macOS) || os(Linux) || os(Windows)
        if body.starts(with: [0x28, 0xb5, 0x2f, 0xfd]) { return try await Zstd.decompress(body) }
        #endif
        return body
    }

    static let indexMediaType = "application/vnd.oci.image.index.v1+json"
    static let manifestMediaTypes = [
        "application/vnd.docker.distribution.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v1+prettyjws",
        "application/vnd.docker.distribution.manifest.v2+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json", indexMediaType
    ].joined(separator: ",")

    static func hash(_ data: Data, algorithm: String) throws -> String {
        let bytes: Data
        switch algorithm {
        case "sha256": bytes = Data(SHA256.hash(data: data))
        case "sha384": bytes = Data(SHA384.hash(data: data))
        case "sha512": bytes = Data(SHA512.hash(data: data))
        default: throw AttestationError("unsupported digest algorithm: \(algorithm)")
        }
        return algorithm + ":" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func check(_ data: Data, digest: String) throws {
        let actual = try hash(data, algorithm: String(digest.split(separator: ":")[0]))
        guard actual == digest else {
            throw AttestationError("digest mismatch: expected \(digest), got \(actual)")
        }
    }
}
