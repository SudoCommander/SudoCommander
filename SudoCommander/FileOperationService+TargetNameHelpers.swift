// Target-name helpers (conflict-free names, sameness checks, NAME_MAX
// truncation), split out of FileOperationService.swift (file split).
import Darwin
import Foundation

/// Naming rules of the directory receiving new entries. Unknown capabilities
/// cannot prove that two different source names will remain different.
enum VolumeNameRules {
    private static let locale = Locale(identifier: "en_US_POSIX")

    /// The receiving volume's rule, or nil if the filesystem does not report it.
    static func caseSensitive(at directory: URL) -> Bool? {
        (try? directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames
    }

    /// A locale-independent grouping key, never a name to publish.
    static func folded(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: locale)
    }

    /// Potential collisions, by complete sibling group and independent of listing order.
    static func collisions(_ names: [String], caseSensitive: @autoclosure () -> Bool?) -> [[String]] {
        let groups = Dictionary(grouping: names, by: folded).values.filter { $0.count > 1 }
        guard !groups.isEmpty, caseSensitive() != true else { return [] }
        return groups.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }

    /// Warn once per group rather than letting a batch-wide overwrite choice select a winner.
    static func blockedSelection(_ names: [String], sources: [URL], in directory: URL?,
                                 mayOverwrite: Bool) -> (names: Set<String>, failures: [String]) {
        // Without a resolver every top-level conflict takes a free name; no selection member is replaced.
        guard mayOverwrite, names.count > 1, let directory else { return ([], []) }
        let groups = collisions(Array(Set(names)), caseSensitive: caseSensitive(at: directory))
        var blocked = Set(groups.joined()), warnings = groups.map(collisionMessage)
        // Recursive search and paste can flatten separate folders. Even a case-sensitive
        // destination has just one entry for two identical names. The resolver-less mode
        // generates a free name for each conflict and never replaces an earlier result.
        let byName = Dictionary(grouping: zip(names, sources), by: { $0.0 })
        for (name, entries) in byName.sorted(by: { $0.key < $1.key }) where entries.count > 1 {
            let paths = Set(entries.map { $0.1.absoluteString })
            guard paths.count > 1 else { continue }
            blocked.insert(name)
            warnings.append(collisionMessage(entries.map { $0.1.path }.sorted()))
        }
        return (blocked, warnings)
    }

    /// All names are retained in the warning so the user can resolve the ambiguity.
    static func collisionMessage(_ names: [String]) -> String {
        let list = names.joined(separator: ", ")
        return String(localized: "These names may denote the same destination entry: \(list). No file in this group was transferred.")
    }
}

extension FileOperationService {
    // MARK: - Target-name helpers

    /// Confirming the unchanged preset is a no-op even when its existing name has outer
    /// spaces. For newly typed names keep the existing trimming policy, without folding NFC/NFD.
    static func requestedRename(_ input: String, from current: String) -> String? {
        guard !input.utf8.elementsEqual(current.utf8) else { return nil }
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.utf8.elementsEqual(current.utf8) ? nil : name
    }

    /// Whether anything exists at `url`, including a symbolic link whose target is gone.
    ///
    /// `fileExists(atPath:)` follows links and reports a dangling link as absent. A copy would
    /// then see no conflict and fail later, when it publishes its result ("already an item with
    /// the same name"). `attributesOfItem` does not follow the link.
    func itemExists(at url: URL) -> Bool {
        (try? fileManager.attributesOfItem(atPath: url.path)) != nil
    }

    /// Compound archive extensions that stay together when a suffix is inserted:
    /// "test.tar.bz2" duplicates to "test copy.tar.bz2", not "test.tar copy.bz2".
    private static let compoundExtensions = ["tar.gz", "tar.bz2", "tar.xz", "tar.zst", "tar.lz", "tar.lzma", "tar.z"]

    /// Splits a file name into stem and extension, keeping compound archive extensions whole.
    ///
    /// - Returns: The stem and the extension without the dot (empty for none). A name that is
    ///   only a compound extension ("tar.gz") splits at its last dot ("tar" + "gz") and so
    ///   keeps a stem.
    static func stemAndExtension(of name: String) -> (stem: String, ext: String) {
        let lower = name.lowercased()
        for compound in compoundExtensions where lower.hasSuffix("." + compound) && name.count > compound.count + 1 {
            return (String(name.dropLast(compound.count + 1)), String(name.suffix(compound.count)))
        }
        let ext = (name as NSString).pathExtension
        return (ext.isEmpty ? name : String(name.dropLast(ext.count + 1)), ext)
    }

