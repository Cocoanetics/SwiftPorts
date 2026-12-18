import Crypto
import Foundation

/// RFC 6962 Merkle inclusion proofs (`transparency-dev/merkle`'s
/// `proof.VerifyInclusion` with the RFC 6962 SHA-256 hasher).
enum MerkleInclusionProof {
    static func leafHash(_ leaf: Data) -> Data {
        var data = Data([0x00])
        data.append(leaf)
        return Data(SHA256.hash(data: data))
    }

    static func childrenHash(_ left: Data, _ right: Data) -> Data {
        var data = Data([0x01])
        data.append(left)
        data.append(right)
        return Data(SHA256.hash(data: data))
    }

    /// Recomputes the root from `leafHash` at `index` in a tree of `size`
    /// leaves and compares it with `root`.
    static func verify(index: UInt64, size: UInt64, leafHash: Data, proof: [Data], root: Data) throws {
        guard index < size else {
            throw SigstoreError("index is beyond size: \(index) >= \(size)")
        }
        guard leafHash.count == 32 else {
            throw SigstoreError("leafHash has unexpected size \(leafHash.count), want 32")
        }
        let inner = UInt64.bitWidth - (index ^ (size - 1)).leadingZeroBitCount
        let border = (index >> UInt64(inner)).nonzeroBitCount
        guard proof.count == inner + border else {
            throw SigstoreError("wrong proof size \(proof.count), want \(inner + border)")
        }
        var hash = leafHash
        for (level, sibling) in proof.prefix(inner).enumerated() {
            hash = (index >> UInt64(level)) & 1 == 0 ? childrenHash(hash, sibling) : childrenHash(sibling, hash)
        }
        for sibling in proof.dropFirst(inner) {
            hash = childrenHash(sibling, hash)
        }
        guard hash == root else {
            throw SigstoreError("calculated root:\n\(hash.hexString)\n does not match expected "
                + "root:\n\(root.hexString)")
        }
    }
}
