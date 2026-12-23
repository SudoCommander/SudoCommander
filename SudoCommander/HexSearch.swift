import Foundation

/// Search in the hex inspector: finds text (UTF-8, UTF-16 LE/BE and Windows-1252,
/// ASCII letters case-insensitive — see ``ContentSearcher/bytePatterns(for:)``) or an
/// exact byte sequence given in hex ("4D 5A", "0x4D5A").
enum HexSearch {

    /// Immutable content handed to a background inspector search.
    struct Source {
        let base: Data
        let edits: [Int: UInt8]

        func matches(query: String, interpretation: Interpretation, limit: Int = 10_000,
                     cancellationCheck: () -> Bool = { Task.isCancelled }) -> [Match] {
            HexSearch.matches(in: self, query: query, interpretation: interpretation, limit: limit,
                              cancellationCheck: cancellationCheck)
        }

        func backgroundMatches(query: String, interpretation: Interpretation) async -> [Match] {
            guard !Task.isCancelled else { return [] }
            let worker = Task.detached(priority: .userInitiated) {
                matches(query: query, interpretation: interpretation)
            }
            return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        }
    }

    /// One match: byte offset and length.
    struct Match: Equatable {
        let offset: Int
        let length: Int
    }

    /// How a query is read.
    enum Interpretation {
        /// Hex notation is bytes (``hexBytes(_:)``), everything else text — for typed queries.
        case auto
        /// Always text — for a term handed over from the panel's content search, which
        /// is a text search: "be" or "42" there are words, not the bytes 0xBE and 0x42.
        case text
    }

    /// The interpretation of the inspector's query: text while it is the term handed
    /// over from the content search (`findText`), else ``Interpretation/auto``.
    static func interpretation(of query: String, handedOver findText: String?) -> Interpretation {
        query == findText ? .text : .auto
    }

    /// The bytes of a hex query, or `nil` if the query is text.
    ///
    /// Hex is either space-separated pairs of hex digits ("4D 5A 90") or a `0x` prefix
    /// followed by an even number of hex digits ("0x4D5A"). Everything else — also a
    /// word like "CAFE" — is searched as text.
    static func hexBytes(_ query: String) -> [UInt8]? {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        var digits: String
        if trimmed.lowercased().hasPrefix("0x") {
            digits = String(trimmed.dropFirst(2)).replacingOccurrences(of: " ", with: "")
        } else {
            let tokens = trimmed.split(separator: " ")
            guard !tokens.isEmpty, tokens.allSatisfy({ $0.count == 2 }) else { return nil }
            digits = tokens.joined()
        }
        guard !digits.isEmpty, digits.count.isMultiple(of: 2),
              digits.allSatisfy(\.isHexDigit) else { return nil }
        var bytes: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    /// All matches of `query` in `data`, in ascending order, non-overlapping.
    ///
    /// - Parameters:
    ///   - data: The file content (may be memory-mapped).
    ///   - query: Text or hex bytes, see ``hexBytes(_:)``.
    ///   - interpretation: ``Interpretation/text`` searches hex notation as text too.
    ///   - limit: Stops after this many matches.
    /// - Returns: The matches; empty for an empty query or when cancelled.
    static func matches(in data: Data, query: String, interpretation: Interpretation = .auto,
                        limit: Int = 10_000) -> [Match] {
        Source(base: data, edits: [:]).matches(query: query, interpretation: interpretation, limit: limit)
    }

    private static func matches(in source: Source, query: String, interpretation: Interpretation,
                                limit: Int, cancellationCheck: () -> Bool) -> [Match] {
        guard limit > 0, !Task.isCancelled else { return [] }
        let hex = interpretation == .auto ? hexBytes(query) : nil
        let patterns: [ContentSearcher.SearchableBytePattern]
        if let hex {
            patterns = [ContentSearcher.SearchableBytePattern(
                bytes: hex, foldASCIIAt: [Bool](repeating: false, count: hex.count))]
        } else {
            guard !query.isEmpty else { return [] }
            patterns = ContentSearcher.searchableBytePatterns(for: query)
                .sorted { $0.bytes.count > $1.bytes.count }
        }
        let offsets = source.edits.keys.sorted()
        return source.base.withUnsafeBytes { raw -> [Match] in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = raw.count
            var result: [Match] = []
            var index = 0, edit = 0, untilCheck = 0
            while index < count, result.count < limit {
                if shouldStop(&untilCheck, cancellationCheck) { return [] }
                while edit < offsets.count, offsets[edit] < index { edit += 1 }
                let nextEdit = edit < offsets.count ? offsets[edit] : Int.max
                guard let matched = matchLength(in: bytes, index: index, edits: source.edits,
                                               nextEdit: nextEdit, patterns: patterns,
                                               untilCheck: &untilCheck, cancellationCheck: cancellationCheck) else { return [] }
                if matched > 0 {
                    result.append(Match(offset: index, length: matched))
                    index += matched
                } else {
                    index += 1
                }
            }
            return result
        }
    }

    // Zero means no match at this position; nil means the search was cancelled.
    private static func matchLength(in bytes: UnsafeBufferPointer<UInt8>, index: Int, edits: [Int: UInt8],
                                    nextEdit: Int, patterns: [ContentSearcher.SearchableBytePattern],
                                    untilCheck: inout Int, cancellationCheck: () -> Bool) -> Int? {
        let first = nextEdit == index ? edits[index] ?? bytes[index] : bytes[index]
        for pattern in patterns where pattern.bytes.count <= bytes.count - index {
            guard (pattern.foldASCIIAt[0] ? fold(first) : first) == pattern.bytes[0] else { continue }
            // A candidate outside all pending edits reads the original mapping directly.
            let touchesEdit = nextEdit - index < pattern.bytes.count
            var offset = 1
            while offset < pattern.bytes.count {
                if shouldStop(&untilCheck, cancellationCheck) { return nil }
                let position = index + offset
                let byte = touchesEdit ? edits[position] ?? bytes[position] : bytes[position]
                guard (pattern.foldASCIIAt[offset] ? fold(byte) : byte) == pattern.bytes[offset] else { break }
                offset += 1
            }
            if offset == pattern.bytes.count { return offset }
        }
        return 0
    }

    // Share a comparison budget across all candidates, including near-misses.
    // Bounding only the starting offsets can leave a cancelled worker busy.
    private static func shouldStop(_ budget: inout Int, _ cancelled: () -> Bool) -> Bool {
        if budget == 0 {
            budget = 32_768
            if cancelled() { return true }
        }
        budget -= 1
        return false
    }

    private static func fold(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? byte | 0x20 : byte
    }
}