    /// Builds `stem + suffix (+ "." + ext)` clamped to at most `maxBytes` UTF-8 bytes
    /// in both the stored and the decomposed spelling. Retain the identifying suffix
    /// and at least the first stem character if possible, even with a huge extension.
    private static func fittingUTF8Name(stem: String, suffix: String, ext: String, maxBytes: Int = 255) -> String {
        let budget = maxBytes - generatedByteCount(suffix)
        let first = stem.first.map(String.init) ?? "_"
        let usableStem = generatedByteCount(first) <= budget ? stem : "_"
        let reserved = usableStem.first.map { generatedByteCount(String($0)) } ?? 1
        let ending = truncateToUTF8Bytes(ext, max(0, budget - reserved - 1))
        let tail = ending.isEmpty ? suffix : "\(suffix).\(ending)"
        return truncateToUTF8Bytes(usableStem, maxBytes - generatedByteCount(tail)) + tail
    }

    private static func generatedByteCount(_ value: String) -> Int {
        max(value.utf8.count, value.decomposedStringWithCanonicalMapping.utf8.count)
    }

    /// lstat counts dangling links as occupied. Only ENOENT means free:
    /// a name rejected by this volume or an inaccessible parent is not a usable slot.
    private func nameIsFree(_ url: URL) throws -> Bool {
        var entry = stat()
        if lstat(url.path, &entry) == 0 { return false }
        let code = errno
        if code == ENOENT { return true }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// Returns `proposedURL` if it is free, otherwise the first free "Name N.ext" (N = 2…10 000).
    ///
    /// - Throws: ``FileOperationError`` if all candidates up to 10 000 are taken.
    func nonConflictingURL(for proposedURL: URL) throws -> URL {
        let directory = proposedURL.deletingLastPathComponent()
        let (base, ext) = Self.stemAndExtension(of: proposedURL.lastPathComponent)
        do {
            if try nameIsFree(proposedURL) { return proposedURL }
        } catch let error as POSIXError where error.code == .ENAMETOOLONG {
            // Ask the filesystem first: APFS can accept free, long Unicode names that
            // a fixed UTF-8 budget would unnecessarily shorten. Only repair rejected ones.
            let fitted = Self.fittingUTF8Name(stem: base, suffix: "", ext: ext)
            guard !fitted.utf8.elementsEqual(proposedURL.lastPathComponent.utf8) else { throw error }
            let candidate = directory.appendingPathComponent(fitted)
            if try nameIsFree(candidate) { return candidate }
        }

        for index in 2...10_000 {
            let candidateName = Self.fittingUTF8Name(stem: base, suffix: " \(index)", ext: ext)
            let candidate = directory.appendingPathComponent(candidateName)
            if try nameIsFree(candidate) {
                return candidate
            }
        }

        throw FileOperationError(message: String(localized: "No available destination name found: \(proposedURL.lastPathComponent)"))
    }

    /// The duplicate suffixes, the localized one first ("copy" or "Kopie", as in the Finder).
    ///
    /// The candidate probe checks every spelling, so duplicates made under the
    /// other language keep counting up instead of colliding.
    private static let duplicateSuffixes = [String(localized: "copy"), "copy", "Kopie"]

    /// Returns a free duplicate name next to `sourceURL`: "Name copy.ext", then "Name copy N.ext".
    ///
    /// A candidate counts as taken if it exists under any known suffix spelling.
    ///
    /// - Throws: ``FileOperationError`` if all candidates up to 10 000 are taken.
    func nonConflictingDuplicateURL(for sourceURL: URL) throws -> URL {
        let directory = sourceURL.deletingLastPathComponent()
        let (base, ext) = Self.stemAndExtension(of: sourceURL.lastPathComponent)
        let suffix = Self.duplicateSuffixes[0]

        func exists(anySuffix index: Int?) throws -> Bool {
            for candidateSuffix in Self.duplicateSuffixes {
                let tail = index.map { " \(candidateSuffix) \($0)" } ?? " \(candidateSuffix)"
                let name = Self.fittingUTF8Name(stem: base, suffix: tail, ext: ext)
                if try !nameIsFree(directory.appendingPathComponent(name)) {
                    return true
                }
            }
            return false
        }

        let firstName = Self.fittingUTF8Name(stem: base, suffix: " \(suffix)", ext: ext)
        guard try exists(anySuffix: nil) else {
            return directory.appendingPathComponent(firstName)
        }

        for index in 2...10_000 where try !exists(anySuffix: index) {
            let name = Self.fittingUTF8Name(stem: base, suffix: " \(suffix) \(index)", ext: ext)
            return directory.appendingPathComponent(name)
        }

        throw FileOperationError(message: String(localized: "No available copy name found: \(sourceURL.lastPathComponent)"))
    }

    /// Whether two URLs denote the same directory (path, symlink or inode identity).
    func isSameDirectory(_ lhs: URL, _ rhs: URL) -> Bool {
        sameFilesystemObject(lhs, rhs)
    }

    /// Whether two URLs denote the same filesystem object (path, symlink or inode identity).
    func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        sameFilesystemObject(lhs, rhs)
    }

