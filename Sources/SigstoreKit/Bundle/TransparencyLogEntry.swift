import Foundation

/// `dev.sigstore.rekor.v1.TransparencyLogEntry`: a Rekor entry with its
/// inclusion promise (signed entry timestamp) and/or inclusion proof.
public struct TransparencyLogEntry: Sendable, Equatable {
    public var logIndex: Int64
    /// The log's key ID (`logId.keyId`); nil when `logId` is absent.
    public var logKeyID: Data?
    public var kind: String?
    public var kindVersion: String?
    public var integratedTime: Int64
    /// The signed entry timestamp; nil when `inclusionPromise` is absent.
    public var signedEntryTimestamp: Data?
    public var inclusionProof: InclusionProof?
    public var canonicalizedBody: Data?

    /// `dev.sigstore.rekor.v1.InclusionProof`.
    public struct InclusionProof: Sendable, Equatable {
        public var logIndex: Int64
        public var rootHash: Data
        public var treeSize: Int64
        public var hashes: [Data]
        /// The signed checkpoint note; nil when `checkpoint` is absent.
        public var checkpoint: String?
    }

    init(json: JSONValue) throws {
        var reader = try ProtoJSONReader(json, message: "dev.sigstore.rekor.v1.TransparencyLogEntry")
        logIndex = try reader.int64("logIndex", "log_index") ?? 0
        if let logID = try reader.message("logId", "log_id") {
            var id = try ProtoJSONReader(logID, message: "dev.sigstore.common.v1.LogId")
            logKeyID = try id.bytes("keyId", "key_id")
            try id.finish()
        }
        if let kindVersion = try reader.message("kindVersion", "kind_version") {
            var versionReader = try ProtoJSONReader(kindVersion, message: "dev.sigstore.rekor.v1.KindVersion")
            kind = try versionReader.string("kind", "kind") ?? ""
            self.kindVersion = try versionReader.string("version", "version") ?? ""
            try versionReader.finish()
        }
        integratedTime = try reader.int64("integratedTime", "integrated_time") ?? 0
        if let promise = try reader.message("inclusionPromise", "inclusion_promise") {
            var promiseReader = try ProtoJSONReader(promise, message: "dev.sigstore.rekor.v1.InclusionPromise")
            signedEntryTimestamp = try promiseReader.bytes("signedEntryTimestamp", "signed_entry_timestamp") ?? Data()
            try promiseReader.finish()
        }
        if let proof = try reader.message("inclusionProof", "inclusion_proof") {
            var proofReader = try ProtoJSONReader(proof, message: "dev.sigstore.rekor.v1.InclusionProof")
            let proofIndex = try proofReader.int64("logIndex", "log_index") ?? 0
            let rootHash = try proofReader.bytes("rootHash", "root_hash") ?? Data()
            let treeSize = try proofReader.int64("treeSize", "tree_size") ?? 0
            let hashes = try proofReader.array("hashes", "hashes").map { element -> Data in
                guard let text = element.stringValue, let data = Base64.decodeLenient(text) else {
                    throw SigstoreError("proto: invalid value for bytes field hashes")
                }
                return data
            }
            var checkpoint: String?
            if let checkpointValue = try proofReader.message("checkpoint", "checkpoint") {
                var checkpointReader = try ProtoJSONReader(checkpointValue, message: "dev.sigstore.rekor.v1.Checkpoint")
                checkpoint = try checkpointReader.string("envelope", "envelope") ?? ""
                try checkpointReader.finish()
            }
            try proofReader.finish()
            inclusionProof = InclusionProof(
                logIndex: proofIndex, rootHash: rootHash, treeSize: treeSize, hashes: hashes, checkpoint: checkpoint)
        }
        canonicalizedBody = try reader.bytes("canonicalizedBody", "canonicalized_body")
        try reader.finish()
    }

