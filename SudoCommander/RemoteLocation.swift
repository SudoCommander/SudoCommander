import Foundation

/// The complete connection identity of a remote host: hostname, optional user and optional port.
///
/// An omitted port stays omitted on purpose: the user's SSH alias may configure a port other than 22.
struct RemoteEndpoint: Equatable, Sendable, CustomStringConvertible {
    /// The host name, IP address or SSH alias; an IPv6 address is stored without brackets.
    let hostname: String
    let user: String?
    let port: Int?

    /// The `ssh` destination, `[user@]hostname`.
    var sshTarget: String { (user.map { $0 + "@" } ?? "") + hostname }
    /// The `scp` host prefix, `[user@]hostname`, with IPv6 hostnames wrapped in brackets.
    var scpTarget: String {
        (user.map { $0 + "@" } ?? "") + (hostname.contains(":") ? "[\(hostname)]" : hostname)
    }
    var description: String { scpTarget + (port.map { ":\($0)" } ?? "") }
    /// The `-o Port=` option, empty without a port.
    ///
    /// ssh and scp both accept it, unlike their `-p`/`-P` flags.
    var portOptions: [String] { port.map { ["-o", "Port=\($0)"] } ?? [] }
    /// The `ssh` port option and shell-quoted target as one string, for embedding in a shell command line.
    var quotedSSHArguments: String {
        (port.map { "-p \($0) " } ?? "") + RemoteLocation.shellQuote(sshTarget)
    }

    /// Whether hostname, user and port are safe to pass to `ssh`/`scp`.
    ///
    /// Rejects empty values, a leading `-` (would be parsed as an option), whitespace, control
    /// characters and URL delimiters, a `:` in the user, and ports outside 1–65535.
    var isValid: Bool {
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "/@?#[]"))
        guard !hostname.isEmpty, !hostname.hasPrefix("-"),
              hostname.rangeOfCharacter(from: forbidden) == nil,
              port.map({ (1...65535).contains($0) }) ?? true else { return false }
        if let user {
            guard !user.isEmpty, !user.hasPrefix("-"),
                  user.rangeOfCharacter(from: forbidden.union(CharacterSet(charactersIn: ":"))) == nil else { return false }
        }
        return true
    }
}

/// Builds, parses and inspects the `sftp://` URLs that represent remote locations.
///
/// A remote location is an `sftp://[user@]host[:port]/path` URL; a local one stays a `file://` URL.
/// The URL-based navigation (`appendingPathComponent`, `deletingLastPathComponent`,
/// `lastPathComponent`, `path`) therefore works for both.
enum RemoteLocation {
    /// The URL scheme of remote locations.
    static let scheme = "sftp"

