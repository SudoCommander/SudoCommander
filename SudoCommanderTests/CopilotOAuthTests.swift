import CryptoKit
import Security
import XCTest
@testable import SudoCommander

/// All credentials, HTTP responses and RSA signatures in these tests are ephemeral
/// fixtures. No browser, real keychain, loopback listener or external service is used.
final class CopilotOAuthTests: XCTestCase {
    private func fields(_ url: URL) throws -> [String: String] {
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    func test_FirstSignIn_UsesFreshPKCEAndLoopback_ProtectsVerifier() throws {
        let first = try CopilotOAuthBrowser(port: 54321, savedClient: nil)
        let second = try CopilotOAuthBrowser(port: 54321, savedClient: nil)
        let url = try first.authorizationURL(host: "host", hint: "unrelated", consent: false)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "auth.openai.com")
        XCTAssertEqual(url.path, "/api/accounts/authorize")
        let params = try fields(url)
        XCTAssertEqual(params["redirect_uri"], "http://127.0.0.1:54321/auth/callback")
        XCTAssertEqual(params["agent_name_hint"], "SudoCommander")
        XCTAssertEqual(params["client_id"], "dynamic_agent_client")
        XCTAssertEqual(params["ext_agent_host_id"], "host")
        XCTAssertEqual(params["resource"], "https://api.openai.com/v1")
        XCTAssertEqual(params["scope"], "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
        XCTAssertEqual(params["code_challenge_method"], "S256")
        XCTAssertEqual(params["code_challenge"], CopilotOAuthIdentity.encode(Data(SHA256.hash(data: Data(first.verifier.utf8)))))
        XCTAssertNil(params["id_token_hint"])
        XCTAssertNil(params["code_verifier"])
        XCTAssertFalse(url.absoluteString.contains(first.verifier))
        XCTAssertEqual(first.verifier.utf8.count, 43)
        XCTAssertEqual(Set([first.state, first.nonce, first.verifier, second.state, second.nonce, second.verifier]).count, 6)
    }

    func test_BrowserCallback_RejectsConfusionAndWrongState_UsesOnlyIssuedClient() throws {
        let attempt = try CopilotOAuthBrowser(port: 14123, savedClient: nil)
        let header = "GET /auth/callback?state=\(attempt.state)&code=a%2Bb%3D&client_id=registered HTTP/1.1\r\nHost: 127.0.0.1:14123"
        let grant = try XCTUnwrap(attempt.parse(header))
        XCTAssertEqual(grant.client, "registered")
        XCTAssertEqual(grant.code, "a+b=")
        XCTAssertEqual(grant.verifier, attempt.verifier)
        XCTAssertEqual(grant.redirectURI, attempt.redirectURI)
        for (original, replacement) in [
            ("GET ", "POST "), ("/auth/callback?", "/callback?"), ("127.0.0.1", "localhost"),
            (attempt.state, "unrelated"), ("&code=", "&state=other&code="),
            ("&code=", "&%63ode=extra&code="), ("%2B", "%0A"), ("%2B", "%2G")
        ] {
            XCTAssertNil(try attempt.parse(header.replacingOccurrences(of: original, with: replacement)))
        }
        XCTAssertNil(try attempt.parse(header + "\r\nHost: 127.0.0.1:14123"))
        XCTAssertNil(try attempt.parse(header + "\r\nContent-Length: 1"))
        XCTAssertNil(try attempt.parse(header + "\r\nTransfer-Encoding: chunked"))
        XCTAssertThrowsError(try attempt.parse(header.replacingOccurrences(of: "&client_id=registered", with: "")))
        XCTAssertThrowsError(try attempt.parse(header.replacingOccurrences(of: "registered", with: "dynamic_agent_client")))
        XCTAssertThrowsError(try attempt.parse(header.replacingOccurrences(of: "&code=", with: "&error=access_denied&code="))) {
            XCTAssertEqual($0 as? CopilotOAuthError, .declined)
        }
    }

    func test_ReturningSignIn_RejectsClientSwap_RequestsConsentOnlyExplicitly() throws {
        let attempt = try CopilotOAuthBrowser(port: 54321, savedClient: "original")
        let params = try fields(attempt.authorizationURL(host: "host", hint: "hint", consent: false))
        XCTAssertEqual(params["client_id"], "original")
        XCTAssertNil(params["agent_name_hint"])
        XCTAssertNil(params["prompt"])
        XCTAssertEqual(params["id_token_hint"], "hint")
        let consent = try fields(attempt.authorizationURL(host: "host", hint: nil, consent: true))
        XCTAssertEqual(consent["prompt"], "consent")
        let request = "GET /auth/callback?state=\(attempt.state)&code=code HTTP/1.1\r\nHost: 127.0.0.1:54321"
        XCTAssertEqual(try attempt.parse(request)?.client, "original")
        XCTAssertThrowsError(try attempt.parse(request.replacingOccurrences(of: "&code=", with: "&client_id=changed&code=")))
    }

    func test_IDToken_RequiresValidSignatureIssuerAudienceAndNonce() throws {
        let signer = try TestSigner()
        let token = try signer.token()
        let keys = try signer.keys()
        func verify(_ candidate: String, refresh: Bool = false) throws -> CopilotOAuthIdentity {
            try CopilotOAuthIdentity.verify(candidate, keys: keys, client: "issued", nonce: "nonce", refresh: refresh)
        }
        XCTAssertEqual(try verify(token).subject, "subject")
        let badClaims: [[String: Any]] = [
            ["iss": "https://example.invalid"], ["aud": "other"], ["aud": ["issued", "other"]], ["azp": "other"],
            ["nonce": "different"], ["sub": ""], ["exp": 1], ["iat": Int(Date().timeIntervalSince1970) + 60],
            ["nbf": Int(Date().timeIntervalSince1970) + 60]
        ]
        for change in badClaims { XCTAssertThrowsError(try verify(signer.token(overrides: change))) }
        let noNonce = try signer.token(omitNonce: true)
        XCTAssertThrowsError(try verify(noNonce))
        XCTAssertEqual(try verify(noNonce, refresh: true).subject, "subject")
        XCTAssertThrowsError(try verify(signer.token(overrides: ["nonce": "changed"]), refresh: true))
        XCTAssertThrowsError(try verify(signer.token(header: ["alg": "none"])))
        XCTAssertThrowsError(try verify(signer.token(header: ["jku": "https://example.invalid"])))
        var parts = token.components(separatedBy: ".")
        parts[2] = CopilotOAuthIdentity.encode(Data(repeating: 0, count: 256))
        XCTAssertThrowsError(try verify(parts.joined(separator: ".")))
        XCTAssertThrowsError(try CopilotOAuthIdentity.verify(token, keys: signer.keys(duplicate: true),
                                                            client: "issued", nonce: "nonce", refresh: false))
    }

    func test_CancelledAttempt_NoSessionNoBrowserNoHTTP() async throws {
        let oauth = CopilotOAuth(store: CopilotOAuthFixture().store, transport: CopilotOAuthTransport { _ in
            XCTFail("Cancelled sign-in reached the network")
            throw CancellationError()
        }, authorize: { _, _ in
            XCTFail("Cancelled sign-in reached the browser")
            throw CancellationError()
        })
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await oauth.signIn()
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled sign-in succeeded")
        } catch is CancellationError {}
    }

