import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import SigstoreKit
import ShellKit

extension OCIRegistryClient {
    func request(
        _ reference: OCIReference, path: String, accept: String = OCIRegistryClient.manifestMediaTypes,
        statuses: [Int] = [200]
    ) async throws -> (Data, HTTPURLResponse) {
        if schemes[reference.context] == nil { try await prepare(reference) }
        let url = reference.url(path, scheme: schemes[reference.context] ?? "https")
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(authorizations[reference.context], forHTTPHeaderField: "Authorization")
        var (body, response) = try await send(request)
        if response.statusCode == 401, response.url?.host == url.host,
           let challenge = OCIRegistryChallenge(response.value(forHTTPHeaderField: "WWW-Authenticate") ?? "") {
            try await authenticate(reference, challenge: challenge)
            request.setValue(authorizations[reference.context], forHTTPHeaderField: "Authorization")
            (body, response) = try await send(request)
        }
        guard statuses.contains(response.statusCode) else {
            throw OCIRegistryFailure(url: url, status: response.statusCode, body: body)
        }
        return (body, response)
    }

    private func prepare(_ reference: OCIReference) async throws {
        let credential = try await credentials(reference)
        configs[reference.context] = credential
        var scheme = "https"
        let result: (Data, HTTPURLResponse)
        do {
            result = try await ping(reference, scheme: scheme)
        } catch {
            guard reference.allowsHTTP else { throw error }
            scheme = "http"
            result = try await ping(reference, scheme: scheme)
        }
        schemes[reference.context] = scheme
        authorizations[reference.context] = credential.basicAuthorization
        if let challenge = OCIRegistryChallenge(result.1.value(forHTTPHeaderField: "WWW-Authenticate") ?? "") {
            try await authenticate(reference, challenge: challenge)
        }
    }

    private func ping(_ reference: OCIReference, scheme: String) async throws -> (Data, HTTPURLResponse) {
        let url = reference.url("", scheme: scheme)
        let (body, response) = try await send(URLRequest(url: url))
        guard [200, 401].contains(response.statusCode) else {
            throw OCIRegistryFailure(url: url, status: response.statusCode, body: body)
        }
        return (body, response)
    }

    private func authenticate(_ reference: OCIReference, challenge: OCIRegistryChallenge) async throws {
        let credential = configs[reference.context] ?? OCIRegistryCredential()
        guard challenge.scheme == "bearer" else {
            authorizations[reference.context] = credential.basicAuthorization
            return
        }
        if !credential.registryToken.isEmpty {
            authorizations[reference.context] = "Bearer " + credential.registryToken
            return
        }
        guard let realm = challenge.parameters["realm"], let url = URL(string: realm) else {
            throw AttestationError("malformed www-authenticate, missing realm: \(challenge.parameters)")
        }
        try OCIRedirectPolicy.validateRealm(url, registry: reference.registry,
                                          insecure: schemes[reference.context] == "http")
        let scope = challenge.parameters["scope"].map { $0 == reference.scope ? [$0] : [$0, reference.scope] }
            ?? [reference.scope]
        let service = challenge.parameters["service"] ?? ""
        var fields = scope.map { ("scope", $0) } + [("service", service)]
        var request: URLRequest
        if !credential.identityToken.isEmpty {
            fields = [("scope", scope.joined(separator: " ")), ("client_id", "go-containerregistry"),
                      ("grant_type", "refresh_token"), ("refresh_token", credential.identityToken)]
            if !service.isEmpty { fields.append(("service", service)) }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data(Self.form(fields).utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        } else {
            request = Self.basicTokenRequest(url: url, fields: fields, credential: credential)
        }
        var (body, response) = try await send(request, realmRegistry: reference.registry,
                                              insecure: schemes[reference.context] == "http")
        if response.statusCode == 404, !credential.identityToken.isEmpty {
            request = Self.basicTokenRequest(url: url,
                fields: scope.map { ("scope", $0) } + [("service", service)], credential: credential)
            (body, response) = try await send(request, realmRegistry: reference.registry,
                                            insecure: schemes[reference.context] == "http")
        }
        guard response.statusCode == 200 else {
            // Token bodies can contain secrets. Report only status and registry codes.
            throw OCIRegistryFailure(url: url, status: response.statusCode, body: body)
        }
        let token = try JSONValue.parse(body).objectValue
        let access = token?["access_token"]?.stringValue ?? ""
        let value = access.isEmpty ? token?["token"]?.stringValue ?? "" : access
        guard !value.isEmpty else { throw AttestationError("no token in bearer response") }
        authorizations[reference.context] = "Bearer " + value
        if let refresh = token?["refresh_token"]?.stringValue, !refresh.isEmpty {
            configs[reference.context] = OCIRegistryCredential(identityToken: refresh)
        }
    }

    private static func basicTokenRequest(
        url: URL, fields: [(String, String)], credential: OCIRegistryCredential
    ) -> URLRequest {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let names = Set(fields.map(\.0))
        let existing = (components.queryItems ?? []).filter { !names.contains($0.name) }
            .map { ($0.name, $0.value ?? "") }
        components.percentEncodedQuery = form(existing + fields)
        var request = URLRequest(url: components.url!)
        request.setValue(credential.basicAuthorization, forHTTPHeaderField: "Authorization")
        return request
    }

    private static func form(_ fields: [(String, String)]) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        func encode(_ text: String) -> String {
            text.addingPercentEncoding(withAllowedCharacters: allowed)!.replacingOccurrences(of: "%20", with: "+")
        }
        return fields.sorted { $0.0 < $1.0 }.map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&")
    }

    private func send(
        _ request: URLRequest, realmRegistry: String? = nil, insecure: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        try await Shell.authorize(request.url!)
        let policy = OCIRedirectPolicy(origin: request.url!, realmRegistry: realmRegistry, insecure: insecure)
        if realmRegistry != nil {
            return try await OCITokenDownload.data(for: request, session: session, redirects: policy)
        }
        let transport = URLSession(configuration: session.configuration, delegate: policy, delegateQueue: nil)
        defer { transport.invalidateAndCancel() }
        let (body, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AttestationError("invalid registry response") }
        return (body, http)
    }
}
