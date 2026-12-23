import Foundation
import CryptoKit

/// Status of an item in the Norton-Commander-style directory comparison.
///
/// Each listed item gets one status except "..". Ambiguous names have no
/// matched counterpart; no file is credited with another file's hash.
///
/// Quick mode compares the kind and the size. It ignores the modification date:
/// a copy made without its dates (a plain `cp`, many other tools) gets a new
/// date, and equal files would then show as different. Deep mode also compares
/// the content of regular files (SHA-256). Folders and packages have no size
/// (`FileItem.size` is `nil`), so two folders of the same name count as
/// identical, in deep mode too.
///
/// This applies to the panel comparison only. The folder merge and the quick
/// mode of the directory sync do compare the date, with a two-second
/// tolerance (`UnchangedFileCheck`, ADR 0019): they copy, and a file changed
/// at the same size must not be left out.
enum CompareStatus: Equatable, Sendable {
    /// Both sides count as equal.
    ///
    /// Quick mode: same kind and size. Deep mode: also the same SHA-256 for a
    /// pair of regular files; other pairs keep their quick status.
    case identical
    /// Exists only in this panel — no counterpart on the other side.
    case onlyHere
    /// Exists in both panels but differs: in kind, in size or (deep mode) in SHA-256.
    case differentContent
    /// A counterpart exists but could not be checked. Mark it without selecting it for F5/F6.
    case unverified

    /// Only a confirmed difference becomes an automatic copy/move selection.
    var isDifference: Bool { self == .onlyHere || self == .differentContent }
    /// An unreadable pair has a warning marker but is not a confirmed difference.
    var needsMarker: Bool { self != .identical }

    var markerDescription: String {
        switch self {
        case .onlyHere: return String(localized: "Only in this panel")
        case .differentContent: return String(localized: "Different on the two sides")
        case .unverified: return String(localized: "Could not verify this pair; not selected for copying")
        case .identical: return ""
        }
    }
}

/// Modes of the ``DirectoryComparator``.
///
/// Quick uses only the `FileItem` values already listed and is instant. Deep also
/// reads same-size regular files and compares their SHA-256.
enum CompareMode: Equatable, Sendable {
    case quick
    case deep
}

/// Aggregated counters for the status-bar message after the comparison.
struct CompareSummary: Equatable, Sendable {
    let onlyLeftCount: Int
    let onlyRightCount: Int
    let differentCount: Int
    let identicalCount: Int
    var unverifiedCount = 0
    /// Subsets of the matches. Only regular files can match by verified content.
    var folderMatchCount = 0
    var contentMatchCount = 0

    var hasAnyDifference: Bool {
        onlyLeftCount > 0 || onlyRightCount > 0 || differentCount > 0
    }

    /// Keep a metadata match distinct from checking file contents or descending into a folder.
    var localizedSummary: String {
        var parts: [String] = []
        if onlyLeftCount > 0 {
            parts.append(String(localized: "\(onlyLeftCount) only on left"))
        }
        if onlyRightCount > 0 {
            parts.append(String(localized: "\(onlyRightCount) only on right"))
        }
        if differentCount > 0 {
            parts.append(String(localized: "\(differentCount) different"))
        }
        let metadataMatches = identicalCount - folderMatchCount - contentMatchCount
        if metadataMatches > 0 {
            parts.append(String(localized: "\(metadataMatches) matches by name and size"))
        }
        if contentMatchCount > 0 {
            parts.append(String(localized: "\(contentMatchCount) files with matching content"))
        }
        if folderMatchCount > 0 {
            parts.append(String(localized: "\(folderMatchCount) folders matched by name only"))
        }
        if unverifiedCount > 0 { parts.append(String(localized: "\(unverifiedCount) not verified")) }
        if parts.isEmpty {
            return String(localized: "Compared · no items")
        }
        return String(localized: "Compared · \(parts.joined(separator: " · "))")
    }
}

