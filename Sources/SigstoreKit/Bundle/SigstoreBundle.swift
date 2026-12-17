import Foundation

/// A Sigstore bundle (`dev.sigstore.bundle.v1.Bundle`), read from and
/// written as protobuf JSON — sigstore-go's `bundle.Bundle`.
///
/// ``init(json:)`` runs sigstore-go's validation: a supported media type
/// (v0.1 to v0.3), signature content, verification material, and the
/// inclusion promise (v0.1) or inclusion proof (v0.2+) its tlog entries
/// need.
public struct SigstoreBundle: Sendable, Equatable {
    public static let mediaTypeBase = "application/vnd.dev.sigstore.bundle"

    public var mediaType: String
    public var verificationMaterial: VerificationMaterial?
    public var content: Content?

    /// The signed content: a DSSE envelope (attestations) or a message
    /// signature over an artifact digest.
    public enum Content: Sendable, Equatable {
        case messageSignature(MessageSignature)
        case dsseEnvelope(DSSEEnvelope)
    }

    public init(mediaType: String, verificationMaterial: VerificationMaterial?, content: Content?) {
        self.mediaType = mediaType
        self.verificationMaterial = verificationMaterial
        self.content = content
    }

    /// Parses and validates one bundle.
    public init(json data: Data) throws {
        try self.init(jsonValue: try JSONValue.parse(data))
    }

    /// Parses and validates one bundle from an already decoded value.
    public init(jsonValue: JSONValue) throws {
        var reader = try ProtoJSONReader(jsonValue, message: "dev.sigstore.bundle.v1.Bundle")
        mediaType = try reader.string("mediaType", "media_type") ?? ""
        verificationMaterial = try reader.message("verificationMaterial", "verification_material")
            .map(VerificationMaterial.init(json:))
        let messageSignature = try reader.message("messageSignature", "message_signature")
        let dsseEnvelope = try reader.message("dsseEnvelope", "dsse_envelope")
        if messageSignature != nil, dsseEnvelope != nil {
            throw SigstoreError("proto: error parsing \"dsseEnvelope\", oneof dev.sigstore.bundle.v1.Bundle.content "
                + "is already set")
        }
        if let messageSignature {
            content = .messageSignature(try MessageSignature(json: messageSignature))
        } else if let dsseEnvelope {
            content = .dsseEnvelope(try DSSEEnvelope(json: dsseEnvelope))
        } else {
            content = nil
        }
        try reader.finish()
        try validate()
    }

    /// The bundle version from its media type (`v0.1` … `v0.3`).
    public func version() throws -> String {
        try Self.version(ofMediaType: mediaType)
    }

    static func version(ofMediaType mediaType: String) throws -> String {
        switch mediaType {
        case mediaTypeBase + "+json;version=0.1": return "v0.1"
        case mediaTypeBase + "+json;version=0.2": return "v0.2"
        case mediaTypeBase + "+json;version=0.3": return "v0.3"
        default: break
        }
        let prefix = mediaTypeBase + ".v"
        if mediaType.hasPrefix(prefix), mediaType.hasSuffix("+json") {
            let version = String(mediaType.dropFirst(mediaTypeBase.count + 1).dropLast("+json".count))
            if SemanticVersion.isValid(version) { return version }
            throw SigstoreError("validation error: unsupported media type: invalid bundle version: \(version)")
        }
        throw SigstoreError("validation error: unsupported media type: \(mediaType)")
    }

    /// Whether the bundle is at least `version` (`"0.2"` or `"v0.2"`).
    public func minVersion(_ version: String) -> Bool {
        guard let own = try? self.version() else { return false }
        let expected = version.hasPrefix("v") ? version : "v" + version
        return SemanticVersion.compare(own, expected) >= 0
    }

    private func validate() throws {
        let version: String
        do {
            version = try self.version()
        } catch {
            throw SigstoreError("error getting bundle version", error)
        }
        if SemanticVersion.compare(version, "v0.1") < 0 {
            throw SigstoreError("validation error: unsupported media type: bundle version \(version) is not supported")
        }
        guard content != nil else {
            throw SigstoreError("invalid bundle: validation error: missing bundle content")
        }
        guard let material = verificationMaterial, material.content != nil else {
            throw SigstoreError("invalid bundle: validation error: missing verification material")
        }
        let entries = try tlogEntries()
        if SemanticVersion.compare(version, "v0.1") == 0 {
            if !entries.isEmpty, !entries.contains(where: { $0.hasInclusionPromise }) {
                throw SigstoreError("inclusion promises missing in bundle (required for bundle v0.1)")
            }
        } else if !entries.isEmpty, !entries.contains(where: { $0.hasInclusionProof }) {
            throw SigstoreError("inclusion proof missing in bundle (required for bundle v0.2)")
        }
        if SemanticVersion.compare(version, "v0.3") >= 0,
           case .x509CertificateChain = material.content {
            throw SigstoreError("verification material cannot be X.509 certificate chain (for bundle v0.3)")
        }
        if SemanticVersion.compare(version, "v0.4") >= 0 {
            throw SigstoreError("validation error: unsupported media type: bundle version \(version) is not yet "
                + "supported")
        }
    }

    /// The parsed transparency-log entries (at most 32).
    public func tlogEntries() throws -> [TransparencyLogEntry.Parsed] {
        guard let material = verificationMaterial else {
            throw SigstoreError("validation error: missing verification material")
        }
        guard material.tlogEntries.count <= Limits.maxAllowedTlogEntries else {
            throw SigstoreError("validation error: too many tlog entries: \(material.tlogEntries.count) > "
                + "\(Limits.maxAllowedTlogEntries)")
        }
        return try material.tlogEntries.map { entry in
            do {
                return try entry.parsed()
            } catch {
                throw SigstoreError("validation error", error)
            }
        }
    }

    /// The DSSE envelope, when the bundle carries one.
    public var dsseEnvelope: DSSEEnvelope? {
        if case .dsseEnvelope(let envelope) = content { return envelope }
        return nil
    }

    /// The signature bytes the log and timestamp authorities saw: the
    /// first DSSE signature, or the message signature.
    public var signatureBytes: Data {
        switch content {
        case .dsseEnvelope(let envelope): return envelope.signatures.first?.sig ?? Data()
        case .messageSignature(let signature): return signature.signature
        case nil: return Data()
        }
    }

    /// The RFC 3161 timestamps in the verification material.
    public var signedTimestamps: [Data] {
        verificationMaterial?.timestampVerificationData?.rfc3161Timestamps ?? []
    }
}
