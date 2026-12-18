import Foundation
import SwiftASN1
import X509

/// Go's `pkix.Name` view of a distinguished name: the parsed `O` list and
/// `Name.String()`, which the certificate summary's `certificateIssuer`
/// prints (`CN=sigstore-intermediate,O=sigstore.dev`).
enum GoName {
    private static let commonName: ASN1ObjectIdentifier = [2, 5, 4, 3]
    private static let serialNumber: ASN1ObjectIdentifier = [2, 5, 4, 5]
    private static let country: ASN1ObjectIdentifier = [2, 5, 4, 6]
    private static let locality: ASN1ObjectIdentifier = [2, 5, 4, 7]
    private static let province: ASN1ObjectIdentifier = [2, 5, 4, 8]
    private static let street: ASN1ObjectIdentifier = [2, 5, 4, 9]
    private static let organization: ASN1ObjectIdentifier = [2, 5, 4, 10]
    private static let organizationalUnit: ASN1ObjectIdentifier = [2, 5, 4, 11]
    private static let postalCode: ASN1ObjectIdentifier = [2, 5, 4, 17]

    /// Attributes `Name.String()` re-derives from the parsed fields.
    private static let parsedTypes: Set<ASN1ObjectIdentifier> = [
        commonName, country, locality, province, street, organization, organizationalUnit, postalCode
    ]

    private static let typeNames: [ASN1ObjectIdentifier: String] = [
        country: "C", organization: "O", organizationalUnit: "OU", commonName: "CN",
        serialNumber: "SERIALNUMBER", locality: "L", province: "ST", street: "STREET", postalCode: "POSTALCODE"
    ]

    private typealias Attribute = RelativeDistinguishedName.Attribute

    static func organizations(_ name: DistinguishedName) -> [String] {
        attributes(name).filter { $0.type == organization }.compactMap { String($0.value) }
    }

    private static func attributes(_ name: DistinguishedName) -> [Attribute] {
        name.flatMap { Array($0) }
    }

    /// `pkix.Name.String()` for a parsed name.
    static func string(_ name: DistinguishedName) -> String {
        let all = attributes(name)
        var values: [ASN1ObjectIdentifier: [String]] = [:]
        var lastCommonName = "", lastSerial = ""
        for attribute in all {
            guard let value = String(attribute.value) else { continue }
            switch attribute.type {
            case commonName: lastCommonName = value
            case serialNumber: lastSerial = value
            case country, locality, province, street, organization, organizationalUnit, postalCode:
                values[attribute.type, default: []].append(value)
            default: break
            }
        }
        // Unparsed attributes first, so they print last.
        var rdns: [[(type: ASN1ObjectIdentifier, text: String)]] = all
            .filter { !parsedTypes.contains($0.type) }
            .map { [($0.type, text(of: $0))] }
        for type in [country, province, locality, street, postalCode, organization, organizationalUnit] {
            if let list = values[type], !list.isEmpty {
                rdns.append(list.map { (type, typeNames[type]! + "=" + escape($0)) })
            }
        }
        if !lastCommonName.isEmpty { rdns.append([(commonName, "CN=" + escape(lastCommonName))]) }
        if !lastSerial.isEmpty { rdns.append([(serialNumber, "SERIALNUMBER=" + escape(lastSerial))]) }
        return rdns.reversed().map { rdn in rdn.map(\.text).joined(separator: "+") }.joined(separator: ",")
    }

    private static func text(of attribute: Attribute) -> String {
        if let typeName = typeNames[attribute.type] {
            return typeName + "=" + escape(String(attribute.value) ?? "")
        }
        var serializer = DER.Serializer()
        if let value = String(attribute.value) {
            let printable = value.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII
                    && (CharacterSet.alphanumerics.contains(scalar) || " '()+,-./:=?".unicodeScalars.contains(scalar))
            }
            if printable, let string = try? ASN1PrintableString(value) {
                try? serializer.serialize(string)
            } else {
                try? serializer.serialize(ASN1UTF8String(value))
            }
        } else {
            try? serializer.serialize(ASN1Any(attribute.value))
        }
        return attribute.type.description + "=#" + Data(serializer.serializedBytes).hexString
    }

    /// `RDNSequence.String()` value escaping.
    private static func escape(_ value: String) -> String {
        let bytes = Array(value.utf8)
        var out = ""
        var offset = 0
        for character in value.unicodeScalars {
            let length = String(character).utf8.count
            var needsEscape = false
            switch character {
            case ",", "+", "\"", "\\", "<", ">", ";": needsEscape = true
            case " ": needsEscape = offset == 0 || offset == bytes.count - 1
            case "#": needsEscape = offset == 0
            default: break
            }
            if needsEscape { out += "\\" }
            out.unicodeScalars.append(character)
            offset += length
        }
        return out
    }
}
