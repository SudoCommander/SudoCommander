import Foundation

// MARK: - Archive naming (outside AppViewModel for testability)

/// Naming helpers for archive files.
enum ArchiveNaming {
    /// Returns the archive base name without the (multi-part) extension.
    ///
    /// Example: "project.tar.gz" → "project". Matching ignores case, and the longest
    /// suffix wins (".tar.gz" before ".gz"). An unknown extension falls back to
    /// stripping one extension.
    static func baseName(_ url: URL) -> String {
        let n = url.lastPathComponent
        let lower = n.lowercased()
        let stripped: String
        if let suffix = [".tar.gz", ".tar.bz2", ".tar.xz", ".tgz", ".tbz2", ".tbz", ".txz", ".tar", ".zip", ".gz"]
            .first(where: { lower.hasSuffix($0) }) {
            stripped = String(n.dropLast(suffix.count))
        } else {
            stripped = (n as NSString).deletingPathExtension
        }
        if stripped.isEmpty || stripped == "." || stripped == ".." {
            return String(localized: "extracted")
        }
        return stripped
    }
}
