import CryptoKit
import Foundation
import Security

/// Verify a Sign in with ChatGPT ID token using the issuer's published RSA keys.
/// The access token stays opaque. No part of it is used for identity or permission checks.
struct CopilotOAuthIdentity: Equatable, Sendable {
    let subject: String
    let email: String?

    private static let invalid = CopilotOAuthError.identity

    static func encode(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decode(_ value: String) throws -> Data {
        let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard !value.isEmpty, let data = Data(base64Encoded: base64 + padding),
              encode(data) == value else { throw invalid }
        return data
    }

    static func equal(_ lhs: String, _ rhs: String) -> Bool {
        SHA256.hash(data: Data(lhs.utf8)) == SHA256.hash(data: Data(rhs.utf8))
    }

    static func verify(_ token: String, keys: Data, client: String, nonce: String,
                       refresh: Bool, now: Date = Date()) throws -> Self {
        guard token.utf8.count <= 65_536, !client.isEmpty, client != CopilotOAuthBrowser.newClient,
              !nonce.isEmpty else { throw invalid }
        let parts = token.components(separatedBy: ".")
        guard parts.count == 3 else { throw invalid }
        let headerData = try decode(parts[0])
        let forbidden = ["crit", "b64", "jku", "jwk", "x5u", "x5c"]
        guard let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              header["alg"] as? String == "RS256",
              header["typ"] == nil || (header["typ"] as? String)?.uppercased() == "JWT",
              let identifier = header["kid"] as? String, (1...256).contains(identifier.utf8.count),
              forbidden.allSatisfy({ header[$0] == nil }) else { throw invalid }
        let key = try publicKey(identifier, in: keys)
        let signature = try decode(parts[2])
        let message = Data((parts[0] + "." + parts[1]).utf8)
        guard SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature as CFData, nil) else {
            throw invalid
        }
        let payload = try decode(parts[1])
        return try claims(payload, client: client, nonce: nonce, refresh: refresh, now: now)
    }

    private struct Claims: Decodable {
        let iss: String
        let sub: String
        let iat: Int64
        let exp: Int64
        let nbf: Int64?
        let email: String?
    }

    private static func claims(_ data: Data, client: String, nonce: String, refresh: Bool, now: Date) throws -> Self {
        guard let claims = try? JSONDecoder().decode(Claims.self, from: data),
              let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              claims.iss == CopilotOAuthTransport.issuer,
              all["aud"] as? String == client || all["aud"] as? [String] == [client],
              all["azp"] == nil || all["azp"] as? String == client else { throw invalid }
        let seconds = Int64(now.timeIntervalSince1970)
        guard claims.iat > 0, claims.iat <= seconds + 5, claims.exp > seconds, claims.exp > claims.iat,
              (claims.nbf ?? 0) <= seconds + 5, (1...255).contains(claims.sub.utf8.count),
              claims.sub.utf8.allSatisfy({ (33...126).contains($0) }) else { throw invalid }
        // A refresh may omit the nonce. If present, it must identify the original transaction.
        if !refresh || all["nonce"] != nil {
            guard let supplied = all["nonce"] as? String, equal(nonce, supplied) else { throw invalid }
        }
        if let email = claims.email {
            guard email.utf8.count <= 320, email.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
        }
        return Self(subject: claims.sub, email: claims.email)
    }

    private static func publicKey(_ identifier: String, in data: Data) throws -> SecKey {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let keys = root["keys"] as? [[String: Any]] else { throw invalid }
        let matches = keys.filter { $0["kid"] as? String == identifier }
        guard matches.count == 1, let info = matches.first, info["kty"] as? String == "RSA",
              info["alg"] == nil || info["alg"] as? String == "RS256",
              info["use"] == nil || info["use"] as? String == "sig",
              info["key_ops"] == nil || (info["key_ops"] as? [String])?.contains("verify") == true,
              let modulusText = info["n"] as? String, let exponentText = info["e"] as? String else { throw invalid }
        let modulus = try decode(modulusText)
        let exponent = try decode(exponentText)
        guard (256...1024).contains(modulus.count), modulus[0] != 0, modulus.count > 256 || modulus[0] >= 128,
              (1...8).contains(exponent.count), exponent[0] != 0, exponent != Data([1]),
              exponent[exponent.count - 1] & 1 == 1 else { throw invalid }
        let der = element(0x30, integer(modulus) + integer(exponent))
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic
        ]
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil),
              SecKeyGetBlockSize(key) >= 256 else { throw invalid }
        return key
    }

    // Security imports a PKCS #1 RSAPublicKey (sequence of two positive DER integers).
    private static func integer(_ value: Data) -> Data {
        element(0x02, value[0] >= 128 ? Data([0]) + value : value)
    }

    private static func element(_ tag: UInt8, _ content: Data) -> Data {
        let size = content.count
        let length: [UInt8]
        switch size {
        case 0..<128: length = [UInt8(size)]
        case 128...255: length = [0x81, UInt8(size)]
        default: length = [0x82, UInt8(size >> 8), UInt8(size & 0xFF)]
        }
        return Data([tag] + length) + content
    }
}
