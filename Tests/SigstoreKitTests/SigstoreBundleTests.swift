import Foundation
import Testing
@testable import SigstoreKit

@Suite struct SigstoreBundleTests {
    @Test func parsesPostBundle() throws {
        let bundle = try SigstoreFixtures.postBundle()
        #expect(try bundle.version() == "v0.3")
        #expect(bundle.minVersion("0.2"))
        #expect(bundle.dsseEnvelope?.payloadType == "application/vnd.in-toto+json")
        let entries = try bundle.tlogEntries()
        #expect(entries.count == 1)
        #expect(entries[0].entry.logIndex == 4_447_343_365)
        #expect(entries[0].entry.integratedTime == 1_797_500_916)
        #expect(entries[0].body.kind == "dsse")
        #expect(entries[0].hasInclusionPromise && entries[0].hasInclusionProof)
    }

    /// Re-serializing matches upstream's `json.Marshal(bundle)` byte for
    /// byte: protobuf declaration order (the certificate before the tlog
    /// entries), unlike the API's own member order.
    @Test func reencodesLikeProtojson() throws {
        let bundle = try SigstoreFixtures.postBundle()
        let upstream = try SigstoreFixtures.data("upstream/post-bundle-protojson.json")
        #expect(bundle.protoJSON() == String(decoding: upstream, as: UTF8.self))
    }

    @Test func acceptsProtoFieldNamesAndRejectsUnknownFields() throws {
        let snake = """
            {"media_type":"application/vnd.dev.sigstore.bundle.v0.3+json",
             "verification_material":{"public_key":{"hint":"k"}},
             "dsse_envelope":{"payload":"e30","payload_type":"application/vnd.in-toto+json"}}
            """
        let bundle = try SigstoreBundle(json: Data(snake.utf8))
        #expect(bundle.dsseEnvelope?.payload == Data("{}".utf8))
        let unknown = snake.replacingOccurrences(of: "\"media_type\"", with: "\"extra\":1,\"media_type\"")
        #expect(throws: SigstoreError.self) { try SigstoreBundle(json: Data(unknown.utf8)) }
    }

    @Test func validatesMediaTypeAndContent() throws {
        func bundle(_ json: String) throws -> SigstoreBundle { try SigstoreBundle(json: Data(json.utf8)) }
        let material = #""verificationMaterial":{"publicKey":{"hint":"k"}}"#
        let envelope = #""dsseEnvelope":{"payload":"e30=","payloadType":"t"}"#
        #expect(throws: SigstoreError.self) {
            try bundle(#"{"mediaType":"application/json",\#(material),\#(envelope)}"#)
        }
        #expect(throws: SigstoreError.self) {
            try bundle(#"{"mediaType":"application/vnd.dev.sigstore.bundle.v0.4+json",\#(material),\#(envelope)}"#)
        }
        #expect(throws: SigstoreError.self) {
            try bundle(#"{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json",\#(material)}"#)
        }
        let old = try bundle(
            #"{"mediaType":"application/vnd.dev.sigstore.bundle+json;version=0.1",\#(material),\#(envelope)}"#)
        #expect(try old.version() == "v0.1")
        #expect(!old.minVersion("0.2"))
    }

    @Test func goStyleStringsAndFloats() {
        #expect(JSONText.goString("a<b>&\u{2028}", escapeHTML: true) == "\"a\\u003cb\\u003e\\u0026\\u2028\"")
        #expect(JSONText.goString("a<b", escapeHTML: false) == #""a<b""#)
        #expect(JSONText.protoString("tab\t\u{01}") == "\"tab\\t\\u0001\"")
        #expect(JSONText.goFloat(1) == "1")
        #expect(JSONText.goFloat(1.5) == "1.5")
        #expect(JSONText.goFloat(1e21) == "1e+21")
        #expect(JSONText.goFloat(0.0000001) == "1e-7")
        #expect(JSONText.goFloat(123_456_789) == "123456789")
        #expect(JSONText.goFloat(0.001) == "0.001")
    }

    @Test func compactKeepsOrderAndEscapes() throws {
        let input = Data("{ \"b\" : [1, 2],\n \"a\": \"x y\\n\" }".utf8)
        #expect(String(decoding: try JSONCompact.compact(input), as: UTF8.self) == #"{"b":[1,2],"a":"x y\n"}"#)
    }
}