/// The result of a comparison: the status of each item on both sides, the summary and the mode.
struct CompareResult: Equatable, Sendable {
    let leftStatus: [FileItem.ID: CompareStatus]
    let rightStatus: [FileItem.ID: CompareStatus]
    let summary: CompareSummary
    let mode: CompareMode
}

/// Compares the top-level contents of two directories.
///
/// Works on the ``FileItem`` lists from the ``DirectoryLister``. A pair of
/// subfolders is not entered and keeps its quick status (see ``CompareStatus``).
/// Deep mode hashes pairs of regular files only: hashing whole folder trees does
/// not fit a top-level comparison.
final class DirectoryComparator {
    typealias FileHash = @Sendable (URL) async throws -> Data
    private let hashFile: FileHash

    init(hashFile: @escaping FileHash) { self.hashFile = hashFile }
    convenience init() { self.init(hashFile: { try await Self.sha256(of: $0) }) }
    /// Read chunk size for SHA-256: 1 MB balances throughput and cancellation latency.
    private static let hashChunkSize = 1024 * 1024

    // MARK: - Quick

    typealias Folders = (left: URL, right: URL)

    private struct Pairing {
        var rightByLeft: [Int: Int] = [:]
        var unknownLeft = Set<Int>()
        var unknownRight = Set<Int>()
        var extraRightWarnings = 0
    }

    /// A mixed or unknown destination may address an unmatched spelling through
    /// a name already in use. Such a group is a warning, never a copy selection.
    private static func pairing(_ left: [FileItem], _ right: [FileItem], folders: Folders?) -> Pairing {
        var plan = Pairing()
        let lhs = Dictionary(grouping: left.indices, by: { Data(left[$0].name.utf8) })
        let rhs = Dictionary(grouping: right.indices, by: { Data(right[$0].name.utf8) })
        var exactRight = Set<Int>()
        for (name, indices) in lhs where indices.count == 1 {
            guard let matches = rhs[name], matches.count == 1 else { continue }
            plan.rightByLeft[indices[0]] = matches[0]
            exactRight.insert(matches[0])
        }
        if plan.rightByLeft.count == left.count && exactRight.count == right.count { return plan }
        func sensitive(_ root: URL?) -> Bool? {
            guard let root, root.isFileURL else { return nil }
            return VolumeNameRules.caseSensitive(at: root.resolvingSymlinksInPath())
        }
        lazy var leftRule = sensitive(folders?.left ?? left.first?.url.deletingLastPathComponent())
        lazy var rightRule = sensitive(folders?.right ?? right.first?.url.deletingLastPathComponent())
        let leftGroups = Dictionary(grouping: left.indices, by: { VolumeNameRules.folded(left[$0].name) })
        let rightGroups = Dictionary(grouping: right.indices, by: { VolumeNameRules.folded(right[$0].name) })
        for key in Set(leftGroups.keys).union(rightGroups.keys) {
            let li = leftGroups[key] ?? [], ri = rightGroups[key] ?? []
            guard li.count + ri.count > 1,
                  li.contains(where: { plan.rightByLeft[$0] == nil }) || ri.contains(where: { !exactRight.contains($0) }) else { continue }
            let spellings = Set(li.map { Data(left[$0].name.utf8) } + ri.map { Data(right[$0].name.utf8) })
            guard spellings.count > 1, !(leftRule == true && rightRule == true) else { continue }
            if leftRule == false, rightRule == false, li.count == 1, ri.count == 1 {
                plan.rightByLeft[li[0]] = ri[0]
            } else {
                plan.unknownLeft.formUnion(li)
                plan.unknownRight.formUnion(ri)
                plan.extraRightWarnings += max(0, ri.count - li.count)
            }
        }
        return plan
    }

    /// Compares pairs by kind and size (and stored targets for local links).
    /// Exact names take precedence. A folded match must be one-to-one and
    /// both local folders must be known to ignore case.
    ///
    /// - Parameters:
    ///   - left: The items of the left panel.
    ///   - right: The items of the right panel.
    ///   - folders: The listed folders, also when a panel contains no real entry.
    /// - Returns: The status of every item on both sides plus the summary, with mode `.quick`.
    func compareQuick(left: [FileItem], right: [FileItem], folders: Folders? = nil) -> CompareResult {
        quickAssessment(left: left, right: right, folders: folders, prepareHashes: false).result
    }