    /// Builds an sftp URL from host (alias or `user@host`) and remote path.
    ///
    /// An empty path stays empty (marker for "resolve home"); a relative path gets a leading `/`.
    ///
    /// - Parameters:
    ///   - host: An SSH alias or `user@host`; brackets around an IPv6 address are removed.
    ///   - path: The remote path, or an empty string for the home directory.
    /// - Returns: The URL, or `nil` if the resulting endpoint is invalid.
    static func url(host: String, path: String) -> URL? {
        let parts = host.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let hostname = String(parts.last ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let user = parts.count == 2 ? String(parts[0]) : nil
        return url(host: RemoteEndpoint(hostname: hostname, user: user, port: nil), path: path)
    }

    /// Builds an sftp URL from an endpoint and a remote path.
    ///
    /// - Parameters:
    ///   - host: The endpoint, including an optional user and port.
    ///   - path: The remote path, or an empty string for the home directory.
    /// - Returns: The URL, or `nil` if the endpoint is invalid.
    static func url(host: RemoteEndpoint, path: String) -> URL? {
        guard host.isValid else { return nil }
        var comps = URLComponents()
        comps.scheme = scheme
        comps.user = host.user
        comps.host = host.hostname.contains(":") ? "[\(host.hostname)]" : host.hostname
        comps.port = host.port
        if path.isEmpty {
            comps.path = ""
        } else {
            comps.path = path.hasPrefix("/") ? path : "/" + path
        }
        return comps.url
    }

    /// Returns whether the URL is a remote (`sftp`) location.
    static func isRemote(_ url: URL) -> Bool { url.scheme == scheme }

    /// Extracts the connection endpoint from a remote URL.
    ///
    /// - Returns: The endpoint, or `nil` if the URL is not remote, has no host, carries a password,
    ///   query or fragment, or yields an invalid endpoint.
    static func endpoint(for url: URL) -> RemoteEndpoint? {
        guard isRemote(url), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.password == nil, parts.query == nil, parts.fragment == nil,
              let hostname = parts.host else { return nil }
        let endpoint = RemoteEndpoint(hostname: hostname.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
                                      user: parts.user, port: parts.port)
        return endpoint.isValid ? endpoint : nil
    }

    /// Start of a URL or UNC authority. A delimiter in a path is never an address prefix.
    private static func authorityStart(in address: String) -> String.Index? {
        if address.hasPrefix("//") { return address.index(address.startIndex, offsetBy: 2) }
        guard let colon = address.firstIndex(of: ":"), address[colon...].hasPrefix("://") else { return nil }
        let scheme = address[..<colon]
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+.-")
        guard let first = scheme.first, first.isASCII && first.isLetter,
              scheme.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return address.index(colon, offsetBy: 3)
    }

    /// Removes a password typed into a server address (`user:password@host`).
    ///
    /// The app never uses such a password: ssh runs in batch mode, and macOS
    /// asks for the SMB sign-in itself. The connect dialog strips the address
    /// before it is parsed, shown or remembered.
    ///
    /// The user part ends at the last `@` before the first `/`, as in a URL:
    /// an `@` in the path stays where it is, and so does a port. Within the
    /// user part everything from the first `:` on is the password, so a
    /// password that contains `@` leaves nothing behind.
    ///
    /// A password that contains `/` is not valid in a URL, but it is typed
    /// anyway. It is recognized when the part before the first `/` has no `@`
    /// and its colon is not followed by a port number; then everything up to
    /// the last `@` of the address goes. Two readings stay ambiguous and follow
    /// the URL rule here: a numeric port before the slash, and the shorthand
    /// `host:/…` or `host:~/…`. Use `connectionInput(_:)` at an input boundary:
    /// it rejects ambiguous paths before this redaction could assign a different host.
    ///
    /// - Parameter address: The address as typed, with or without a scheme.
    /// - Returns: The address without the password; unchanged if it has none.
    static func strippingPassword(from address: String) -> String {
        let marked = authorityStart(in: address)
        let hasAuthorityMarker = marked != nil
        let start = marked ?? address.startIndex
        let rest = address[start...]
        // The part a URL calls the authority: up to the first "/".
        let authority = rest.prefix { $0 != "/" }
        guard let colon = authority.firstIndex(of: ":") else { return address }
        let afterColon = authority[authority.index(after: colon)...]
        if !hasAuthorityMarker, afterColon.isEmpty || afterColon == "~" {
            return address   // host:/path or host:~/path
        }
        if let firstAt = authority.firstIndex(of: "@"), let lastAt = authority.lastIndex(of: "@") {
            // user[:password]@host[:port] — the colon of a port lies behind the "@".
            guard colon < firstAt else { return address }
            return String(address[..<colon]) + String(address[lastAt...])
        }
        // No "@" before the first "/": a host, with or without a port, or the
        // start of a password that contains "/". An empty `afterColon` is NOT a
        // port (e.g. `smb://alice:/secret@nas/share`): `allSatisfy` is vacuously
        // true on empty slices.
        let isHostWithPort = authority.hasPrefix("[") || (!afterColon.isEmpty && afterColon.allSatisfy(\.isNumber))
        guard !isHostWithPort, let lastAt = rest.lastIndex(of: "@") else { return address }
        return String(address[..<colon]) + String(address[lastAt...])
    }

    /// A path containing `@` after a user-less `host:` can also be a mistyped
    /// password with a slash. Require unambiguous input instead of storing,
    /// displaying or connecting with either interpretation. An explicit user,
    /// a bracketed IPv6 host or a scheme with no port removes the ambiguity.
    static func connectionInput(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let start = authorityStart(in: text) ?? text.startIndex
        let rest = text[start...]
        let authority = rest.prefix { $0 != "/" }
        if authority.contains(":"), !authority.contains("@"), !authority.hasPrefix("["),
           rest.dropFirst(authority.count).contains("@") { return nil }
        // On raw input, not after redaction: interpreting a relative folder or
        // "~user" as a password could turn the last @ in the path into the host.
        return strippingPassword(from: text)
    }

    /// The editor accepts a user-less host with a port even when the path contains
    /// an at-sign: quote only that path character, not the user/host separator or existing escapes.
    static func editableAddress(for url: URL) -> String {
        guard endpoint(for: url) != nil, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        parts.percentEncodedPath = parts.percentEncodedPath.replacingOccurrences(of: "@", with: "%40")
        return parts.string ?? ""
    }

    /// Returns whether two remote URLs denote the same directory on the same endpoint.
    ///
    /// - Returns: `true` only if both URLs have the same port and byte-identical SSH target and path.
    /// A server can keep canonically equivalent Unicode names as separate entries.
    static func sameDirectory(_ first: URL, _ second: URL) -> Bool {
        guard let firstEndpoint = endpoint(for: first), let secondEndpoint = endpoint(for: second) else { return false }
        return firstEndpoint.port == secondEndpoint.port
            && firstEndpoint.sshTarget.utf8.elementsEqual(secondEndpoint.sshTarget.utf8)
            && first.path.utf8.elementsEqual(second.path.utf8)
    }

    /// Returns the URL's remote path, e.g. "/home/user/data"; an empty path stands for the home directory.
    static func remotePath(for url: URL) -> String { url.path }

    /// Returns the human-readable label "host:/path" for path bar/status line.
    ///
    /// An empty path is shown as `~`; a URL without a valid endpoint falls back to its absolute string.
    static func displayLabel(for url: URL) -> String {
        guard let target = endpoint(for: url) else { return url.absoluteString }
        let p = url.path.isEmpty ? "~" : url.path
        return "\(target):\(p)"
    }

    /// Escapes glob metacharacters for an scp download source path.
    ///
    /// scp's SFTP mode glob-expands the remote source on the client.
    /// A name like "log[1].txt" can then silently fetch a different matching file ("log1.txt"),
    /// and "*" fetches the whole folder.
    /// glob(3) honors backslash escapes, so the backslash itself is escaped first.
    /// Upload targets must stay unescaped: scp takes them literally, and escaping would create files named "\[x\]".
    static func scpGlobEscape(_ raw: String) -> String {
        var out = raw.replacingOccurrences(of: "\\", with: "\\\\")
        for ch in ["*", "?", "["] {
            out = out.replacingOccurrences(of: ch, with: "\\" + ch)
        }
        return out
    }

    /// Single-quotes a string for the remote shell.
    ///
    /// ssh runs the command via the remote shell; quoting guards paths against word splitting and injection.
    /// Embedded `'` characters are escaped as `'\''`.
    static func shellQuote(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Resolves the `/~` home marker in a remote path against the actual home directory.
    ///
    /// `url(host:path:)` stores `~/x` as `/~/x`, because a URL with a host needs an absolute path.
    /// The marker is resolved against the home directory that the remote `pwd` command returned.
    ///
    /// - Parameters:
    ///   - path: The path from the URL; paths without the marker are returned unchanged.
    ///   - remoteHome: The absolute home directory reported by the server.
    /// - Returns: The absolute path with the marker replaced.
    static func expandingTildePath(_ path: String, remoteHome: String) -> String {
        guard path == "/~" || path.hasPrefix("/~/") else { return path }
        let suffix = String(path.dropFirst(2))
        let slashSet = CharacterSet(charactersIn: "/")
        let home = remoteHome == "/" ? "" : remoteHome.trimmingCharacters(in: slashSet)
        let relative = suffix.trimmingCharacters(in: slashSet)
        return "/" + [home, relative].filter { !$0.isEmpty }.joined(separator: "/")
    }

    /// Detects a remote address typed by the user and returns the corresponding sftp URL.
    ///
    /// Accepts `host:path`, `user@host:path` and explicit `sftp://` URLs.
    /// The check is purely syntactic; SSH config aliases are not looked up.
    /// An unknown host fails later, on connect, with a clear error message.
    ///
    /// - Parameter raw: The text typed by the user; surrounding whitespace is ignored.
    /// - Returns: The sftp URL, or `nil` if the input doesn't look like a remote address
    ///   (then handle it locally).
    static func parseUserInput(_ raw: String) -> URL? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        // Local paths start with / or ~ — never remote.
        if s.hasPrefix("/") || s.hasPrefix("~") { return nil }
        // Accept an explicit sftp:// URL directly (case-insensitive scheme).
        let schemePrefix = "\(scheme)://"
        if s.lowercased().hasPrefix(schemePrefix) {
            let normalized = schemePrefix + s.dropFirst(schemePrefix.count)
            guard let url = URL(string: normalized), endpoint(for: url) != nil else { return nil }
            return url
        }
        // Pattern: [user@]host:path  — host = alnum . _ -
        guard let colon = s.firstIndex(of: ":") else { return nil }
        let hostPart = String(s[..<colon])
        let pathPart = String(s[s.index(after: colon)...])
        guard !pathPart.hasPrefix("//") else { return nil }
        guard !hostPart.isEmpty else { return nil }
        // Check the host (without optional user@) for allowed characters.
        let bare = hostPart.split(separator: "@").last.map(String.init) ?? hostPart
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !bare.isEmpty, bare.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        // A leading "-" would be read as an ssh/scp option (injection).
        guard !bare.hasPrefix("-"), !hostPart.hasPrefix("-") else { return nil }
        // Single letter before ":" → Windows drive (C:\…), not remote.
        guard bare.count >= 2 else { return nil }
        // The remote path must be empty (= home), absolute, or start with `~`.
        // This keeps local names with a colon (`folder:note`) and `C:\Users`
        // (path part "\Users") from being taken for remote addresses.
        // `url(host:path:)` stores `~` as `/~`; it is expanded once the
        // connection knows the remote home directory.
        guard pathPart.isEmpty || pathPart.hasPrefix("/") || pathPart.hasPrefix("~") else {
            return nil
        }
        return url(host: hostPart, path: pathPart)
    }
}
