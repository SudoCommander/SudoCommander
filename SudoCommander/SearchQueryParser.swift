import Foundation

/// Parses the search-query language into a structured `NaturalSearchFilter`.
///
/// Syntax:
/// ```
/// foo                  Substring of the name (case-insensitive)
/// *foo*                Same as "foo": a leading and a trailing * are dropped
/// *.pdf                Extension (short form)
/// name:"My file.md"    Exact filename (case-insensitive)
/// ext:pdf              Extension
/// ext:pdf,docx,xls     Several extensions (comma-separated, no space)
/// >5MB                 Minimum size (suffixes B, KB, MB, GB, TB; binary units)
/// <5MB                 Maximum size
/// >2026-01-01          Modified on or after this day (YYYY-MM-DD)
/// <2026-12-31          Modified on or before this day
/// kind:file            Files only
/// kind:folder          Folders only
/// text:foo             Files whose content contains "foo" (see ContentSearcher)
/// text:"foo bar"       Content search for a phrase
/// "foo bar"            Quoted substring with spaces
/// ```
///
/// Several tokens combine with AND, in any order.
/// Examples:
///   `invoice ext:pdf`             → PDFs with "invoice" in the name
///   `*.pdf >2026-01-01`           → PDFs from 2026-01-01 on
///   `kind:folder Backup`          → folders with "Backup" in the name
///   `>5MB <100MB ext:jpg,png`     → JPG/PNG between 5 and 100 MB
enum SearchQueryParser {

    /// Parses a user query string into a ``NaturalSearchFilter``.
    ///
    /// Empty or whitespace-only input yields a filter without criteria. Unknown token
    /// forms, such as `>foo`, count as a name substring instead of being rejected. An
    /// unknown `kind:` value is ignored.
    static func parse(_ raw: String) -> NaturalSearchFilter {
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenize(trimmedRaw)
        var nameTokens: [String] = []
        var exactName = ""
        var extensions: [String] = []
        var minSize: Int64 = 0
        var maxSize: Int64 = 0
        var modifiedAfter = ""
        var modifiedBefore = ""
        var kind = "any"
        var contentText = ""

        for token in tokens {
            if token.isEmpty { continue }

            // text:foo / text:"foo bar" — content search (the quotes are already
            // removed by the tokenizer). The last text: token wins.
            if token.lowercased().hasPrefix("text:") {
                let value = String(token.dropFirst("text:".count))
                if !value.isEmpty { contentText = value }
                continue
            }

            if token.hasPrefix("name:"), token.count > 5 {
                exactName = String(token.dropFirst(5))
                continue
            }
            // ext:pdf,docx
            if token.hasPrefix("ext:") {
                let value = String(token.dropFirst("ext:".count))
                extensions.append(contentsOf: parseExtensionList(value))
                continue
            }
            // kind:file / kind:folder
            if token.hasPrefix("kind:") {
                let value = String(token.dropFirst("kind:".count)).lowercased()
                if value == "folder" || value == "folders" || value == "directory" || value == "dir" {
                    kind = "folders"
                } else if value == "file" || value == "files" {
                    kind = "files"
                }
                // Unknown value: ignored; the previous kind stays.
                continue
            }
            // *.ext (short form)
            if token.hasPrefix("*.") && token.count > 2 {
                let ext = String(token.dropFirst("*.".count)).lowercased()
                if !ext.contains("*") && !ext.contains(".") {
                    extensions.append(ext)
                    continue
                }
                // Another `*` or a dot (`*.tar.gz`): fall through to the substring rule.
            }
            // >5MB / <100KB / >5
            if token.hasPrefix(">") {
                let value = String(token.dropFirst())
                if let bytes = parseSize(value) {
                    minSize = bytes
                    continue
                }
                if let dateString = parseDate(value) {
                    modifiedAfter = dateString
                    continue
                }
                // Unknown >foo → treat as substring "foo" (drop the `>`)
                nameTokens.append(value)
                continue
            }
            if token.hasPrefix("<") {
                let value = String(token.dropFirst())
                if let bytes = parseSize(value) {
                    maxSize = bytes
                    continue
                }
                if let dateString = parseDate(value) {
                    modifiedBefore = dateString
                    continue
                }
                nameTokens.append(value)
                continue
            }

            // Substring. A leading or trailing `*` is redundant, because every name
            // term is a substring: `*foo*` → `foo`. A `*` in the middle (`fo*bar`)
            // stays literal; the search has no glob matching.
            var substring = token
            if substring.hasPrefix("*") { substring.removeFirst() }
            if substring.hasSuffix("*") { substring.removeLast() }
            if !substring.isEmpty {
                nameTokens.append(substring)
            }
        }

        // Both name forms: see `NaturalSearchFilter.nameContains` and `namePhrases`.
        let nameContains = nameTokens.joined(separator: " ")
        let namePhrases = nameTokens
        // Only files have content; an explicit kind:folder stays (then nothing matches).
        if !contentText.isEmpty && kind == "any" { kind = "files" }

        return NaturalSearchFilter(
            nameContains: nameContains,
            namePhrases: namePhrases,
            exactName: exactName,
            extensions: extensions.uniqued(),
            minSizeBytes: minSize,
            maxSizeBytes: maxSize,
            modifiedAfter: modifiedAfter,
            modifiedBefore: modifiedBefore,
            kind: kind,
            summary: buildSummary(
                exactName: exactName,
                namePhrases: namePhrases,
                extensions: extensions.uniqued(),
                minSize: minSize,
                maxSize: maxSize,
                modifiedAfter: modifiedAfter,
                modifiedBefore: modifiedBefore,
                kind: kind,
                contentText: contentText
            ),
            contentText: contentText
        )
    }