    /// The name prefix of the engine's hidden temp siblings (staged copies and backups).
    static let stagingNamePrefix = ".sudocommander-inprogress-"

    /// Builds the name of a hidden temp sibling: a staged copy, a backup, or the temp entry of a move or rename.
    ///
    /// The name never exceeds `maxBytes` (NAME_MAX, 255 bytes), so a long final
    /// name cannot make creating or renaming the entry fail with ENAMETOOLONG.
    /// If needed, the final name is truncated byte-exactly without cutting a
    /// character; the UUID keeps the name unique.
    ///
    /// - Parameters:
    ///   - finalName: The final file name the temp sibling stands in for.
    ///   - maxBytes: Maximum length of the result in UTF-8 bytes.
    static func temporarySiblingName(for finalName: String, maxBytes: Int = 255) -> String {
        let prefix = "\(stagingNamePrefix)\(UUID().uuidString)-"
        let budget = max(0, maxBytes - prefix.utf8.count)
        return prefix + truncateToUTF8Bytes(finalName, budget)
    }

    /// Truncates `s` to at most `budget` UTF-8 bytes without cutting a character in the
    /// middle of its multi-byte sequence.
    static func truncateToUTF8Bytes(_ s: String, _ budget: Int) -> String {
        if generatedByteCount(s) <= budget { return s }
        var result = ""
        var used = 0
        for ch in s {
            let chBytes = generatedByteCount(String(ch))
            if used + chBytes > budget { break }
            result.append(ch)
            used += chBytes
        }
        return result
    }

    /// Resolves symlinks and on-disk case of the longest existing prefix of `url`,
    /// then re-appends any trailing path components that do not exist yet.
    ///
    /// `URL.resolvingSymlinksInPath()` leaves parent symlinks and case differences
    /// untouched whenever the final component does not exist yet (the normal case
    /// for a rename-on-copy target). Walking up to the nearest existing ancestor
    /// and resolving it with `realpath(3)` canonicalizes both symlinks and case on
    /// case-insensitive volumes.
    static func canonicalPath(for url: URL) -> String {
        var current = url.standardizedFileURL
        var trailing: [String] = []
        while true {
            if let resolved = realpath(current.path, nil) {
                defer { free(resolved) }
                var result = URL(fileURLWithPath: String(cString: resolved))
                for component in trailing.reversed() {
                    result.appendPathComponent(component)
                }
                return result.path
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                return url.standardizedFileURL.path
            }
            trailing.append(current.lastPathComponent)
            current = parent
        }
    }

    /// Returns `true` if `descendant` is the same directory as `ancestor` or lies within it.
    ///
    /// Only a real directory (including a macOS package) can contain a descendant: a
    /// symbolic link to a folder is copied or moved as the link itself (lstat semantics),
    /// so placing it inside its target directory does not recurse. Both paths resolve the
    /// longest existing prefix via `canonicalPath(for:)`, catching parent symlinks and
    /// case differences even when the target name does not exist yet, and compare path
    /// components so `/foobar` does not match `/foo`.
    func isDirectory(_ descendant: URL, withinOrEqualTo ancestor: URL) -> Bool {
        guard entryKind(at: ancestor) == .directory else { return false }
        let ancestorComponents = URL(fileURLWithPath: Self.canonicalPath(for: ancestor)).pathComponents
        let descendantComponents = URL(fileURLWithPath: Self.canonicalPath(for: descendant)).pathComponents
        guard descendantComponents.count >= ancestorComponents.count else { return false }
        return Array(descendantComponents.prefix(ancestorComponents.count)) == ancestorComponents
    }

    /// Whether two URLs denote the same filesystem object.
    ///
    /// More robust than a path comparison: it resolves symlinks and, if both
    /// entries exist, compares their identity (`fileResourceIdentifier`). That
    /// catches /Foo vs /foo on a case-insensitive volume, symlinks and hard
    /// links. It protects against data loss: an `.overwrite` must never trash a
    /// destination that actually is the source.
    private func sameFilesystemObject(_ lhs: URL, _ rhs: URL) -> Bool {
        if normalizedPath(lhs) == normalizedPath(rhs) { return true }
        if lhs.resolvingSymlinksInPath().standardizedFileURL.path
            == rhs.resolvingSymlinksInPath().standardizedFileURL.path { return true }
        let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        if let lid = (try? lhs.resourceValues(forKeys: keys))?.fileResourceIdentifier,
           let rid = (try? rhs.resourceValues(forKeys: keys))?.fileResourceIdentifier {
            return lid.isEqual(rid)
        }
        return false
    }

    private func normalizedPath(_ url: URL) -> String {
        // Byte-exact standardized path, without case folding: a case-sensitive
        // volume keeps /Foo and /foo apart. On a case-insensitive volume the
        // identity check in sameFilesystemObject catches /Foo vs /foo.
        url.standardizedFileURL.path
    }
}
