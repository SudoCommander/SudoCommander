import AppKit
import CryptoKit
import Darwin
import Security

struct CopilotOAuthGrant: Sendable {
    let client: String
    let code: String
    let redirectURI: String
    let verifier: String
    let nonce: String
}

struct CopilotOAuthBrowser {
    static let newClient = "dynamic_agent_client"
    private static let callback = "/auth/callback"
    private let authority: String
    private let savedClient: String?
    let state: String
    let nonce: String
    let verifier: String
    var redirectURI: String { "http://" + authority + Self.callback }

    init(port: UInt16, savedClient: String?) throws {
        if let savedClient, !Self.validClient(savedClient) { throw CopilotOAuthError.invalidClient }
        self.savedClient = savedClient
        authority = "127.0.0.1:\(port)"
        state = try Self.randomValue()
        nonce = try Self.randomValue()
        verifier = try Self.randomValue()
    }

    private static func randomValue() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CopilotOAuthError.browser
        }
        return CopilotOAuthIdentity.encode(Data(bytes))
    }

    private static func validClient(_ client: String) -> Bool {
        client != newClient && !client.isEmpty && client.utf8.count <= 512
            && client.utf8.allSatisfy { (33...126).contains($0) }
    }

    func authorizationURL(host: String, hint: String?, consent: Bool) throws -> URL {
        var fields = [
            "client_id": savedClient ?? Self.newClient,
            "ext_agent_host_id": host,
            "response_type": "code",
            "redirect_uri": redirectURI,
            "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
            "resource": CopilotOAuthTransport.resource,
            "state": state,
            "nonce": nonce,
            "code_challenge_method": "S256",
            "code_challenge": CopilotOAuthIdentity.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
        ]
        if savedClient == nil {
            fields["agent_name_hint"] = "SudoCommander"
        } else {
            fields["id_token_hint"] = hint
            if consent { fields["prompt"] = "consent" }
        }
        let query = try CopilotOAuthTransport.form(fields)
        guard let url = URL(string: CopilotOAuthTransport.issuer + "/api/accounts/authorize?" + query) else {
            throw CopilotOAuthError.browser
        }
        return url
    }

    static func authorize(host: String, previous: CopilotOAuthState.Registration?) async throws -> CopilotOAuthGrant {
        try Task.checkCancellation()
        let listener = try CopilotLoopback()
        defer { close(listener.socket) }
        let attempt = try Self(port: listener.port, savedClient: previous?.client)
        let url = try attempt.authorizationURL(host: host, hint: previous?.session?.identity,
                                               consent: previous?.session?.permitted == false)
        let opened = try await MainActor.run {
            try Task.checkCancellation()
            return NSWorkspace.shared.open(url)
        }
        guard opened else { throw CopilotOAuthError.browser }
        let deadline = ContinuousClock.now.advanced(by: .seconds(300))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard let connection = try listener.next() else {
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            defer { close(connection) }
            let until = min(deadline, ContinuousClock.now.advanced(by: .seconds(4)))
            guard let request = try await CopilotLoopback.header(from: connection, until: until) else { continue }
            var grant: CopilotOAuthGrant?
            defer { CopilotLoopback.reply(to: connection, accepted: grant != nil) }
            grant = try attempt.parse(request)
            try Task.checkCancellation()
            if let grant { return grant }
        }
        throw CopilotOAuthError.timeout
    }

    /// Ignore unrelated traffic (including favicon probes). Only a callback with
    /// the pending state can either consume a code or report a refused login.
    func parse(_ header: String) throws -> CopilotOAuthGrant? {
        let lines = header.components(separatedBy: "\r\n")
        let request = lines[0].components(separatedBy: " ")
        let prefix = Self.callback + "?"
        guard request.count == 3, request[0] == "GET", request[2] == "HTTP/1.1", request[1].hasPrefix(prefix),
              request[1].utf8.allSatisfy({ (33...126).contains($0) && $0 != 35 }),
              validHeaders(lines.dropFirst()) else { return nil }

        var fields: [String: String] = [:]
        let query = request[1].dropFirst(prefix.count).replacingOccurrences(of: "+", with: " ")
        for pair in query.components(separatedBy: "&") {
            guard let separator = pair.firstIndex(of: "="),
                  let key = pair[..<separator].removingPercentEncoding,
                  let value = pair[pair.index(after: separator)...].removingPercentEncoding,
                  !key.isEmpty, fields[key.lowercased()] == nil,
                  key.rangeOfCharacter(from: .controlCharacters) == nil,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            fields[key.lowercased()] = value
        }
        guard let returned = fields["state"], CopilotOAuthIdentity.equal(returned, state) else { return nil }
        if fields["error"] != nil { throw CopilotOAuthError.declined }
        guard let code = fields["code"], !code.isEmpty, code.utf8.allSatisfy({ (33...126).contains($0) }),
              let client = fields["client_id"] ?? savedClient, Self.validClient(client),
              savedClient == nil || client == savedClient else { throw CopilotOAuthError.callback }
        return CopilotOAuthGrant(client: client, code: code, redirectURI: redirectURI, verifier: verifier, nonce: nonce)
    }

    private func validHeaders(_ headers: ArraySlice<String>) -> Bool {
        var hostSeen = false
        for line in headers {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line[..<colon].utf8.allSatisfy({ (33...126).contains($0) }),
                  line.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { return false }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "host":
                guard !hostSeen, value == authority else { return false }
                hostSeen = true
            case "transfer-encoding": return false
            case "content-length": if value != "0" { return false }
            default: break
            }
        }
        return hostSeen
    }
}