    /// sigstore-go's `tlog.ParseTransparencyLogEntry`: required fields,
    /// a checkpoint on any inclusion proof, and a body whose kind and
    /// version match the entry's.
    func parsed() throws -> Parsed {
        guard let body = canonicalizedBody, logIndex >= 0, let keyID = logKeyID,
              let kind, let kindVersion
        else {
            throw SigstoreError("validation error: nil value in transaction log entry")
        }
        if let proof = inclusionProof {
            guard let checkpoint = proof.checkpoint else {
                throw SigstoreError("inclusion proof missing required checkpoint")
            }
            guard !checkpoint.isEmpty else {
                throw SigstoreError("inclusion proof checkpoint empty")
            }
        }
        let rekorBody: RekorEntryBody
        do {
            rekorBody = try RekorEntryBody(canonicalizedBody: body)
        } catch {
            throw SigstoreError("entry body is not a recognizable Rekor v1 or Rekor v2 type", error)
        }
        guard rekorBody.kind == kind, rekorBody.apiVersion == kindVersion else {
            throw SigstoreError("kind and version mismatch: \(rekorBody.kind)/\(rekorBody.apiVersion) != "
                + "\(kind)/\(kindVersion)")
        }
        return Parsed(entry: self, logKeyID: keyID, body: rekorBody)
    }

    /// An entry that passed ``parsed()``.
    public struct Parsed: Sendable {
        public let entry: TransparencyLogEntry
        public let logKeyID: Data
        public let body: RekorEntryBody

        public var hasInclusionPromise: Bool { entry.signedEntryTimestamp != nil }
        public var hasInclusionProof: Bool { entry.inclusionProof != nil }
        public var integratedTime: Date? {
            entry.integratedTime == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(entry.integratedTime))
        }
    }

    func protoJSON() -> String {
        var fields: [String] = []
        if logIndex != 0 { fields.append("\"logIndex\":\"\(logIndex)\"") }
        if let logKeyID {
            let keyID = logKeyID.isEmpty ? "{}" : "{\"keyId\":\"\(logKeyID.base64EncodedString())\"}"
            fields.append("\"logId\":" + keyID)
        }
        if let kind, let kindVersion {
            var members: [String] = []
            if !kind.isEmpty { members.append("\"kind\":\(JSONText.protoString(kind))") }
            if !kindVersion.isEmpty { members.append("\"version\":\(JSONText.protoString(kindVersion))") }
            fields.append("\"kindVersion\":{" + members.joined(separator: ",") + "}")
        }
        if integratedTime != 0 { fields.append("\"integratedTime\":\"\(integratedTime)\"") }
        if let signedEntryTimestamp {
            fields.append("\"inclusionPromise\":" + (signedEntryTimestamp.isEmpty
                ? "{}" : "{\"signedEntryTimestamp\":\"\(signedEntryTimestamp.base64EncodedString())\"}"))
        }
        if let proof = inclusionProof {
            var members: [String] = []
            if proof.logIndex != 0 { members.append("\"logIndex\":\"\(proof.logIndex)\"") }
            if !proof.rootHash.isEmpty { members.append("\"rootHash\":\"\(proof.rootHash.base64EncodedString())\"") }
            if proof.treeSize != 0 { members.append("\"treeSize\":\"\(proof.treeSize)\"") }
            if !proof.hashes.isEmpty {
                let hashes = proof.hashes.map { "\"\($0.base64EncodedString())\"" }
                members.append("\"hashes\":[" + hashes.joined(separator: ",") + "]")
            }
            if let checkpoint = proof.checkpoint {
                let envelope = checkpoint.isEmpty ? "{}" : "{\"envelope\":\(JSONText.protoString(checkpoint))}"
                members.append("\"checkpoint\":" + envelope)
            }
            fields.append("\"inclusionProof\":{" + members.joined(separator: ",") + "}")
        }
        if let canonicalizedBody, !canonicalizedBody.isEmpty {
            fields.append("\"canonicalizedBody\":\"\(canonicalizedBody.base64EncodedString())\"")
        }
        return "{" + fields.joined(separator: ",") + "}"
    }
}
