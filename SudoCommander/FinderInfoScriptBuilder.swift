import Foundation

// MARK: - Finder "Get Info" AppleScript (own file for testability)

/// Assembles the AppleScript that shows Finder's "Get Info" window for a set of paths.
enum FinderInfoScriptBuilder {
    /// Builds the AppleScript source that opens one Finder "Get Info" window per path.
    ///
    /// Paths are embedded as AppleScript string literals.
    /// `\` and `"` are escaped, so no path can break out of its literal.
    /// This is the only AppleScript the app builds from data (see SECURITY.md).
    ///
    /// - Parameter paths: Absolute POSIX paths of the items to inspect.
    /// - Returns: The complete script, ready for `NSAppleScript`.
    static func source(forPaths paths: [String]) -> String {
        let openLines = paths.map { path -> String in
            let escaped = path
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "open information window of (POSIX file \"\(escaped)\" as alias)"
        }.joined(separator: "\n    ")
        return """
        tell application "Finder"
            activate
            \(openLines)
        end tell
        """
    }
}