/// A nonblocking IPv4 socket with a system-assigned port, bound exclusively to
/// 127.0.0.1 for one authorization. All waits are bounded and cancellable.
struct CopilotLoopback: Sendable {
    let socket: Int32
    let port: UInt16

    init() throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { throw CopilotOAuthError.browser }
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        var length = socklen_t(local.sin_len)
        let bound = withUnsafeMutablePointer(to: &local) { address in
            address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound, Self.configure(descriptor), listen(descriptor, 4) == 0 else {
            close(descriptor)
            throw CopilotOAuthError.browser
        }
        socket = descriptor
        port = UInt16(bigEndian: local.sin_port)
    }

    private static func configure(_ descriptor: Int32) -> Bool {
        var enabled: Int32 = 1
        return fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0
            && fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
            && setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    func next() throws -> Int32? {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let descriptor = withUnsafeMutablePointer(to: &address) { peer in
            peer.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(socket, $0, &length) }
        }
        if descriptor < 0 {
            if errno == EAGAIN || errno == EINTR || errno == ECONNABORTED { return nil }
            throw CopilotOAuthError.browser
        }
        guard address.sin_addr.s_addr == UInt32(INADDR_LOOPBACK).bigEndian, Self.configure(descriptor) else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    static func header(from descriptor: Int32, until deadline: ContinuousClock.Instant) async throws -> String? {
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let end = Data("\r\n\r\n".utf8)
        while ContinuousClock.now < deadline, bytes.count < 16_384 {
            try Task.checkCancellation()
            let count = recv(descriptor, &buffer, buffer.count, 0)
            if count < 0 && (errno == EAGAIN || errno == EINTR) {
                try await Task.sleep(for: .milliseconds(20))
                continue
            }
            guard count > 0, bytes.count + count <= 16_384 else { return nil }
            bytes.append(contentsOf: buffer.prefix(count))
            if let range = bytes.range(of: end) {
                guard range.upperBound == bytes.endIndex else { return nil }
                return String(data: bytes[..<range.lowerBound], encoding: .ascii)
            }
        }
        return nil
    }

    static func reply(to descriptor: Int32, accepted: Bool) {
        let status = accepted ? "200 OK" : "400 Bad Request"
        let text = accepted
            ? String(localized: "SudoCommander is checking your sign-in. Close this tab and return to Copilot.")
            : String(localized: "Sign-in was not completed. Return to Copilot in SudoCommander.")
        let headers = [
            "HTTP/1.1 " + status, "Connection: close", "Content-Type: text/plain; charset=utf-8",
            "Cache-Control: no-store", "Referrer-Policy: no-referrer", "X-Content-Type-Options: nosniff",
            "Content-Security-Policy: default-src 'none'; frame-ancestors 'none'", "Content-Length: \(text.utf8.count)"
        ]
        let data = Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + text).utf8)
        // The tab may have closed. The code remains valid even when the reply fails.
        _ = data.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, 0) }
    }
}