    // MARK: - Tokenization

    /// Splits the input on whitespace, but treats "quoted strings"
    /// as one token (even with spaces inside).
    ///
    /// The quote characters themselves are dropped; an unclosed quote runs to the end of the input.
    static func tokenize(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for char in input {
            if char == "\"" {
                inQuotes.toggle()
                continue
            }
            if !inQuotes && char.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(char)
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    // MARK: - Size parsing

    /// Parses size strings like "5MB", "100KB", "1.5GB", "512" (bytes).
    ///
    /// Units are binary (1 KB = 1024 bytes) and case-insensitive.
    ///
    /// - Returns: The size in bytes, or `nil` when the string is not a non-negative size.
    static func parseSize(_ raw: String) -> Int64? {
        let upper = raw.uppercased()
        let units: [(String, Int64)] = [
            ("TB", 1_099_511_627_776),
            ("GB", 1_073_741_824),
            ("MB", 1_048_576),
            ("KB", 1024),
            ("B", 1)
        ]
        for (suffix, factor) in units {
            if upper.hasSuffix(suffix) {
                let numberPart = String(upper.dropLast(suffix.count))
                guard let value = Double(numberPart), value.isFinite, value >= 0 else {
                    return nil
                }
                let scaled = (value * Double(factor)).rounded()
                guard scaled.isFinite, let bytes = Int64(exactly: scaled) else {
                    return nil
                }
                return bytes
            }
        }
        // Number only (no suffix) = bytes
        if let value = Int64(upper), value >= 0 {
            return value
        }
        return nil
    }

    // MARK: - Date parsing

    /// Checks whether the string is a YYYY-MM-DD date and returns it normalized.
    ///
    /// - Returns: The date as YYYY-MM-DD (Gregorian calendar), or `nil` if not parseable.
    static func parseDate(_ raw: String) -> String? {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.calendar = Calendar(identifier: .gregorian)
        guard let date = fmt.date(from: raw) else { return nil }
        return fmt.string(from: date)
    }

    // MARK: - Extension list

    /// Splits a comma-separated extension list into lowercased extensions without a leading dot.
    static func parseExtensionList(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }
            .filter { !$0.isEmpty }
    }

    // MARK: - Summary

    /// Builds a localized plain-text description of the filter; empty when no criterion is set.
    ///
    /// Only tests read it, through `NaturalSearchFilter.summary`.
    private static func buildSummary(
        exactName: String,
        namePhrases: [String],
        extensions: [String],
        minSize: Int64,
        maxSize: Int64,
        modifiedAfter: String,
        modifiedBefore: String,
        kind: String,
        contentText: String
    ) -> String {
        var parts: [String] = []
        if !namePhrases.isEmpty {
            // One phrase is quoted; several are quoted each and joined by "+".
            if namePhrases.count == 1 {
                parts.append(String(localized: "Name contains “\(namePhrases[0])”"))
            } else {
                let quoted = namePhrases.map { "“\($0)”" }.joined(separator: " + ")
                parts.append(String(localized: "Name contains \(quoted)"))
            }
        }
        if !exactName.isEmpty {
            parts.append(String(localized: "Name is “\(exactName)”"))
        }
        if !extensions.isEmpty {
            parts.append(String(localized: ".\(extensions.joined(separator: "/")) files"))
        }
        if minSize > 0 {
            parts.append("≥ \(formatBytes(minSize))")
        }
        if maxSize > 0 {
            parts.append("≤ \(formatBytes(maxSize))")
        }
        if !contentText.isEmpty {
            parts.append(String(localized: "contains text “\(contentText)”"))
        }
        if !modifiedAfter.isEmpty {
            parts.append(String(localized: "after \(modifiedAfter)"))
        }
        if !modifiedBefore.isEmpty {
            parts.append(String(localized: "until \(modifiedBefore)"))
        }
        if kind == "files" {
            parts.append(String(localized: "files only"))
        } else if kind == "folders" {
            parts.append(String(localized: "folders only"))
        }
        return parts.joined(separator: " · ")
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.fileSize(bytes)
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

// MARK: - Filter model and application
//
// The deterministic filter core that ADR 0010 kept when the AI search was
// removed. It powers the syntax of `SearchQueryParser`; the type names still
// carry the old "natural language" prefix.

/// Structured filter that ``SearchQueryParser`` builds from a query.
///
/// Deliberately flat: an empty value ("", 0, []) means "no condition" instead of `nil`.
struct NaturalSearchFilter: Equatable, Sendable {
    /// The name terms joined by spaces; "" = no name condition.
    ///
    /// This joined form loses phrase boundaries, so `apply` prefers `namePhrases`.
    /// It splits `nameContains` at whitespace only when `namePhrases` is empty, as in
    /// filters that tests build directly. `hasAnyCriterion` reads this form.
    var nameContains: String
    /// The name terms as the parser found them; each must occur in the name.
    ///
    /// A quoted term such as `"invoice 2024"` stays one phrase. `apply` matches each
    /// phrase case-insensitively against the name or the display name. All phrases
    /// must match, in any order.
    var namePhrases: [String] = []
    /// A complete on-disk filename, including its extension, independent of Finder display preferences.
    var exactName: String = ""
    /// Allowed extensions without a dot, e.g. ["pdf","docx"]. [] = all.
    var extensions: [String]
    /// Minimum size in bytes. 0 = no lower bound.
    var minSizeBytes: Int64
    /// Maximum size in bytes. 0 = no upper limit.
    var maxSizeBytes: Int64
    /// Earliest modification date as ISO YYYY-MM-DD. "" = none.
    var modifiedAfter: String
    /// Latest modification date as ISO YYYY-MM-DD. "" = none.
    var modifiedBefore: String
    /// "files" / "folders" / "any".
    var kind: String
    /// Plain-text description of the filter, built by the parser; only tests read it.
    var summary: String
    /// Text that the file content must contain (`text:` token); "" = no content condition.
    ///
    /// The panel checks it asynchronously via ``ContentSearcher``, not
    /// ``NaturalLanguageSearch/apply(_:to:)``.
    var contentText: String = ""

    /// `true` if at least one criterion is set; a filter without criteria changes nothing.
    var hasAnyCriterion: Bool {
        !nameContains.isEmpty
        || !exactName.isEmpty
        || !extensions.isEmpty
        || minSizeBytes > 0
        || maxSizeBytes > 0
        || !modifiedAfter.isEmpty
        || !modifiedBefore.isEmpty
        || (kind == "files" || kind == "folders")
        || !contentText.isEmpty
    }
}

/// Deterministic filter engine of the search syntax (see the note above).
enum NaturalLanguageSearch {
    /// Applies a parsed filter to a ``FileItem`` list.
    ///
    /// The ".." entry always stays, so the user can still navigate up.
    ///
    /// - Parameters:
    ///   - filter: The filter to apply; without any criterion it changes nothing.
    ///   - items: The items to filter.
    /// - Returns: The matching items in their original order.
    static func apply(_ filter: NaturalSearchFilter, to items: [FileItem]) -> [FileItem] {
        guard filter.hasAnyCriterion else { return items }
        return items.filter(predicate(for: filter))
    }

    /// Prepare phrases, extensions and date bounds once for a list or a stream.
    static func predicate(for filter: NaturalSearchFilter) -> @Sendable (FileItem) -> Bool {
        guard filter.hasAnyCriterion else { return { _ in true } }

        // Lowercased phrases: `namePhrases`, else `nameContains` split at whitespace
        // (see `NaturalSearchFilter.nameContains`).
        let phrases: [String]
        if !filter.namePhrases.isEmpty {
            phrases = filter.namePhrases
                .map { $0.lowercased() }
                .filter { !$0.isEmpty }
        } else if !filter.nameContains.isEmpty {
            phrases = filter.nameContains.lowercased()
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
                .filter { !$0.isEmpty }
        } else {
            phrases = []
        }
        let exts = Set(filter.extensions.map { $0.lowercased() })
        // Dates use the Gregorian calendar and the POSIX locale explicitly. With a
        // Japanese, Persian or Thai Buddhist system calendar, dates would otherwise
        // shift or fail to parse. `Calendar.current` is not enough: the default
        // calendar can be changed in System Settings.
        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy-MM-dd"
        dateFmt.locale = Locale(identifier: "en_US_POSIX")
        dateFmt.calendar = Calendar(identifier: .gregorian)
        let calendar = Calendar(identifier: .gregorian)

        // Both bounds include their whole day: `modifiedAfter` starts at 00:00,
        // `modifiedBefore` ends before 00:00 of the next day.
        let afterDate: Date? = filter.modifiedAfter.isEmpty ? nil :
            dateFmt.date(from: filter.modifiedAfter).map { calendar.startOfDay(for: $0) }
        let beforeExclusive: Date? = filter.modifiedBefore.isEmpty ? nil :
            dateFmt.date(from: filter.modifiedBefore).flatMap { d in
                let startOfDay = calendar.startOfDay(for: d)
                return calendar.date(byAdding: .day, value: 1, to: startOfDay)
            }

        return { item in
            if item.isParentEntry { return true }

            // Kind filter
            switch filter.kind {
            case "files":   if item.isDirectoryLike { return false }
            case "folders": if !item.isDirectoryLike { return false }
            default: break
            }

            if !filter.exactName.isEmpty, item.name.caseInsensitiveCompare(filter.exactName) != .orderedSame {
                return false
            }

            // Name phrases, AND-combined (see `NaturalSearchFilter.namePhrases`).
            if !phrases.isEmpty {
                let hayName = item.name.lowercased()
                let hayDisplay = item.displayName.lowercased()
                let allMatch = phrases.allSatisfy { phrase in
                    hayName.contains(phrase) || hayDisplay.contains(phrase)
                }
                if !allMatch { return false }
            }

            // Extensions
            if !exts.isEmpty {
                let ext = (item.name as NSString).pathExtension.lowercased()
                if !exts.contains(ext) { return false }
            }

            // Size range. Folders usually have no size of their own, and a size
            // filter (`>10MB`) almost always means files, even with kind "any".
            // So items without a size fail it, unless kind is "folders": then they
            // pass, because computed folder sizes (`PanelViewModel.folderSizes`)
            // are not part of this filter.
            let hasSizeFilter = filter.minSizeBytes > 0 || filter.maxSizeBytes > 0
            if let size = item.size.map({ Int64($0) }) {
                if filter.minSizeBytes > 0 && size < filter.minSizeBytes { return false }
                if filter.maxSizeBytes > 0 && size > filter.maxSizeBytes { return false }
            } else if hasSizeFilter && filter.kind != "folders" {
                return false
            }

            // Date range. An item without a date fails it only when kind is "files";
            // for "any" and "folders" it passes.
            if let mtime = item.modificationDate {
                if let after = afterDate, mtime < after { return false }
                if let before = beforeExclusive, mtime >= before { return false }
            } else if filter.kind == "files" {
                if afterDate != nil || beforeExclusive != nil { return false }
            }

            return true
        }
    }
}
