import Foundation
import ShellKit
import SigstoreKit

/// gh's `api.Attestation`: one attestation from the API or a bundle file.
struct Attestation: Sendable {
    var bundle: SigstoreBundle?
    var bundleURL: String = ""
    var initiator: String = ""

    /// The attestation as gh's `--format json` exporter writes it:
    /// `encoding/json` with HTML escaping off, the bundle as protobuf JSON.
    func json() -> String {
        "{\"bundle\":\(bundle?.protoJSON() ?? "null"),"
            + "\"bundle_url\":\(JSONText.goString(bundleURL, escapeHTML: false)),"
            + "\"initiator\":\(JSONText.goString(initiator, escapeHTML: false))}"
    }

    /// Decodes the API's `{"attestations": [...]}` page the way
    /// `encoding/json` fills `AttestationsResponse`: unknown members are
    /// ignored, and each `bundle` goes through the bundle's own strict
    /// protobuf-JSON parser and validation.
    static func page(from data: Data) throws -> [Attestation] {
        let document = try JSONValue.parse(data)
        guard let members = document.objectValue else {
            throw AttestationError("json: cannot unmarshal into Go value of type api.AttestationsResponse")
        }
        guard let list = members["attestations"], list != .null else { return [] }
        guard let elements = list.arrayValue else {
            throw AttestationError("json: cannot unmarshal attestations into Go value of type []*api.Attestation")
        }
        return try elements.compactMap { element in
            guard element != .null else { return nil }
            guard let fields = element.objectValue else {
                throw AttestationError("json: cannot unmarshal into Go value of type api.Attestation")
            }
            var attestation = Attestation()
            if let bundle = fields["bundle"], bundle != .null {
                attestation.bundle = try SigstoreBundle(jsonValue: bundle)
            }
            attestation.bundleURL = fields["bundle_url"]?.stringValue ?? ""
            attestation.initiator = fields["initiator"]?.stringValue ?? ""
            return attestation
        }
    }

    /// `verification.GetLocalAttestations`: a `.json` file holds one
    /// bundle, a `.jsonl` file a stream of them. The path resolves against
    /// the shell's working directory and passes its sandbox first.
    static func local(path: String) async throws -> [Attestation] {
        let ext = GoPath.ext(path)
        guard ext == ".json" || ext == ".jsonl" else {
            throw AttestationError("bundle file extension not supported, must be json or jsonl")
        }
        let file = Shell.resolve(path)
        try await Shell.authorize(file)
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            throw AttestationError(
                "could not load content from file path \(path): open \(path): \(GoPath.openError(file.path))")
        }
        do {
            if ext == ".json" {
                return [Attestation(bundle: try SigstoreBundle(json: data))]
            }
            let bundles = try JSONValue.parseStream(data).map { Attestation(bundle: try SigstoreBundle(jsonValue: $0)) }
            guard !bundles.isEmpty else { throw AttestationError("provided bundle file is empty") }
            return bundles
        } catch let error as SigstoreError where error.message.contains("validation error") {
            // `errors.Is(err, bundle.ErrValidation)` errors pass through as is.
            throw AttestationError(error.message)
        } catch let error as AttestationError {
            throw error
        } catch {
            throw AttestationError("bundle content could not be parsed", error)
        }
    }

    /// `api.FilterAttestations`: in-toto DSSE attestations whose statement
    /// has `predicateType`.
    static func filter(_ attestations: [Attestation], predicateType: String) throws -> [Attestation] {
        let filtered = attestations.filter { attestation in
            guard let envelope = attestation.bundle?.dsseEnvelope,
                  envelope.payloadType == DSSEEnvelope.inTotoPayloadType,
                  let statement = try? JSONValue.parse(envelope.payload),
                  let members = statement.objectValue
            else { return false }
            let type = members["predicateType"]
                ?? members.first { $0.key.lowercased() == "predicatetype" }?.value
            return type?.stringValue == predicateType
        }
        guard !filtered.isEmpty else {
            throw AttestationError("no attestations found with predicate type: \(predicateType)")
        }
        return filtered
    }
}