    func test_SignIn_PreparesReturningRegistrationWithOneRead() async throws {
        let fixture = CopilotOAuthFixture()
        let registration = CopilotOAuthState.Registration(client: "returning")
        try fixture.store.save(CopilotOAuthState(registrations: [registration], active: registration.id))
        let oauth = CopilotOAuth(store: fixture.store, authorize: { _, previous in
            XCTAssertEqual(previous?.client, "returning")
            XCTAssertEqual(fixture.readCount, 1)
            throw CancellationError()
        })
        do {
            _ = try await oauth.signIn()
            XCTFail("Cancelled before the browser opened")
        } catch is CancellationError {}
    }

    func test_SignIn_MissingPlanPermission_RetainsIdentityAndBlocksAccess() async throws {
        let fixture = CopilotOAuthFixture()
        let signer = try TestSigner()
        let oauth = try fixture.oauth(signer: signer, grant: "issued", scopes: "openid profile email offline_access")
        let connected = try await oauth.signIn()
        XCTAssertTrue(connected.signedIn)
        XCTAssertFalse(connected.canUsePlan)
        XCTAssertEqual(fixture.state?.registrations.first?.subject, "subject")
        do {
            _ = try await oauth.accessToken(for: connected)
            XCTFail("Identity alone must never authorize requests")
        } catch { XCTAssertEqual(error as? CopilotOAuthError, .permission) }
    }