    private func quickAssessment(left: [FileItem], right: [FileItem], folders: Folders?, prepareHashes: Bool)
        -> (result: CompareResult, hashPairs: [(FileItem, FileItem)], extraWarnings: Int) {
        let leftItems = left.filter { !$0.isParentEntry }
        let rightItems = right.filter { !$0.isParentEntry }
        let pairs = Self.pairing(leftItems, rightItems, folders: folders)

        var leftStatus: [FileItem.ID: CompareStatus] = [:], rightStatus: [FileItem.ID: CompareStatus] = [:]
        var hashPairs: [(FileItem, FileItem)] = []
        var folderMatches = 0
        for (index, item) in rightItems.enumerated() { rightStatus[item.id] = pairs.unknownRight.contains(index) ? .unverified : .onlyHere }
        for (index, item) in leftItems.enumerated() {
            if pairs.unknownLeft.contains(index) { leftStatus[item.id] = .unverified; continue }
            guard let mateIndex = pairs.rightByLeft[index] else { leftStatus[item.id] = .onlyHere; continue }
            let mate = rightItems[mateIndex]
            var status = Self.quickPair(item, mate)
            if status == .identical, item.kind == .directory || item.kind == .package { folderMatches += 1 }
            if prepareHashes, status == .identical, item.kind == .regularFile {
                if item.url.isFileURL && mate.url.isFileURL { hashPairs.append((item, mate)) } else { status = .unverified }
            }
            leftStatus[item.id] = status
            rightStatus[mate.id] = status
        }
        return (CompareResult(
            leftStatus: leftStatus,
            rightStatus: rightStatus,
            summary: Self.summarize(left: leftStatus, right: rightStatus, extraWarnings: pairs.extraRightWarnings,
                                    folderMatches: folderMatches),
            mode: .quick
        ), hashPairs, pairs.extraRightWarnings)
    }

    /// Compares one pair in quick mode: by kind, then by size.
    ///
    /// The modification date is ignored on purpose (see ``CompareStatus``).
    private static func quickPair(_ a: FileItem, _ b: FileItem) -> CompareStatus {
        // Different kind (file vs. directory vs. symlink) → ALWAYS
        // different, no matter which size happens to match.
        if a.kind != b.kind {
            return .differentContent
        }
        if a.kind == .symbolicLink, a.url.isFileURL, b.url.isFileURL {
            guard let lhs = try? POSIXFileSystem.linkTargetBytes(at: a.url),
                  let rhs = try? POSIXFileSystem.linkTargetBytes(at: b.url) else { return .unverified }
            return lhs == rhs ? .identical : .differentContent
        }
        return a.size == b.size ? .identical : .differentContent
    }

    // MARK: - Deep

