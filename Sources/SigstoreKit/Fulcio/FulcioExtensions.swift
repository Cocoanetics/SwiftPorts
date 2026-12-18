import Foundation
import SwiftASN1
import X509

/// The Fulcio X.509 extensions (OID arc 1.3.6.1.4.1.57264.1) —
/// sigstore-go's `certificate.Extensions`. Properties are declared in
/// upstream's field order, which is also the JSON key order.
public struct FulcioExtensions: Sendable, Equatable {
    public var issuer = ""
    public var githubWorkflowTrigger = ""
    public var githubWorkflowSHA = ""
    public var githubWorkflowName = ""
    public var githubWorkflowRepository = ""
    public var githubWorkflowRef = ""
    public var buildSignerURI = ""
    public var buildSignerDigest = ""
    public var runnerEnvironment = ""
    public var sourceRepositoryURI = ""
    public var sourceRepositoryDigest = ""
    public var sourceRepositoryRef = ""
    public var sourceRepositoryIdentifier = ""
    public var sourceRepositoryOwnerURI = ""
    public var sourceRepositoryOwnerIdentifier = ""
    public var buildConfigURI = ""
    public var buildConfigDigest = ""
    public var buildTrigger = ""
    public var runInvocationURI = ""
    public var sourceRepositoryVisibilityAtSigning = ""

    public init() {}

    /// `(Go field name, JSON key, value)` in declaration order.
    var fields: [(name: String, key: String, value: String)] {
        [
            ("Issuer", "issuer", issuer),
            ("GithubWorkflowTrigger", "githubWorkflowTrigger", githubWorkflowTrigger),
            ("GithubWorkflowSHA", "githubWorkflowSHA", githubWorkflowSHA),
            ("GithubWorkflowName", "githubWorkflowName", githubWorkflowName),
            ("GithubWorkflowRepository", "githubWorkflowRepository", githubWorkflowRepository),
            ("GithubWorkflowRef", "githubWorkflowRef", githubWorkflowRef),
            ("BuildSignerURI", "buildSignerURI", buildSignerURI),
            ("BuildSignerDigest", "buildSignerDigest", buildSignerDigest),
            ("RunnerEnvironment", "runnerEnvironment", runnerEnvironment),
            ("SourceRepositoryURI", "sourceRepositoryURI", sourceRepositoryURI),
            ("SourceRepositoryDigest", "sourceRepositoryDigest", sourceRepositoryDigest),
            ("SourceRepositoryRef", "sourceRepositoryRef", sourceRepositoryRef),
            ("SourceRepositoryIdentifier", "sourceRepositoryIdentifier", sourceRepositoryIdentifier),
            ("SourceRepositoryOwnerURI", "sourceRepositoryOwnerURI", sourceRepositoryOwnerURI),
            ("SourceRepositoryOwnerIdentifier", "sourceRepositoryOwnerIdentifier", sourceRepositoryOwnerIdentifier),
            ("BuildConfigURI", "buildConfigURI", buildConfigURI),
            ("BuildConfigDigest", "buildConfigDigest", buildConfigDigest),
            ("BuildTrigger", "buildTrigger", buildTrigger),
            ("RunInvocationURI", "runInvocationURI", runInvocationURI),
            (
                "SourceRepositoryVisibilityAtSigning", "sourceRepositoryVisibilityAtSigning",
                sourceRepositoryVisibilityAtSigning
            )
        ]
    }

    /// The non-empty fields as JSON members (`omitempty`), in order.
    func jsonMembers(escapeHTML: Bool) -> [String] {
        fields.filter { !$0.value.isEmpty }.map {
            JSONText.goString($0.key, escapeHTML: escapeHTML) + ":"
                + JSONText.goString($0.value, escapeHTML: escapeHTML)
        }
    }

    /// Parses the extensions of `certificate` (`certificate.ParseExtensions`).
    /// The deprecated v1 extensions hold raw strings; v2 ones hold a DER
    /// string with no trailing bytes.
    public init(certificate: Certificate) throws {
        for ext in certificate.extensions {
            let arc = ext.oid.oidComponents
            guard arc.count == 9, Array(arc.prefix(8)) == [1, 3, 6, 1, 4, 1, 57264, 1] else { continue }
            let raw = String(decoding: ext.value, as: UTF8.self)
            switch arc[8] {
            case 1: issuer = raw
            case 2: githubWorkflowTrigger = raw
            case 3: githubWorkflowSHA = raw
            case 4: githubWorkflowName = raw
            case 5: githubWorkflowRepository = raw
            case 6: githubWorkflowRef = raw
            case 8: issuer = try Self.derString(ext.value)
            case 9: buildSignerURI = try Self.derString(ext.value)
            case 10: buildSignerDigest = try Self.derString(ext.value)
            case 11: runnerEnvironment = try Self.derString(ext.value)
            case 12: sourceRepositoryURI = try Self.derString(ext.value)
            case 13: sourceRepositoryDigest = try Self.derString(ext.value)
            case 14: sourceRepositoryRef = try Self.derString(ext.value)
            case 15: sourceRepositoryIdentifier = try Self.derString(ext.value)
            case 16: sourceRepositoryOwnerURI = try Self.derString(ext.value)
            case 17: sourceRepositoryOwnerIdentifier = try Self.derString(ext.value)
            case 18: buildConfigURI = try Self.derString(ext.value)
            case 19: buildConfigDigest = try Self.derString(ext.value)
            case 20: buildTrigger = try Self.derString(ext.value)
            case 21: runInvocationURI = try Self.derString(ext.value)
            case 22: sourceRepositoryVisibilityAtSigning = try Self.derString(ext.value)
            default: break
            }
        }
    }

    /// Go's `asn1.Unmarshal` into a string: UTF8String, PrintableString,
    /// IA5String, NumericString or T61String, nothing after it.
    static func derString(_ value: ArraySlice<UInt8>) throws -> String {
        let node: ASN1Node
        do {
            node = try DER.parse(value)
        } catch {
            throw SigstoreError("unexpected error unmarshalling DER-encoded string", error)
        }
        guard node.encodedBytes.count == value.count else {
            throw SigstoreError("unexpected trailing bytes in DER-encoded string")
        }
        let stringTags: [ASN1Identifier] = [
            .utf8String, .printableString, .ia5String, .numericString, .teletexString
        ]
        guard stringTags.contains(node.identifier), case .primitive(let bytes) = node.content else {
            throw SigstoreError("unexpected error unmarshalling DER-encoded string: asn1: structure error: tags don't "
                + "match")
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// `certificate.CompareExtensions`: every non-empty field here must
    /// equal the same field of `actual`.
    func mismatch(against actual: FulcioExtensions) -> SigstoreError? {
        for (expected, observed) in zip(fields, actual.fields)
        where !expected.value.isEmpty && expected.value != observed.value {
            return SigstoreError("expected \(expected.name) to be \"\(expected.value)\", got \"\(observed.value)\"")
        }
        return nil
    }
}
