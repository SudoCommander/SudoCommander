import Foundation
import AppKit
import PDFKit

/// Searches the contents of a file for a text, like Total Commander's "Find text".
///
/// Handles plain text in UTF-8, UTF-16 (LE/BE, with or without BOM), Windows-1252
/// ("ANSI") and ASCII. Office Open XML (docx, xlsx, pptx and their macro and template
/// variants) and OpenDocument (odt, ods, odp) are read from the XML parts of the ZIP
/// container, RTF and PDF via the system frameworks. Any other file, including legacy
/// binary Office formats such as .doc/.xls, is scanned byte-wise for the text encoded
/// as UTF-8, UTF-16LE/BE and Windows-1252.
///
/// Matching is case-insensitive and diacritic-sensitive ("e" does not match "é").
/// The file checks are synchronous and meant to run off the main thread. They check
/// `Task.isCancelled` between chunks of large files.
enum ContentSearcher {

    /// Files above this size are not decoded as a whole but scanned byte-wise.
    static let maxDecodedTextBytes = 64 * 1024 * 1024
    /// Upper bound for one decompressed ZIP entry (protects against ZIP bombs).
    static let maxZipEntryBytes = 256 * 1024 * 1024

    private static let ooxmlExtensions: Set<String> = [
        "docx", "docm", "dotx", "dotm", "xlsx", "xlsm", "xltx", "xltm", "pptx", "pptm", "potx", "potm"
    ]
    private static let odfExtensions: Set<String> = ["odt", "ods", "odp", "ott", "ots", "otp"]

