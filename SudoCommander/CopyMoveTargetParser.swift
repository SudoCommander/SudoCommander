// Extracted from AppViewModel.swift (file split).
import Foundation

/// Pure parse logic for the copy/move destination dialog, without UI or file-system access.
///
/// It derives the destination folder path from the edited input and, for a
/// single item, the destination name.
enum CopyMoveTargetParser {
    /// Splits the edited dialog input into destination folder and optional name.
    ///
    /// - Parameters:
    ///   - raw: The edited text from the dialog.
    ///   - isSingle: Whether exactly one item (file or folder) is selected.
    ///   - originalName: The original name of the single item (fallback).
    ///   - expandTilde: Whether to expand `~`; pass `false` for remote paths.
    /// - Returns: `(dirPath, singleName)` or `nil` on empty input.
    ///   `singleName` is only set when `isSingle`.
    static func parse(input raw: String, isSingle: Bool, originalName: String?,
                      expandTilde: Bool = true)
        -> (dirPath: String, singleName: String?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Check the trailing slash on the RAW input — `expandingTildeInPath` strips
        // it, otherwise "/dir/" would be misread as a file named "dir".
        let hadTrailingSlash = trimmed.hasSuffix("/")
        // Expand `~` only LOCALLY — for remote paths this would wrongly substitute the
        // local home.
        let expanded = expandTilde ? (trimmed as NSString).expandingTildeInPath : trimmed
        if isSingle {
            // Ends with "/" → the whole input is the target folder, keep original name.
            if hadTrailingSlash {
                return (expanded, originalName)
            }
            let dir = (expanded as NSString).deletingLastPathComponent
            let name = (expanded as NSString).lastPathComponent
            return (dir, name.isEmpty ? originalName : name)
        } else {
            // Several items: a trailing component with a wildcard ("*.*", "*") is
            // a placeholder and is dropped; otherwise the whole input is the folder.
            let last = (expanded as NSString).lastPathComponent
            let dir = !hadTrailingSlash && last.contains("*") ? (expanded as NSString).deletingLastPathComponent : expanded
            return (dir, nil)
        }
    }
}
