import Crypto
import Foundation
import X509

/// A Rekor v1 signed checkpoint: a signed note whose text is
/// `origin\nsize\nbase64(rootHash)\n[other lines]`, followed by a blank
/// line and `— <name> <base64(keyHash ‖ signature)>` lines.
/// Rekor's `util.SignedCheckpoint`.
struct SignedCheckpoint {
    let note: String
    let origin: String
    let size: UInt64
    let rootHash: Data
    let signatures: [(name: String, keyHash: UInt32, signature: Data)]

    /// `SignedCheckpoint.UnmarshalText`.
    init(_ text: String) throws {
        let data = Array(text.utf8)
        guard let split = Self.lastIndex(of: Array("\n\n".utf8), in: data) else {
            throw SigstoreError("unmarshalling signed note: malformed note")
        }
        let noteBytes = data[..<(split + 1)]
        let signatureBytes = data[(split + 2)...]
        guard signatureBytes.last == UInt8(ascii: "\n") else {
            throw SigstoreError("unmarshalling signed note: malformed note")
        }
        note = String(decoding: noteBytes, as: UTF8.self)
        var signatures: [(String, UInt32, Data)] = []
        for line in String(decoding: signatureBytes, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 3, fields[0] == "\u{2014}" else {
                throw SigstoreError("unmarshalling signed note: parsing signature: unexpected EOF")
            }
            guard let decoded = Base64.decodeStandard(String(fields[2])) else {
                throw SigstoreError("unmarshalling signed note: decoding signature: illegal base64 data")
            }
            guard decoded.count >= 5 else {
                throw SigstoreError("unmarshalling signed note: signature is too small")
            }
            let hash = decoded.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            signatures.append((String(fields[1]), hash, Data(decoded.dropFirst(4))))
        }
        guard !signatures.isEmpty else {
            throw SigstoreError("unmarshalling signed note: no signatures found in input")
        }
        self.signatures = signatures

        let lines = note.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 4 else {
            throw SigstoreError("unmarshalling checkpoint: invalid checkpoint - too few newlines")
        }
        origin = String(lines[0])
        guard !origin.isEmpty else {
            throw SigstoreError("unmarshalling checkpoint: invalid checkpoint - empty ecosystem")
        }
        guard let size = UInt64(lines[1]) else {
            throw SigstoreError("unmarshalling checkpoint: invalid checkpoint - size invalid")
        }
        self.size = size
        guard let hash = Base64.decodeStandard(String(lines[2])) else {
            throw SigstoreError("unmarshalling checkpoint: invalid checkpoint - invalid hash")
        }
        rootHash = hash
    }

    /// `SignedNote.Verify`: every signature must be by `key` (matching the
    /// 4-byte hash of its DER public key) and must verify over the note.
    func isValid(publicKeyDER: Data, publicKey: Certificate.PublicKey) -> Bool {
        let keyHash = SHA256.hash(data: publicKeyDER).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let message = Data(note.utf8)
        for signature in signatures {
            guard signature.keyHash == keyHash,
                  TransparencyLogVerifier.verify(signature.signature, over: message, with: publicKey)
            else { return false }
        }
        return true
    }

    private static func lastIndex(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard haystack.count >= needle.count else { return nil }
        var index = haystack.count - needle.count
        while index >= 0 {
            if Array(haystack[index..<index + needle.count]) == needle { return index }
            index -= 1
        }
        return nil
    }
}
