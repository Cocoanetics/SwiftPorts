import Foundation

/// Docker's AuthConfig fields consumed by authn.DefaultKeychain.
struct OCIRegistryCredential: Sendable, Equatable, Decodable {
    var username = ""
    var password = ""
    var identityToken = ""
    var registryToken = ""

    init(username: String = "", password: String = "", identityToken: String = "", registryToken: String = "") {
        self.username = username
        self.password = password
        self.identityToken = identityToken
        self.registryToken = registryToken
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        username = try fields.decodeIfPresent(String.self, forKey: .username) ?? ""
        password = try fields.decodeIfPresent(String.self, forKey: .password) ?? ""
        identityToken = try fields.decodeIfPresent(String.self, forKey: .identityToken) ?? ""
        registryToken = try fields.decodeIfPresent(String.self, forKey: .registryToken) ?? ""
        if let auth = try fields.decodeIfPresent(String.self, forKey: .auth), !auth.isEmpty {
            guard let bytes = Data(base64Encoded: auth),
                  let decoded = String(data: bytes, encoding: .utf8), let colon = decoded.firstIndex(of: ":"),
                  colon != decoded.startIndex else { throw AttestationError("invalid auth configuration file") }
            username = String(decoded[..<colon])
            password = String(decoded[decoded.index(after: colon)...])
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        }
    }

    private enum CodingKeys: String, CodingKey {
        case username, password, auth
        case identityToken = "identitytoken"
        case registryToken = "registrytoken"
    }

    var basicAuthorization: String? {
        guard !username.isEmpty || !password.isEmpty else { return nil }
        return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }
}
