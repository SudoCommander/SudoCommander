import Foundation

/// OAuth failure messages never include a URL, provider error body, code or token.
enum CopilotOAuthError: LocalizedError, Equatable {
    case storage, browser, timeout, declined, callback, identity, accountChanged
    case network, signInRequired, invalidClient, permission, unconfirmedRevocation

    var errorDescription: String? {
        switch self {
        case .storage:
            return String(localized: "Copilot could not access its secure storage. Check Keychain access and try again.")
        case .browser:
            return String(localized: "Could not start ChatGPT sign-in. Check the default browser and try again.")
        case .timeout:
            return String(localized: "ChatGPT sign-in timed out. Start again.")
        case .declined:
            return String(localized: "ChatGPT sign-in was declined or cancelled.")
        case .callback:
            return String(localized: "The ChatGPT sign-in response was incomplete or invalid. Start again.")
        case .identity:
            return String(localized: "Could not verify the ChatGPT account. Sign in again.")
        case .accountChanged:
            return String(localized: "The ChatGPT account changed. Select the account again.")
        case .network:
            return String(localized: "Could not reach the ChatGPT sign-in service. Try again later.")
        case .signInRequired:
            return String(localized: "Sign in to ChatGPT again to continue.")
        case .invalidClient:
            return String(localized: "ChatGPT did not recognize this registration. Check app access in ChatGPT settings.")
        case .permission:
            return String(localized: "Allow SudoCommander to use your ChatGPT plan before sending a request.")
        case .unconfirmedRevocation:
            return String(localized: "Signed out on this Mac. To confirm disconnection, remove the app in ChatGPT settings.")
        }
    }
}

struct CopilotOAuthTransport: Sendable {
    typealias Sender = @Sendable (URLRequest) async throws -> (Data, Int)
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    private static let keys = issuer + "/.well-known/jwks.json"
    private static let revocation = issuer + "/api/accounts/oauth/revoke"

    private let send: Sender

    init(send: @escaping Sender = { try await Self.perform($0) }) {
        self.send = send
    }

