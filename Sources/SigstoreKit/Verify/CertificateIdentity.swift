import Foundation

/// sigstore-go's `verify.CertificateIdentity`: a Subject Alternative Name
/// matcher, an OIDC issuer matcher and expected Fulcio extension values.
/// A certificate matches when all three do.
///
/// Patterns are unanchored searches, like Go's `regexp.MatchString`;
/// they run on `NSRegularExpression`, whose syntax covers the RE2 that gh
/// builds (`(?i)`, `^`, `$`, escapes, groups, alternation).
public struct CertificateIdentity: Sendable, Equatable {
    public struct SubjectAlternativeNameMatcher: Sendable, Equatable {
        /// Exact value, or empty.
        public var subjectAlternativeName: String
        /// Pattern source, or empty.
        public var regexp: String
    }

    public struct IssuerMatcher: Sendable, Equatable {
        public var issuer: String
        public var regexp: String
    }

    public var subjectAlternativeName: SubjectAlternativeNameMatcher
    public var issuer: IssuerMatcher
    public var extensions: FulcioExtensions

    /// `NewSANMatcher` + `NewIssuerMatcher` + `NewCertificateIdentity`:
    /// both patterns must compile, each matcher needs a value or a
    /// pattern, and the issuer belongs in its matcher, not in `extensions`.
    public init(
        subjectAlternativeName: String,
        subjectAlternativeNameRegexp: String,
        issuer: String,
        issuerRegexp: String,
        extensions: FulcioExtensions
    ) throws {
        _ = try Self.compile(subjectAlternativeNameRegexp)
        _ = try Self.compile(issuerRegexp)
        if subjectAlternativeName.isEmpty, subjectAlternativeNameRegexp.isEmpty {
            throw SigstoreError("when verifying a certificate identity, there must be subject alternative name "
                + "criteria")
        }
        if issuer.isEmpty, issuerRegexp.isEmpty {
            throw SigstoreError("when verifying a certificate identity, must specify Issuer criteria")
        }
        if !extensions.issuer.isEmpty {
            throw SigstoreError("please specify issuer in IssuerMatcher, not Extensions")
        }
        self.subjectAlternativeName = SubjectAlternativeNameMatcher(
            subjectAlternativeName: subjectAlternativeName, regexp: subjectAlternativeNameRegexp)
        self.issuer = IssuerMatcher(issuer: issuer, regexp: issuerRegexp)
        self.extensions = extensions
    }

    static func compile(_ pattern: String) throws -> NSRegularExpression? {
        guard !pattern.isEmpty else { return nil }
        do {
            return try NSRegularExpression(pattern: pattern)
        } catch {
            throw SigstoreError("error parsing regexp: invalid pattern: `\(pattern)`")
        }
    }

    static func matches(_ pattern: String, _ value: String) -> Bool {
        guard let regex = try? compile(pattern) else { return false }
        return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }

    /// `CertificateIdentity.Verify`.
    public func verify(_ summary: CertificateSummary) throws {
        let san = subjectAlternativeName
        if !san.subjectAlternativeName.isEmpty, summary.subjectAlternativeName != san.subjectAlternativeName {
            throw SigstoreError("expected SAN value \"\(san.subjectAlternativeName)\", got "
                + "\"\(summary.subjectAlternativeName)\"")
        }
        if !san.regexp.isEmpty, !Self.matches(san.regexp, summary.subjectAlternativeName) {
            throw SigstoreError("expected SAN value to match regex \"\(san.regexp)\", got "
                + "\"\(summary.subjectAlternativeName)\"")
        }
        if !issuer.issuer.isEmpty, summary.extensions.issuer != issuer.issuer {
            throw SigstoreError("expected issuer value \"\(issuer.issuer)\", got \"\(summary.extensions.issuer)\"")
        }
        if !issuer.regexp.isEmpty, !Self.matches(issuer.regexp, summary.extensions.issuer) {
            throw SigstoreError("expected issuer value to match regex \"\(issuer.regexp)\", got "
                + "\"\(summary.extensions.issuer)\"")
        }
        if let mismatch = extensions.mismatch(against: summary.extensions) {
            throw mismatch
        }
    }

    /// The identity as `encoding/json` writes it in `verifiedIdentity`.
    func json(escapeHTML: Bool) -> String {
        func matcher(_ key: String, _ value: String, _ regexp: String) -> String {
            var members = [JSONText.goString(key, escapeHTML: escapeHTML) + ":"
                + JSONText.goString(value, escapeHTML: escapeHTML)]
            if !regexp.isEmpty { members.append("\"regexp\":\(JSONText.goString(regexp, escapeHTML: escapeHTML))") }
            return "{" + members.joined(separator: ",") + "}"
        }
        let members = [
            "\"subjectAlternativeName\":" + matcher(
                "subjectAlternativeName", subjectAlternativeName.subjectAlternativeName, subjectAlternativeName.regexp),
            "\"issuer\":" + matcher("issuer", issuer.issuer, issuer.regexp)
        ] + extensions.jsonMembers(escapeHTML: escapeHTML)
        return "{" + members.joined(separator: ",") + "}"
    }
}