    func test_SignIn_DistinguishesWorkspaces_AndDoesNotReplaceDifferentSubject() async throws {
        let signer = try TestSigner()
        let fixture = CopilotOAuthFixture()
        let first = try fixture.oauth(signer: signer, grant: "issued")
        let account = try await first.signIn()
        let host = try XCTUnwrap(fixture.state?.host)
        XCTAssertTrue(host.hasPrefix("urn:uuid:"))
        let second = try fixture.oauth(signer: signer, grant: "another")
        let other = try await second.signIn(for: nil)
        XCTAssertNotEqual(account.id, other.id)
        XCTAssertNotEqual(account.label, other.label)
        XCTAssertEqual(fixture.state?.host, host)
        do {
            _ = try await first.accessToken(for: account)
            XCTFail("The other workspace is active")
        } catch { XCTAssertEqual(error as? CopilotOAuthError, .signInRequired) }
        try await first.select(account)
        let wrong = try fixture.oauth(signer: signer, grant: "issued", subject: "different")
        do {
            _ = try await wrong.signIn()
            XCTFail("A returning client must retain its subject")
        } catch { XCTAssertEqual(error as? CopilotOAuthError, .identity) }
        let retained = try await first.accounts().active
        XCTAssertEqual(retained, account)
        let access = try await first.accessToken(for: account)
        XCTAssertEqual(access, "initial")
        do {
            try await second.signOut(other)
            XCTFail("A stale sign-out must not affect the current account")
        } catch { XCTAssertEqual(error as? CopilotOAuthError, .accountChanged) }
        let saved = try await first.accounts().all
        XCTAssertEqual(saved, [account, other])
    }

    func test_SelectAlreadyActive_ChecksStoredSessionWithoutSavingAgain() async throws {
        let fixture = CopilotOAuthFixture()
        let oauth = try fixture.oauth(signer: TestSigner(), grant: "issued")
        let account = try await oauth.signIn()
        var stored = try XCTUnwrap(fixture.state)
        let reads = fixture.readCount
        let writes = fixture.saveCount
        let selected = try await oauth.select(account)
        XCTAssertEqual(selected.active, account)
        XCTAssertEqual(selected.all, [account])
        XCTAssertEqual(fixture.readCount - reads, 1)
        XCTAssertEqual(fixture.saveCount - writes, 0)
        XCTAssertEqual(fixture.state?.revision, stored.revision)

        // A second instance can replace a session without changing the account ID.
        stored.registrations[0].sessionID = UUID()
        try fixture.store.save(stored)
        let beforeStaleSelection = fixture.saveCount
        do {
            _ = try await oauth.select(account)
            XCTFail("An outdated selection must not reactivate the old session")
        } catch { XCTAssertEqual(error as? CopilotOAuthError, .accountChanged) }
        XCTAssertEqual(fixture.saveCount, beforeStaleSelection)
    }

