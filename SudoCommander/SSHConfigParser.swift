import Foundation

/// Extracts the concrete `Host` aliases from an OpenSSH client configuration.
///
/// The Places menu and the connect dialog offer these aliases: the servers the user reaches with `ssh <alias>`.
/// Wildcard and negated patterns are skipped; they name no concrete host.
/// `Include` files are not read, so aliases defined there are missing.
enum SSHConfigParser {

    /// Reads the host aliases from an SSH config file.
    ///
    /// - Parameter configPath: The config file to read; `nil` means the default `~/.ssh/config`.
    /// - Returns: The concrete aliases in file order, or an empty list if the file doesn't exist or is unreadable.
    static func hostAliases(configPath: URL? = nil) -> [String] {
        let path = configPath ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/config")
        guard let content = try? String(contentsOf: path, encoding: .utf8) else { return [] }
        return parse(content)
    }

    /// Parses the text of an SSH config and returns its concrete host aliases.
    ///
    /// A pure function, testable without a file system. Only `Host` lines are considered,
    /// in all three forms `Host a`, `Host=a` and `Host = a`; wildcard (`*`, `?`) and
    /// negated (`!`) patterns are skipped.
    ///
    /// - Parameter content: The full text of the config file.
    /// - Returns: The aliases in their original order, with duplicates removed.
    static func parse(_ content: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            // ssh_config allows an optional "=" between keyword and arguments.
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard parts.count >= 2, parts[0].lowercased() == "host" else { continue }
            for token in parts.dropFirst() {
                let alias = String(token)
                // Wildcards / negations are not concrete connection targets.
                if alias.contains("*") || alias.contains("?") || alias.hasPrefix("!") { continue }
                if seen.insert(alias).inserted { result.append(alias) }
            }
        }
        return result
    }
}