    /// Compares two listings by content: equal-size regular-file pairs are verified by SHA-256.
    ///
    /// First runs `compareQuick`, then hashes every pair of regular files whose
    /// quick status is `.identical`. Each such pair becomes `.identical` (equal
    /// bytes) or `.differentContent`.
    ///
    /// Folder pairs keep their quick status: hashing whole trees does not fit a
    /// top-level comparison. To compare a folder's content, open it in both panels
    /// and compare again with content verification (`⇧⌘\`).
    ///
    /// `progress` runs on the MainActor so a UI banner can re-render. Cancelling
    /// the task stops the hashing at the next 1 MB chunk.
    ///
    /// - Parameters:
    ///   - left: The items of the left panel.
    ///   - right: The items of the right panel.
    ///   - folders: The listed folders, also when a panel contains no real entry.
    ///   - progress: Optional callback with the 1-based index of the pair being hashed and the pair count.
    /// - Returns: The status of every item on both sides plus the summary, with mode `.deep`.
    /// - Throws: `CancellationError` when cancelled. A pair that cannot be read
    ///   is marked unverified, without discarding already verified pairs.
    func compareDeep(
        left: [FileItem],
        right: [FileItem],
        folders: Folders? = nil,
        progress: (@MainActor @Sendable (_ done: Int, _ total: Int) -> Void)? = nil
    ) async throws -> CompareResult {
        try Task.checkCancellation()
        let (quick, candidates, extraWarnings) = quickAssessment(left: left, right: right, folders: folders, prepareHashes: true)

        var leftStatus = quick.leftStatus
        var rightStatus = quick.rightStatus
        let total = candidates.count
        var contentMatches = 0

        for (index, pair) in candidates.enumerated() {
            try Task.checkCancellation()
            await progress?(index + 1, total)

            let status: CompareStatus
            do {
                let leftHash = try await hashFile(pair.0.url)
                try Task.checkCancellation()
                let rightHash = try await hashFile(pair.1.url)
                status = leftHash == rightHash ? .identical : .differentContent
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                status = .unverified
            }
            leftStatus[pair.0.id] = status
            rightStatus[pair.1.id] = status
            if status == .identical { contentMatches += 1 }
        }
        try Task.checkCancellation()
        return CompareResult(
            leftStatus: leftStatus,
            rightStatus: rightStatus,
            summary: Self.summarize(left: leftStatus, right: rightStatus, extraWarnings: extraWarnings,
                                    folderMatches: quick.summary.folderMatchCount, contentMatches: contentMatches),
            mode: .deep
        )
    }

    /// Hashes a file chunk by chunk in a detached task, with constant memory.
    ///
    /// A detached task does not inherit the caller's cancellation, so
    /// `withTaskCancellationHandler` forwards it. When the `compareDeep` task is
    /// cancelled (Esc), the hash task stops at its next 1 MB chunk. Without this
    /// bridge, hashing a large file would go on in the background for minutes.
    ///
    /// Known limitation: a file that another program changes during hashing gets
    /// an undefined hash. That is acceptable for a file manager; an integrity check
    /// needs a snapshot of the file.
    ///
    /// - Throws: `CancellationError` when the task is cancelled; the error from
    ///   `FileHandle(forReadingFrom:)` if the file cannot be opened; the read error.
    private static func sha256(of url: URL) async throws -> Data {
        let task = Task.detached(priority: .userInitiated) { () throws -> Data in
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try sha256(reading: handle)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// SHA-256 of everything `handle` delivers from its current offset, read chunk by chunk.
    ///
    /// Uses the throwing `read(upToCount:)`: the legacy `readData(ofLength:)` raises an
    /// Objective-C exception on a read error (unplugged drive, dropped SMB connection),
    /// which no Swift `catch` stops, so the app would crash instead of reporting the error.
    ///
    /// - Throws: `CancellationError` when the task is cancelled; the read error.
    static func sha256(reading handle: FileHandle) throws -> Data {
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: hashChunkSize), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }

    // MARK: - Summary

    /// Tallies the statuses of both sides into a summary, for quick and deep mode alike.
    private static func summarize(
        left: [FileItem.ID: CompareStatus],
        right: [FileItem.ID: CompareStatus],
        extraWarnings: Int,
        folderMatches: Int,
        contentMatches: Int = 0
    ) -> CompareSummary {
        var onlyLeft = 0
        var onlyRight = 0
        var different = 0
        var identical = 0
        var unverified = extraWarnings
        for status in left.values {
            switch status {
            case .onlyHere: onlyLeft += 1
            case .identical: identical += 1
            case .differentContent: different += 1
            case .unverified: unverified += 1
            }
        }
        // identical / differentContent were already counted as a pair for left.
        // On the right we only need to count the `.onlyHere` items separately
        // (the ones that don't exist in left).
        for status in right.values where status == .onlyHere {
            onlyRight += 1
        }
        return CompareSummary(
            onlyLeftCount: onlyLeft,
            onlyRightCount: onlyRight,
            differentCount: different,
            identicalCount: identical,
            unverifiedCount: unverified,
            folderMatchCount: folderMatches,
            contentMatchCount: contentMatches
        )
    }
}