    func test_Refresh_RotatesAndDefersUnverifiedSession_WithoutReusingOldGrant() async throws {
        let signer = try TestSigner()
        let fixture = CopilotOAuthFixture()
        let account = try await fixture.oauth(signer: signer, grant: "issued", duration: 10).signIn()
        let replacement = try signer.token(omitNonce: true)
        let body = try JSONSerialization.data(withJSONObject: [
            "access_token": "rotated", "id_token": replacement, "refresh_token": "new-refresh",
            "expires_in": 3600, "token_type": "Bearer"
        ])
        let failure = fixture.client { request in
            if request.url?.path == "/api/accounts/oauth/token" {
                let sent = try XCTUnwrap(String(data: request.httpBody ?? Data(), encoding: .utf8))
                XCTAssertTrue(sent.contains("grant_type=refresh_token"))
                XCTAssertTrue(sent.contains("refresh_token=first-refresh"))
                XCTAssertTrue(sent.contains("client_id=issued"))
                XCTAssertFalse(sent.contains("scope="))
                return (body, 200)
            }
            return (Data(), 503)
        }
        let beforeRotation = fixture.saveCount
        do {
            _ = try await failure.accessToken(for: account)
            XCTFail("A new identity is not yet verified")
        } catch { XCTAssertEqual(error as? CopilotOAuthError, .network) }
        XCTAssertEqual(fixture.saveCount - beforeRotation, 1)
        XCTAssertEqual(fixture.state?.registrations.first?.pending?.refresh, "new-refresh")
        let stillOffline = fixture.client { request in
            XCTAssertNotEqual(request.url?.path, "/api/accounts/oauth/token")
            return (Data(), 503)
        }
        let beforeRetry = fixture.saveCount
        do {
            _ = try await stillOffline.accessToken(for: account)
            XCTFail("Pending credentials still require verification")
        } catch { XCTAssertEqual(error as? CopilotOAuthError, .network) }
        XCTAssertEqual(fixture.saveCount - beforeRetry, 0)
        let recovery = fixture.client { request in
            XCTAssertNotEqual(request.url?.path, "/api/accounts/oauth/token")
            return try signer.response(request)
        }
        let beforeRecovery = fixture.saveCount
        let access = try await recovery.accessToken(for: account)
        XCTAssertEqual(fixture.saveCount - beforeRecovery, 1)
        XCTAssertEqual(access, "rotated")
        XCTAssertNil(fixture.state?.registrations.first?.pending)
        XCTAssertEqual(fixture.state?.registrations.first?.session?.refresh, "new-refresh")
    }

