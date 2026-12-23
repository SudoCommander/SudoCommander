import Foundation

/// Recognizes SMB (network drive) addresses.
///
/// SSH has a transport of its own (`sftp://` URLs, run through `ssh` and `scp`).
/// SMB shares instead are mounted by macOS under `/Volumes/<Share>`, and from then
/// on they are ordinary local paths: browsing, copying, F4, F6 and F8 work
/// unchanged. This helper only recognizes the typed address and returns a
/// canonical `smb://` URL, which `NSWorkspace.open` hands to macOS for mounting.
enum SMBLocation {
    /// The URL scheme of SMB addresses.
    static let scheme = "smb"

    /// Returns whether the URL uses the `smb` scheme (case-insensitive).
    static func isSMB(_ url: URL) -> Bool { url.scheme?.lowercased() == scheme }

    /// Converts user input into a canonical, correctly percent-encoded `smb://` URL.
    ///
    /// Accepts `smb://host[/share/…]`, `smb://user@host/share`, `//host/share`
    /// (UNC style) and a bare IPv4 address (`192.168.178.78`).
    ///
    /// Deliberately restrictive: a bare host name (`myserver`, `nas.local`) is not
    /// taken as SMB, so SSH aliases and local folder names are not misread. To
    /// reach a bare IPv4 address via SSH instead, append a colon (`192.168.178.78:`).
    ///
    /// - Parameter raw: The address as typed; surrounding whitespace is ignored.
    /// - Returns: The canonical URL, or `nil` if the input is not an SMB address or its host is invalid.
    static func parseInput(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("//") {
            s = "smb:" + s                       // //host/share → smb://host/share
        } else if !s.lowercased().hasPrefix("smb://"), isBareIPv4(s) {
            s = "smb://" + s                      // bare IPv4 → smb://ip
        }
        guard s.lowercased().hasPrefix("smb://") else { return nil }

        let rest = String(s.dropFirst("smb://".count))   // host[/share/…]
        guard !rest.isEmpty else { return nil }
        let firstSlash = rest.firstIndex(of: "/")
        let hostPart = firstSlash.map { String(rest[..<$0]) } ?? rest
        let pathPart = firstSlash.map { String(rest[$0...]) } ?? ""

        // Allow at most one "@": validation reads the last segment, but the
        // assignment below splits at the first "@", so a second "@" could slip
        // past the host allowlist (e.g. "a@b@evil").
        guard hostPart.filter({ $0 == "@" }).count <= 1 else { return nil }
        // Validate host (optional user@, no leading "-", allowed characters).
        let bareHost = hostPart.split(separator: "@").last.map(String.init) ?? hostPart
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !bareHost.isEmpty, !bareHost.hasPrefix("-"),
              bareHost.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }

        var comps = URLComponents()
        comps.scheme = scheme
        if let at = hostPart.firstIndex(of: "@") {
            let user = hostPart[..<at]
            guard !user.isEmpty, !user.contains(":"), !user.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                else { return nil }
            comps.user = String(user)
            comps.host = String(hostPart[hostPart.index(after: at)...])
        } else {
            comps.host = hostPart
        }
        // URLComponents percent-encodes spaces & special characters in the path
        // (e.g. "/MacBook Exchange" → "/MacBook%20Exchange").
        if !pathPart.isEmpty { comps.path = pathPart }
        // Final validation: an actually valid smb:// URL with host.
        guard let url = comps.url, isSMB(url), let h = url.host, !h.isEmpty else { return nil }
        return url
    }

    /// Returns the label for status messages: the full `smb://` address.
    static func displayLabel(for url: URL) -> String { url.absoluteString }

    /// Returns whether the string is a bare IPv4 address.
    ///
    /// Strict detection: exactly four dot-separated decimal groups of 1–3 digits, each 0–255.
    static func isBareIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3
                && part.allSatisfy(\.isNumber)
                && (Int(part) ?? 999) <= 255
        }
    }
}