    /// OAuth codes and refresh tokens may include reserved characters such as '+'.
    static func form(_ fields: [String: String]) throws -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return try fields.sorted(by: { $0.key < $1.key }).map { key, value in
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw CopilotOAuthError.callback
            }
            return key + "=" + encoded
        }.joined(separator: "&")
    }

    private struct Discovery: Decodable {
        let issuer: String
        let jwksUri: String?
        let revocationEndpoint: String?
    }

    private struct Tokens: Decodable {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let tokenType: String
        let scope: String?
        let expiresIn: Int
        let earliestRefreshAt: Int?
    }

    func exchange(_ grant: CopilotOAuthGrant) async throws -> CopilotOAuthSession {
        try await tokens(client: grant.client, nonce: grant.nonce, previous: nil, fields: [
            "grant_type": "authorization_code", "code": grant.code,
            "redirect_uri": grant.redirectURI, "code_verifier": grant.verifier
        ])
    }

    func refresh(_ current: CopilotOAuthSession, client: String) async throws -> CopilotOAuthSession {
        guard let refresh = current.refresh, !refresh.isEmpty else { throw CopilotOAuthError.signInRequired }
        return try await tokens(client: client, nonce: current.nonce, previous: current,
                                fields: ["grant_type": "refresh_token", "refresh_token": refresh])
    }

    private func tokens(client: String, nonce: String, previous: CopilotOAuthSession?,
                        fields: [String: String]) async throws -> CopilotOAuthSession {
        guard !client.isEmpty, client != CopilotOAuthBrowser.newClient else { throw CopilotOAuthError.invalidClient }
        let body = fields.merging(["client_id": client, "resource": Self.resource]) { _, new in new }
        let (data, status) = try await request(Self.issuer + "/api/accounts/oauth/token", fields: body)
        guard status == 200 else { throw tokenError(data, status: status) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let result = try? decoder.decode(Tokens.self, from: data),
              result.tokenType.lowercased() == "bearer", (1...86_400).contains(result.expiresIn),
              Self.visible(result.accessToken), let identity = result.idToken ?? previous?.identity,
              Self.visible(identity) else { throw CopilotOAuthError.callback }
        // Only a refresh grant without a scope field inherits existing permissions.
        // Never infer plan access from the authorization URL or browser callback.
        let scopes = result.scope.map { Set($0.split(separator: " ").map(String.init)) } ?? previous?.scopes ?? []
        if previous != nil || scopes.contains("offline_access") {
            guard let refresh = result.refreshToken, Self.visible(refresh) else { throw CopilotOAuthError.callback }
        }
        let expires = Date().addingTimeInterval(TimeInterval(result.expiresIn))
        let earliest = result.earliestRefreshAt.flatMap { seconds -> Date? in
            guard seconds > 0, TimeInterval(seconds) <= expires.timeIntervalSince1970 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(seconds))
        }
        return CopilotOAuthSession(access: result.accessToken, refresh: result.refreshToken, identity: identity,
                                   nonce: nonce, scopes: scopes, expires: expires, earliestRefresh: earliest)
    }

    static func visible(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 65_536 && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private func tokenError(_ data: Data, status: Int) -> CopilotOAuthError {
        guard [400, 401, 403].contains(status),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .network }
        let error = root["error"]
        let code = error as? String ?? (error as? [String: Any])?["code"] as? String
        switch code {
        case "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
             "refresh_token_invalidated", "refresh_token_reused": return .signInRequired
        case "invalid_client": return .invalidClient
        default: return .network
        }
    }

    private func discovery() async throws -> Discovery {
        let (data, status) = try await request(Self.issuer + "/.well-known/openid-configuration")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard status == 200, let metadata = try? decoder.decode(Discovery.self, from: data),
              metadata.issuer == Self.issuer else { throw CopilotOAuthError.network }
        return metadata
    }

    func verify(_ session: CopilotOAuthSession, client: String, refresh: Bool) async throws -> CopilotOAuthIdentity {
        // Refresh issuer keys on every exchange for key rotation. No token-supplied URL is ever followed.
        guard try await discovery().jwksUri == Self.keys else { throw CopilotOAuthError.network }
        let (keys, status) = try await request(Self.keys)
        guard status == 200 else { throw CopilotOAuthError.network }
        try Task.checkCancellation()
        return try CopilotOAuthIdentity.verify(session.identity, keys: keys, client: client, nonce: session.nonce, refresh: refresh)
    }

    func revoke(client: String, refresh: String?) async -> Bool {
        guard let refresh, !refresh.isEmpty else { return true }
        for attempt in 0..<2 {
            do {
                if attempt > 0 { try await Task.sleep(for: .milliseconds(500)) }
                guard try await discovery().revocationEndpoint == Self.revocation else { return false }
                let (_, status) = try await request(Self.revocation, fields: [
                    "token": refresh, "token_type_hint": "refresh_token", "client_id": client
                ])
                if status < 500 { return status == 200 }
            } catch {
                if Task.isCancelled { return false }
            }
        }
        return false
    }

    private func request(_ endpoint: String, fields: [String: String]? = nil) async throws -> (Data, Int) {
        try Task.checkCancellation()
        guard let url = URL(string: endpoint) else { throw CopilotOAuthError.network }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let fields {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(try Self.form(fields).utf8)
        }
        do {
            return try await send(request)
        } catch {
            try Task.checkCancellation()
            throw CopilotOAuthError.network
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func perform(_ request: URLRequest) async throws -> (Data, Int) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw CopilotOAuthError.network }
        var data = Data()
        for try await byte in stream {
            guard data.count < 512 * 1024 else { throw CopilotOAuthError.network }
            data.append(byte)
        }
        return (data, http.statusCode)
    }
}