    func test_Refresh_TemporaryFailurePreservesCredentials_InvalidGrantClearsOnlySession() async throws {
        let fixture = CopilotOAuthFixture()
        let account = try await fixture.oauth(signer: TestSigner(), grant: "issued", duration: 10).signIn()
        for status in [503, 400] {
            let client = fixture.client { _ in (Data(#"{"error":"invalid_grant"}"#.utf8), status) }
            do {
                _ = try await client.accessToken(for: account)
                XCTFail("No access on failed refresh")
            } catch {
                XCTAssertEqual(error as? CopilotOAuthError, status == 400 ? .signInRequired : .network)
            }
            XCTAssertEqual(fixture.state?.registrations.first?.session != nil, status == 503)
        }
        XCTAssertEqual(fixture.state?.registrations.first?.client, "issued")
        XCTAssertEqual(fixture.state?.registrations.first?.subject, "subject")
    }

    func test_SignInAndOut_ReturnStoredAccountsWithoutAnotherRead() async throws {
        let fixture = CopilotOAuthFixture()
        let signer = try TestSigner()
        let first = try fixture.oauth(signer: signer, grant: "first")
        let login = try await first.signInAccounts()
        XCTAssertEqual(fixture.readCount, 2) // Prepare, then revalidate after the browser grant.
        let primary = try XCTUnwrap(login.active)
        XCTAssertEqual(login.all, [primary])

        let second = try fixture.oauth(signer: signer, grant: "second")
        let added = try await second.signInAccounts(for: nil)
        XCTAssertEqual(fixture.readCount, 4)
        let other = try XCTUnwrap(added.active)
        XCTAssertEqual(added.all, [primary, other])

        let revoker = fixture.client { request in
            if request.url?.path == "/api/accounts/oauth/revoke" { return (Data(), 200) }
            return try signer.response(request)
        }
        let signedOut = try await revoker.signOut(other)
        XCTAssertEqual(fixture.readCount, 5)
        XCTAssertNil(signedOut.active)
        XCTAssertEqual(signedOut.all.map(\.id), [primary.id, other.id])
        XCTAssertEqual(signedOut.all.map(\.signedIn), [true, false])
        let saves = fixture.saveCount
        let inactive = try await revoker.signOut()
        XCTAssertEqual(fixture.readCount, 6)
        XCTAssertEqual(fixture.saveCount, saves)
        XCTAssertNil(inactive.active)
        XCTAssertEqual(inactive.all, signedOut.all)
    }

    func test_SignOut_UsesPinnedRevocationEndpoint_ClearsLocalTokensAndKeepsRegistration() async throws {
        let fixture = CopilotOAuthFixture()
        let signer = try TestSigner()
        let initial = try fixture.oauth(signer: signer, grant: "issued")
        let account = try await initial.signIn()
        let revoker = fixture.client { request in
            if request.url?.path == "/api/accounts/oauth/revoke" {
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(try XCTUnwrap(String(data: request.httpBody ?? Data(), encoding: .utf8)),
                               "client_id=issued&token=first-refresh&token_type_hint=refresh_token")
                return (Data(), 200)
            }
            return try signer.response(request)
        }
        try await revoker.signOut(account)
        XCTAssertNil(fixture.state?.activeAccount)
        XCTAssertNil(fixture.state?.registrations.first?.session)
        let restored = try await initial.signIn()
        XCTAssertEqual(restored.id, account.id)
        XCTAssertNotEqual(restored, account)
        let untrusted = fixture.client { request in
            XCTAssertEqual(request.url?.path, "/.well-known/openid-configuration")
            let data = try JSONSerialization.data(withJSONObject: [
                "issuer": CopilotOAuthTransport.issuer, "revocation_endpoint": "https://example.invalid/revoke"
            ])
            return (data, 200)
        }
        do {
            try await untrusted.signOut(restored)
            XCTFail("Unconfirmed revocation must be reported")
        } catch { XCTAssertEqual(error as? CopilotOAuthError, .unconfirmedRevocation) }
        XCTAssertNil(fixture.state?.registrations.first?.session)
    }
}

final class CopilotOAuthFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?
    private var reads = 0
    private var saves = 0
    private var denied = false

    var readCount: Int { lock.withLock { reads } }
    var saveCount: Int { lock.withLock { saves } }
    func denyReads() { lock.withLock { denied = true } }

    // Fixture inspection (including the mock browser) is not a Keychain call.
    var state: CopilotOAuthState? { try? lock.withLock { try decodedState() } }

    private func decodedState() throws -> CopilotOAuthState? {
        try bytes.map { try JSONDecoder().decode(CopilotOAuthState.self, from: $0) }
    }

    var store: CopilotOAuthStore {
        CopilotOAuthStore(read: {
            try self.lock.withLock {
                self.reads += 1
                if self.denied { throw CopilotOAuthError.storage }
                return try self.decodedState()
            }
        }, save: { state in
            try self.lock.withLock {
                self.bytes = try JSONEncoder().encode(state)
                self.saves += 1
            }
        }, acquire: { {} })
    }

    func client(send: @escaping CopilotOAuthTransport.Sender) -> CopilotOAuth {
        CopilotOAuth(store: store, transport: CopilotOAuthTransport(send: send), authorize: { _, _ in
            XCTFail("Unexpected sign-in")
            throw CancellationError()
        })
    }

    fileprivate func oauth(signer: TestSigner, grant: String, subject: String = "subject",
                           scopes: String = "offline_access resource.invoke chatgpt.tokens.use.direct",
                           duration: Int = 3600) throws -> CopilotOAuth {
        let identity = try signer.token(overrides: ["sub": subject, "aud": grant])
        let data = try JSONSerialization.data(withJSONObject: [
            "access_token": "initial", "refresh_token": "first-refresh", "id_token": identity,
            "token_type": "Bearer", "expires_in": duration, "scope": scopes
        ])
        let transport = CopilotOAuthTransport { request in
            if request.url?.path == "/api/accounts/oauth/token" {
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertNil(request.url?.query)
                let body = try XCTUnwrap(String(data: request.httpBody ?? Data(), encoding: .utf8))
                XCTAssertTrue(body.contains("code=a%2Bb%3D"))
                XCTAssertTrue(body.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A54321%2Fauth%2Fcallback"))
                XCTAssertTrue(body.contains("code_verifier=verifier"))
                XCTAssertTrue(body.contains("client_id=" + grant))
                XCTAssertFalse(body.contains("client_secret"))
                return (data, 200)
            }
            return try signer.response(request)
        }
        return CopilotOAuth(store: store, transport: transport, authorize: { host, previous in
            XCTAssertEqual(host, self.state?.host)
            if let previous { XCTAssertEqual(grant, previous.client) }
            return CopilotOAuthGrant(client: grant, code: "a+b=", redirectURI: "http://127.0.0.1:54321/auth/callback",
                                     verifier: "verifier", nonce: "nonce")
        })
    }
}

/// Generate a temporary in-memory test key. The public DER layout for a 2048-bit RSA
/// key with exponent 65537 is checked before exporting the corresponding JWK.
private struct TestSigner: @unchecked Sendable {
    let signingKey: SecKey
    let modulus: Data

    init() throws {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecAttrIsPermanent as String: false
        ]
        signingKey = try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(signingKey))
        let bytes = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        XCTAssertEqual(bytes.prefix(9), Data([0x30, 0x82, 1, 0x0A, 2, 0x82, 1, 1, 0]))
        XCTAssertEqual(bytes.suffix(5), Data([2, 3, 1, 0, 1]))
        modulus = Data(bytes.dropFirst(9).dropLast(5))
    }

    func keys(duplicate: Bool = false) throws -> Data {
        let key = ["alg": "RS256", "kty": "RSA", "kid": "signing", "n": CopilotOAuthIdentity.encode(modulus), "e": "AQAB"]
        return try JSONSerialization.data(withJSONObject: ["keys": duplicate ? [key, key] : [key]])
    }

    func token(overrides: [String: Any] = [:], header: [String: Any] = [:], omitNonce: Bool = false) throws -> String {
        let now = Int(Date().timeIntervalSince1970)
        var claims: [String: Any] = ["iss": CopilotOAuthTransport.issuer, "aud": "issued", "sub": "subject",
                                     "iat": now, "exp": now + 3600, "nonce": "nonce"]
        if omitNonce { claims.removeValue(forKey: "nonce") }
        claims.merge(overrides) { _, value in value }
        var jose: [String: Any] = ["alg": "RS256", "kid": "signing"]
        jose.merge(header) { _, value in value }
        let parts = try [jose, claims].map { CopilotOAuthIdentity.encode(try JSONSerialization.data(withJSONObject: $0)) }
        let input = parts.joined(separator: ".")
        let signature = try XCTUnwrap(SecKeyCreateSignature(signingKey, .rsaSignatureMessagePKCS1v15SHA256,
                                                           Data(input.utf8) as CFData, nil))
        return input + "." + CopilotOAuthIdentity.encode(signature as Data)
    }

    func response(_ request: URLRequest) throws -> (Data, Int) {
        XCTAssertEqual(request.url?.host, "auth.openai.com")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        if request.url?.path == "/.well-known/jwks.json" { return (try keys(), 200) }
        XCTAssertEqual(request.url?.path, "/.well-known/openid-configuration")
        let base = CopilotOAuthTransport.issuer
        return (try JSONSerialization.data(withJSONObject: [
            "issuer": base, "jwks_uri": base + "/.well-known/jwks.json", "revocation_endpoint": base + "/api/accounts/oauth/revoke"
        ]), 200)
    }
}