    /// Whether the file at `url` contains `text`.
    ///
    /// - Parameters:
    ///   - url: A local file URL; folders never match.
    ///   - text: The text to find; leading/trailing whitespace is significant.
    /// - Returns: `true` if the text occurs; `false` for no match, an empty text, a
    ///   cancelled task, or an unreadable file (a search must not stop at one bad file).
    static func fileContains(_ url: URL, text: String) -> Bool {
        guard !text.isEmpty, url.isFileURL, !Task.isCancelled else { return false }
        let resolved = url.resolvingSymlinksInPath()
        // Only scan regular files: opening a FIFO (named pipe) or device blocks
        // indefinitely in open(O_RDONLY) and ignores Task cancellation.
        guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            return false
        }
        let ext = resolved.pathExtension.lowercased()
        if ooxmlExtensions.contains(ext) {
            return zipXMLContains(resolved, text: text, entry: isOOXMLTextPart)
        }
        if odfExtensions.contains(ext) {
            return zipXMLContains(resolved, text: text, entry: { $0 == "content.xml" || $0 == "styles.xml" })
        }
        if ext == "pdf" {
            return PDFDocument(url: resolved)?.string.map { contains($0, text) } ?? false
        }
        if ext == "rtf" {
            let options: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: NSAttributedString.DocumentType.rtf]
            if let attributed = try? NSAttributedString(url: resolved, options: options, documentAttributes: nil) {
                return contains(attributed.string, text)
            }
            return false
        }
        let size = (try? resolved.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size <= maxDecodedTextBytes {
            // Avoid .alwaysMapped: truncating a file or dropping a mount during mmap raises SIGBUS.
            guard let data = try? Data(contentsOf: resolved) else { return false }
            return dataContains(data, text: text)
        }
        return streamBytesContain(resolved, patterns: searchableBytePatterns(for: text))
    }

    // MARK: - Recursive search stage

    /// Keeps the files of a recursive search stream whose content contains `text`.
    ///
    /// In a content search the lister's items are only candidates. A cap on them would
    /// leave a large tree partly unsearched, so the caller passes the uncapped stream
    /// and `limit` counts matches. Files are checked `batchSize` at a time, off the
    /// main thread.
    ///
    /// Matching symbolic links arrive after the other matches, and only those whose
    /// target file is not a match itself (see ``withoutLinksToListedFiles(_:canonicalPath:)``);
    /// at most `limit` of them are held back.
    ///
    /// - Parameters:
    ///   - source: The candidates; folders and non-file URLs are dropped.
    ///   - text: The text to find.
    ///   - prefilter: The other criteria of the query (name, extension, size, date);
    ///     applied before a file is read, so excluded files cost no I/O.
    ///   - limit: The number of matches after which the stream ends.
    ///   - batchSize: Files checked concurrently.
    ///   - progress: Per-search counters shared with the directory lister.
    /// - Returns: The matching items in candidate order, matching links last.
    static func matches(
        in source: AsyncThrowingStream<FileItem, Error>,
        text: String,
        prefilter: NaturalSearchFilter,
        limit: Int,
        batchSize: Int = 8,
        progress: SearchProgress? = nil
    ) -> AsyncThrowingStream<FileItem, Error> {
        var cheapCriteria = prefilter
        cheapCriteria.contentText = ""
        // The real lister filters and counts before enqueueing. Other streams
        // still need the same metadata filter before we read a file.
        let fallback = progress?.filtersContentAtSource == true ? nil : NaturalLanguageSearch.predicate(for: cheapCriteria)
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                var found = 0
                var batch: [FileItem] = []
                // Links wait until all files are known: a link listed before
                // its target would vanish again once the target arrives.
                var listed: [FileItem] = []
                var linkHits: [FileItem] = []
                func flush() async {
                    let matches = await matchingFiles(batch, text: text, progress: progress)
                    batch.removeAll(keepingCapacity: true)
                    for hit in matches where found < limit {
                        if hit.kind == .symbolicLink {
                            // More than `limit` links could never be emitted.
                            if linkHits.count < limit { linkHits.append(hit) }
                            continue
                        }
                        continuation.yield(hit)
                        listed.append(hit)
                        found += 1
                    }
                }
                do {
                    for try await item in source {
                        if Task.isCancelled || found >= limit { break }
                        if let fallback {
                            guard !item.isDirectoryLike, item.url.isFileURL, fallback(item) else { continue }
                            progress?.discoveredFile()
                        }
                        batch.append(item)
                        if batch.count >= batchSize {
                            await flush()
                            // The next candidate may be hours away on a network volume.
                            if found >= limit { break }
                        }
                    }
                    if fallback != nil, !Task.isCancelled, found < limit { progress?.finishedDiscovery() }
                    if !batch.isEmpty, !Task.isCancelled, found < limit { await flush() }
                    if !linkHits.isEmpty, !Task.isCancelled {
                        let kept = withoutLinksToListedFiles(listed + linkHits) {
                            $0.url.resolvingSymlinksInPath().path
                        }.filter { $0.kind == .symbolicLink }
                        for link in kept where found < limit && !Task.isCancelled {
                            continuation.yield(link)
                            found += 1
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Removes the symbolic links whose target file is itself one of `hits`.
    ///
    /// A link to a matching file would list the same content twice.
    /// Links to files that are not in `hits` stay: a file elsewhere on the disk, a
    /// hidden file, or one excluded by a name filter.
    ///
    /// - Parameters:
    ///   - hits: The matches of a content search; other items pass.
    ///   - canonicalPath: The symlink-resolved path of an item, `nil` if unknown (the
    ///     item then counts as no duplicate). The function itself does no file-system
    ///     access, so it may run on the main thread with cached paths.
    /// - Returns: `hits` without those links, order unchanged.
    static func withoutLinksToListedFiles(_ hits: [FileItem],
                                          canonicalPath: (FileItem) -> String?) -> [FileItem] {
        let links = hits.filter { $0.kind == .symbolicLink }
        guard !links.isEmpty else { return hits }
        var targets: [FileItem.ID: String] = [:]
        for link in links where targets[link.id] == nil {
            if let path = canonicalPath(link) { targets[link.id] = path }
        }
        guard !targets.isEmpty else { return hits }
        // Only files named like a link target can be one; the others need no lookup.
        let targetNames = Set(targets.values.map { ($0 as NSString).lastPathComponent })
        let listed = Set(hits.lazy
            .filter { $0.kind != .symbolicLink && targetNames.contains($0.url.lastPathComponent) }
            .compactMap(canonicalPath))
        return hits.filter { item in
            guard item.kind == .symbolicLink, let target = targets[item.id] else { return true }
            return !listed.contains(target)
        }
    }

    /// The items whose file contains `text`, checked concurrently; order follows `items`.
    private static func matchingFiles(_ items: [FileItem], text: String, progress: SearchProgress?) async -> [FileItem] {
        let hits = await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, item) in items.enumerated() {
                group.addTask {
                    guard !Task.isCancelled else { return (index, false) }
                    progress?.checkingFile(item.url)
                    let hit = fileContains(item.url, text: text)
                    if !Task.isCancelled { progress?.checkedFile(item.url) }
                    return (index, hit)
                }
            }
            var collected: [Int: Bool] = [:]
            for await (index, hit) in group { collected[index] = hit }
            return collected
        }
        return items.indices.filter { hits[$0] == true }.map { items[$0] }
    }

    // MARK: - Plain text and binary data

    /// Whether raw file data contains `text`, detecting the text encoding.
    ///
    /// Decodes text data (BOM, valid UTF-8, BOM-less UTF-16 by its zero-byte pattern,
    /// otherwise Windows-1252) and compares case-insensitively. Binary data and data
    /// above ``maxDecodedTextBytes`` are scanned byte-wise instead.
    static func dataContains(_ data: Data, text: String) -> Bool {
        if data.count <= maxDecodedTextBytes, let decoded = decodeText(data) {
            if contains(decoded, text) { return true }
            // Text without zero bytes is settled. Data with zero bytes (UTF-16,
            // embedded binary parts) is also scanned byte-wise.
            if !data.contains(0) { return false }
        }
        return bytesContain(data, searchablePatterns: searchableBytePatterns(for: text))
    }

    /// Decodes data that looks like text; `nil` for binary data.
    static func decodeText(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(data: data.dropFirst(3), encoding: .utf8) }
        if data.starts(with: [0xFF, 0xFE]) { return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) }
        if data.starts(with: [0xFE, 0xFF]) { return String(data: data.dropFirst(2), encoding: .utf16BigEndian) }
        if let utf16 = bomlessUTF16Encoding(data) { return String(data: data, encoding: utf16) }
        if data.contains(0) { return nil }   // binary
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1)
    }

    /// Detects BOM-less UTF-16 from zero bytes on every second position in the first 4 KB.
    static func bomlessUTF16Encoding(_ data: Data) -> String.Encoding? {
        let sample = data.prefix(4096)
        guard sample.count >= 8 else { return nil }
        var evenZeros = 0, oddZeros = 0
        for (index, byte) in sample.enumerated() where byte == 0 {
            if index.isMultiple(of: 2) { evenZeros += 1 } else { oddZeros += 1 }
        }
        // Text in UTF-16: one byte of most pairs is zero (≥ 40 % of the pairs), the
        // other position almost never (≤ 5 %). Ratios, so short samples work too.
        let pairs = sample.count / 2
        if oddZeros * 10 >= pairs * 4 && evenZeros * 20 <= pairs { return .utf16LittleEndian }
        if evenZeros * 10 >= pairs * 4 && oddZeros * 20 <= pairs { return .utf16BigEndian }
        return nil
    }

    static func contains(_ haystack: String, _ needle: String) -> Bool {
        haystack.range(of: needle, options: [.caseInsensitive]) != nil
    }

    /// A byte sequence paired with a per-byte mask indicating which positions may
    /// fold ASCII uppercase letters (`A`–`Z`) to lowercase (`a`–`z`).
    ///
    /// For UTF-16LE/BE only the low byte of an ASCII code unit (`0x0041`–`0x005A`,
    /// `0x0061`–`0x007A`) is folded; non-ASCII code units such as `U+4E2D` (`[0x2D, 0x4E]`)
    /// stay exact so `0x4E` never folds to `0x6E` and falsely matches `"-n"`.
    struct SearchableBytePattern: Hashable {
        let bytes: [UInt8]
        let foldASCIIAt: [Bool]
    }

    /// The byte sequences to look for in binary data, with encoding-aware ASCII fold masks.
    static func searchableBytePatterns(for text: String) -> [SearchableBytePattern] {
        let variants = Set([text, text.lowercased(), text.uppercased(), text.capitalized])
        var patterns = Set<SearchableBytePattern>()
        for variant in variants {
            for encoding in [String.Encoding.utf8, .windowsCP1252] {
                if let data = variant.data(using: encoding, allowLossyConversion: false), !data.isEmpty {
                    let raw = [UInt8](data)
                    let mask = raw.map(isASCIILetter)
                    let normalized = zip(raw, mask).map { $1 ? foldASCII($0) : $0 }
                    patterns.insert(SearchableBytePattern(bytes: normalized, foldASCIIAt: mask))
                }
            }
            for (encoding, lowByteOffset) in [(String.Encoding.utf16LittleEndian, 0), (.utf16BigEndian, 1)] {
                if let data = variant.data(using: encoding, allowLossyConversion: false), !data.isEmpty {
                    let raw = [UInt8](data)
                    var mask = [Bool](repeating: false, count: raw.count)
                    var normalized = raw
                    var offset = 0
                    while offset + 1 < raw.count {
                        let lowIndex = offset + lowByteOffset
                        let highIndex = offset + (1 - lowByteOffset)
                        if raw[highIndex] == 0x00 && isASCIILetter(raw[lowIndex]) {
                            mask[lowIndex] = true
                            normalized[lowIndex] = foldASCII(raw[lowIndex])
                        }
                        offset += 2
                    }
                    patterns.insert(SearchableBytePattern(bytes: normalized, foldASCIIAt: mask))
                }
            }
        }
        return Array(patterns)
    }

    /// The byte sequences to look for in binary data.
    ///
    /// They cover the text as typed, lowercased, uppercased and capitalized, each encoded
    /// as UTF-8, UTF-16LE/BE and Windows-1252.
    static func bytePatterns(for text: String) -> [[UInt8]] {
        var patterns = Set<[UInt8]>()
        let variants = Set([text, text.lowercased(), text.uppercased(), text.capitalized])
        for variant in variants {
            for encoding in [String.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian, .windowsCP1252] {
                if let data = variant.data(using: encoding, allowLossyConversion: false), !data.isEmpty {
                    patterns.insert([UInt8](data))
                }
            }
        }
        return Array(patterns)
    }

    /// Whether `data` contains one of `patterns`, comparing ASCII letters case-insensitively.
    static func bytesContain(_ data: Data, patterns: [[UInt8]]) -> Bool {
        let wrapped = patterns.filter { !$0.isEmpty }.map { bytes in
            let mask = bytes.map(isASCIILetter)
            return SearchableBytePattern(bytes: zip(bytes, mask).map { $1 ? foldASCII($0) : $0 }, foldASCIIAt: mask)
        }
        return bytesContain(data, searchablePatterns: wrapped)
    }

    /// Whether `data` contains one of `searchablePatterns`, folding only masked ASCII bytes.
    static func bytesContain(_ data: Data, searchablePatterns: [SearchableBytePattern]) -> Bool {
        let active = searchablePatterns.filter { !$0.bytes.isEmpty }
        guard !active.isEmpty else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            let count = raw.count
            var index = 0
            while index < count {
                if index & 0xFFFFF == 0, Task.isCancelled { return false }   // every 1 MB
                let rawFirst = base[index]
                let foldedFirst = foldASCII(rawFirst)
                for pattern in active where index + pattern.bytes.count <= count {
                    let candidateFirst = pattern.foldASCIIAt[0] ? foldedFirst : rawFirst
                    guard candidateFirst == pattern.bytes[0] else { continue }
                    var offset = 1
                    while offset < pattern.bytes.count {
                        let byte = base[index + offset]
                        let candidate = pattern.foldASCIIAt[offset] ? foldASCII(byte) : byte
                        if candidate != pattern.bytes[offset] { break }
                        offset += 1
                    }
                    if offset == pattern.bytes.count { return true }
                }
                index += 1
            }
            return false
        }
    }

    /// Scans a large file chunk by chunk without memory-mapping, keeping overlap across chunk boundaries.
    private static func streamBytesContain(_ url: URL, patterns: [SearchableBytePattern]) -> Bool {
        let maxLength = patterns.map(\.bytes.count).max() ?? 0
        guard maxLength > 0, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let chunkSize = 4 * 1024 * 1024
        var tail = Data()
        while !Task.isCancelled {
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            let window = tail.isEmpty ? chunk : tail + chunk
            if bytesContain(window, searchablePatterns: patterns) { return true }
            if maxLength > 1 {
                tail = Data(window.suffix(maxLength - 1))
            }
        }
        return false
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    private static func foldASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? byte | 0x20 : byte
    }

    // MARK: - ZIP containers (Office Open XML, OpenDocument)

    /// Whether `path` is an XML part of an OOXML file that holds document text.
    ///
    /// These are the body, headers, footers, notes, comments, spreadsheet strings and
    /// cells, slides and speaker notes.
    static func isOOXMLTextPart(_ path: String) -> Bool {
        guard path.hasSuffix(".xml"), !path.contains("_rels/") else { return false }
        return path.hasPrefix("word/") || path.hasPrefix("xl/sharedStrings")
            || path.hasPrefix("xl/worksheets/") || path.hasPrefix("ppt/slides/")
            || path.hasPrefix("ppt/notesSlides/")
    }

    private static func zipXMLContains(_ url: URL, text: String, entry wanted: (String) -> Bool) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let entries = try? ZipReader.entries(in: data) else { return false }
        for entry in entries where wanted(entry.path) {
            if Task.isCancelled { return false }
            guard let xml = try? ZipReader.extract(entry, from: data, limit: maxZipEntryBytes),
                  let string = String(data: xml, encoding: .utf8) else { continue }
            if contains(plainText(fromXML: string), text) { return true }
        }
        return false
    }

    /// Reduces XML to its text.
    ///
    /// Paragraph, row, cell and line-break tags become a space. All other tags are
    /// removed, so text split across runs joins up again. Entities are decoded.
    static func plainText(fromXML xml: String) -> String {
        var result = ""
        result.reserveCapacity(xml.utf8.count / 2)
        var index = xml.startIndex
        while index < xml.endIndex {
            let char = xml[index]
            if char == "<", let close = xml[index...].firstIndex(of: ">") {
                let tag = xml[xml.index(after: index)..<close]
                if isBreakingTag(tag) { result.append(" ") }
                index = xml.index(after: close)
            } else {
                result.append(char)
                index = xml.index(after: index)
            }
        }
        return decodeEntities(result)
    }

    private static func isBreakingTag(_ tag: Substring) -> Bool {
        var name = tag.hasPrefix("/") ? tag.dropFirst() : tag
        if let end = name.firstIndex(where: { $0 == " " || $0 == "/" || $0 == "\t" }) { name = name[..<end] }
        let local = name.split(separator: ":").last.map(String.init) ?? String(name)
        return ["p", "br", "tab", "c", "row", "si", "tc", "tr", "h", "line-break", "table-cell", "s"].contains(local)
    }

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "&", let semicolon = text[index...].prefix(12).firstIndex(of: ";") {
                let entity = text[text.index(after: index)..<semicolon]
                if let decoded = decodeEntity(entity) {
                    result.append(decoded)
                    index = text.index(after: semicolon)
                    continue
                }
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    private static func decodeEntity(_ entity: Substring) -> Character? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        default:
            guard entity.hasPrefix("#") else { return nil }
            let digits = entity.dropFirst()
            let value = digits.hasPrefix("x") || digits.hasPrefix("X")
                ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
            return value.flatMap(Unicode.Scalar.init).map(Character.init)
        }
    }
}
