import Foundation

/// Marking by name pattern, like Total Commander's "select group".
///
/// Pure and unit-tested; `AppViewModel+PatternSelection` applies it to the active panel.
///
/// Syntax: `*` = any characters, `?` = one character, case-insensitive,
/// several patterns separated by `;`. A pattern matches FILES; a trailing
/// `/` makes it match FOLDERS instead (`*/` = all folders). `*.*` means all
/// files, including those without an extension (as in Total Commander).
enum PatternSelection {

    /// Splits the user input at `;` into trimmed, non-empty patterns.
    static func patterns(from input: String) -> [String] {
        input.split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Returns whether `item` matches at least one of `patterns`.
    ///
    /// Patterns with a trailing `/` match only folders, all others only files;
    /// the ".." entry never matches.
    static func matches(_ item: FileItem, patterns: [String]) -> Bool {
        guard !item.isParentEntry else { return false }
        return patterns.contains { pattern in
            if pattern.hasSuffix("/") {
                return item.isDirectoryLike && wildcard(item.name, String(pattern.dropLast()))
            }
            return !item.isDirectoryLike && wildcard(item.name, pattern == "*.*" ? "*" : pattern)
        }
    }

    /// Case-insensitive glob match with `*` and `?`.
    ///
    /// - Parameters:
    ///   - name: The text to test, usually a file name.
    ///   - pattern: The glob pattern; the whole name must match.
    static func wildcard(_ name: String, _ pattern: String) -> Bool {
        let text = Array(name.lowercased())
        let pat = Array(pattern.lowercased())
        var ti = 0, pi = 0
        var starPi = -1, starTi = 0
        while ti < text.count {
            if pi < pat.count, pat[pi] == "?" || pat[pi] == text[ti] {
                ti += 1; pi += 1
            } else if pi < pat.count, pat[pi] == "*" {
                starPi = pi; starTi = ti; pi += 1
            } else if starPi >= 0 {
                pi = starPi + 1; starTi += 1; ti = starTi
            } else {
                return false
            }
        }
        while pi < pat.count, pat[pi] == "*" { pi += 1 }
        return pi == pat.count
    }

    /// Returns the prefill of the pattern prompt: the cursor file's extension, else all files (`*.*`).
    static func defaultPattern(cursor: FileItem?) -> String {
        sameExtensionPattern(cursor: cursor) ?? "*.*"
    }

    /// Builds a `*.ext` pattern from the extension of the file under the cursor.
    ///
    /// - Returns: `*.ext`, or `nil` for no cursor, folders, ".." and files without an extension.
    static func sameExtensionPattern(cursor: FileItem?) -> String? {
        guard let cursor, !cursor.isParentEntry, !cursor.isDirectoryLike else { return nil }
        let ext = (cursor.name as NSString).pathExtension
        return ext.isEmpty ? nil : "*.\(ext)"
    }

    /// Returns the IDs of all `items` that match the `;`-separated patterns in `input`.
    static func matchingIDs(in items: [FileItem], input: String) -> Set<FileItem.ID> {
        let list = patterns(from: input)
        return Set(items.filter { matches($0, patterns: list) }.map(\.id))
    }
}
