import Foundation
import CryptoKit

// MARK: - Plan model

/// A planned synchronization action for exactly one relative path.
///
/// `id == relativePath` — per path there is at most one action in the plan.
struct SyncEntry: Identifiable, Equatable {
    /// What an entry is on one side, read without following a final symlink.
    enum Kind: Equatable { case file, directory, symlink, special }

    /// What the executor does with the entry.
    enum Action: Equatable {
        /// Exists only on the source side and is copied to the other side.
        case copyNew
        /// One way: exists on both sides but differs, and the source replaces the destination.
        ///
        /// The difference is the content, the kind ("Type differs") or only the case
        /// of the name. A case-only difference is planned even with equal content, so
        /// the destination adopts the source spelling.
        case replace
        /// Exists only in the destination and moves to the Trash (mirroring, one way only).
        case deleteExtra
        /// Two ways: exists on both sides but differs.
        ///
        /// A pair that differs only in the case of its name is no conflict: with
        /// the same content it counts as identical.
        /// Nothing is resolved automatically: the user chooses → / ← / skip per
        /// entry (default: skip).
        case conflict
    }

    let relativePath: String
    let action: Action
    var isDirectory: Bool
    /// Bytes to copy (file size or aggregated tree size);
    /// 0 for `deleteExtra`.
    var byteCount: Int64
    /// Short localized note for the table, e.g. "Type differs".
    let detail: String
    var isSelected: Bool
    /// Both sides are captured before the user chooses the direction of a conflict.
    let leftItem: SyncItemRevision?
    let rightItem: SyncItemRevision?
    var leftKind: Kind? { leftItem?.metadata.kind }
    var rightKind: Kind? { rightItem?.metadata.kind }
    var parents: SyncParentPair?
    /// The direction this entry is applied in.
    ///
    /// One way, it is the dialog's direction. Two ways, it is set per entry: a
    /// `copyNew` goes toward the side that lacks the entry, a `conflict` the way
    /// the user chose.
    var direction: SyncDirection = .leftToRight

    /// Captured by the planner, retained when the UI filters or changes directions.
    var rootSnapshot: SyncRootSnapshot?

    /// Per-side byte counts for two-way conflicts, so switching `direction` updates `byteCount`.
    var leftByteCount: Int64?
    var rightByteCount: Int64?

    var id: String { relativePath }
}

extension SyncEntry {
    /// The kind the scan saw at the entry's current source.
    var scannedSourceKind: Kind? { direction == .leftToRight ? leftKind : rightKind }

    /// The kind the scan saw at the entry's current destination; the executor
    /// checks it again before it moves aside or trashes anything there.
    var scannedDestinationKind: Kind? { direction == .leftToRight ? rightKind : leftKind }

    /// Whether applying the entry in its current direction puts a file or link
    /// where the destination has a folder, removing the folder with its contents.
    ///
    /// The planner leaves such an entry deselected and "All" skips it (folder
    /// protection, METHODOLOGY §8.2); the user can still select it on its own
    /// (ARCHITECTURE invariant 4).
    var replacesDestinationFolder: Bool {
        guard action == .replace || action == .conflict else { return false }
        return scannedDestinationKind == .directory && scannedSourceKind != .directory
    }
}

/// Result of the comparison scan.
///
/// `readWarnings` lists what the scan excluded completely: subtrees it could not
/// read, pairs whose comparison failed, and entries that are or contain a special
/// file. No action is derived from an excluded area. Otherwise the
/// counterpart of a skipped source entry would look like "only in destination"
/// and thus deletable.
struct SyncPlan: Equatable {
    var entries: [SyncEntry]
    let identicalCount: Int
    let readWarnings: [String]
    /// Shared folders not entered because subdirectories were off; for the summary only.
    let skippedDirectoryCount: Int
}

/// Result of the execution.
///
/// Errors do not abort the run; they are collected per entry, as in
/// `FileOperationBatchError`. `failures` also holds notes for entries that were
/// applied and count in `doneCount`: a lock or access rule that could not be
/// restored, or an old version that stayed beside the new one.
struct SyncRunResult: Equatable {
    let doneCount: Int
    let failures: [(path: String, message: String)]
    var wasCancelled = false

    /// Cancellation is not a successful finish, even if every completed entry was good.
    var completionHeading: String {
        if wasCancelled {
            return doneCount == 0 ? Self.cancelledBeforeFirst : String(localized: "Cancelled — entries already synchronized remain in place.")
        }
        if failures.isEmpty { return String(localized: "Synchronization complete") }
        return String(localized: "Completed with \(failures.count) error(s)")
    }

    static var cancelledBeforeFirst: String { String(localized: "Cancelled — no entries were fully synchronized.") }

    /// One line of the failure list.
    struct FailureRow: Identifiable, Equatable {
        let id: Int
        let path: String
        let message: String
    }

    /// The failures as rows of a list.
    ///
    /// A row is identified by its position, not by its path: one entry can
    /// have several lines, such as a kept incomplete copy and the error itself.
    /// With the path as identity a list shows only one of them reliably.
    var failureRows: [FailureRow] {
        failures.enumerated().map { FailureRow(id: $0.offset, path: $0.element.path, message: $0.element.message) }
    }

    static func == (lhs: SyncRunResult, rhs: SyncRunResult) -> Bool {
        lhs.doneCount == rhs.doneCount
            && lhs.wasCancelled == rhs.wasCancelled
            && lhs.failures.map(\.path) == rhs.failures.map(\.path)
            && lhs.failures.map(\.message) == rhs.failures.map(\.message)
    }
}

/// Comparison mode of the sync scan.
///
/// `quick` compares kind, size and modification date: a same-size file pair counts
/// as identical only if the dates lie at most two seconds apart
/// (``UnchangedFileCheck``, ADR 0019). The panel comparison ignores the date (see
/// ``CompareStatus``), but a sync copies, and a file changed at the same size must
/// not be left out. `deep` decides same-size file pairs by SHA-256 alone: equal
/// bytes are identical, whatever the dates say.
enum SyncCompareMode: Equatable, Sendable {
    case quick
    case deep
}

/// Sync direction in panel terms.
///
/// The dialog uses the terms of the dual-pane layout (left/right), not
/// source/target.
enum SyncDirection: Equatable, Sendable {
    case leftToRight
    case rightToLeft

    var opposite: SyncDirection {
        self == .leftToRight ? .rightToLeft : .leftToRight
    }
}

/// Scope of the sync: one direction or both directions.
///
/// One way, the source wins: missing entries are copied, differing ones are
/// replaced, and destination-only entries can be deleted (mirroring). Two ways,
/// the sync is additive: a missing entry is copied to the side that lacks it, a
/// difference becomes a conflict for the user (→ / ← / skip), and nothing is
/// deleted. There is deliberately no date-based resolution: a differing
/// modification date shows that a file changed, not which version the user wants
/// to keep.
enum SyncScope: Equatable, Sendable {
    case oneWay(SyncDirection)
    case both
}

// MARK: - Guards

/// Validates a folder pair before the sync dialog opens and again before the sync runs.
///
/// A separate, testable unit: `AppViewModel` calls it before opening the dialog,
/// `DirectorySynchronizer.execute` before running.
enum SyncGuard {
    /// Rejects folder pairs that are identical or nested within each other.
    ///
    /// - Returns: A localized error message, or `nil` if the pair is ok.
    ///
    /// Hardenings:
    /// - Symlinks are resolved (`/tmp` → `/private/tmp`); otherwise a link alias
    ///   could bypass the self-copy protection.
    /// - Identity is also checked via `fileResourceIdentifier`, which catches case
    ///   variants and hard-link aliases of the same folder.
    /// - Paths and prefixes are compared case-insensitively: macOS volumes are
    ///   case-insensitive by default, and `/FOO/bar` inside `/foo` would otherwise
    ///   be a recursive self-copy. On the rare case-sensitive volumes this is
    ///   deliberately too strict; rejecting is better than risking data.
    static func validate(source: URL, destination: URL) -> String? {
        let src = source.resolvingSymlinksInPath().standardizedFileURL
        let dst = destination.resolvingSymlinksInPath().standardizedFileURL

        let srcID = try? src.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let dstID = try? dst.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        if let srcID, let dstID, srcID.isEqual(dstID) {
            return String(localized: "Both panels show the same folder — nothing to synchronize.")
        }

        let srcPath = src.path.lowercased()
        let dstPath = dst.path.lowercased()
        if srcPath == dstPath {
            return String(localized: "Both panels show the same folder — nothing to synchronize.")
        }
        // Root-safe prefix: "/" + "/" would be "//", which never prefixes
        // anything — a panel showing / would slip past the nesting guard.
        let srcPrefix = srcPath == "/" ? "/" : srcPath + "/"
        let dstPrefix = dstPath == "/" ? "/" : dstPath + "/"
        if dstPath.hasPrefix(srcPrefix) || srcPath.hasPrefix(dstPrefix) {
            return String(localized: "Source and destination are nested within each other — synchronizing is not possible.")
        }
        return nil
    }
}

/// Identity of both sync roots at scan time.
///
/// A preview is bound to the folders actually scanned, not just their names.
/// Resolve existing root aliases once, then also compare device/inode so a
/// replacement directory at the same path cannot inherit an old plan.
struct SyncRootSnapshot: Equatable {
    /// Resolved URL plus device and inode number of one root folder.
    struct Identity: Equatable {
        let url: URL
        let device: UInt64
        let inode: UInt64

        /// Captures the identity of a local folder, with symlinks resolved.
        ///
        /// - Throws: `CocoaError(.fileReadUnsupportedScheme)` for a non-file URL;
        ///   the error from `FileManager.attributesOfItem(atPath:)` if the folder
        ///   cannot be read; `CocoaError(.fileReadUnknown)` if it is not a directory
        ///   or has no device/inode number.
        init(_ root: URL) throws {
            guard root.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
            url = root.resolvingSymlinksInPath().standardizedFileURL
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber else {
                throw CocoaError(.fileReadUnknown)
            }
            self.device = device.uint64Value
            self.inode = inode.uint64Value
        }
    }

    let left: Identity
    let right: Identity

    /// Captures the identities of both panel roots.
    ///
    /// - Throws: The error of `Identity.init(_:)` for the first root that cannot be captured.
    init(left: URL, right: URL) throws {
        self.left = try Identity(left)
        self.right = try Identity(right)
    }

    /// Checks that both roots still resolve to the same folders as at scan time.
    ///
    /// - Throws: `FileOperationError` if a root has been replaced, moved or removed,
    ///   or can no longer be read.
    func validate(left: URL, right: URL) throws {
        guard (try? Self(left: left, right: right)) == self else {
            let folders = "\(left.lastPathComponent) ↔ \(right.lastPathComponent)"
            throw FileOperationError(message: String(localized:
                "Folder changed since comparison: \(folders). Compare again before synchronizing."))
        }
    }
}

// MARK: - Planner + Executor

/// Recursive directory synchronizer: builds a plan from both trees and
/// executes it.
///
/// ``SyncScope`` describes what one-way and two-way runs do.
///
/// Symlinks are not followed: they are compared as entries of their own, by their
/// link target, and copied as links. This prevents endless recursion over link
/// cycles and copies that grow without bound.
///
/// Name matching ignores case, as the default macOS volumes do. A name that
/// differs only in case is planned as one entry, never as a copyNew + deleteExtra
/// pair: on case-insensitive APFS such a pair would collide, and the deletion
/// would cost the destination file. One way, the entry is a replace that adopts
/// the source spelling. Two ways, there is no spelling to adopt: a pair with the
/// same content counts as identical, and one with different content is a
/// conflict that either direction settles.
///
/// If one of the two folders lies on a case-sensitive volume, a pair that
/// differs only in case is left out and listed as a warning. The executor
/// addresses both sides by one relative path, which finds only one spelling
/// there.
enum DirectorySynchronizer {
    /// Filesystem boundary for this executor's hidden staging entry.
    struct StagingIO {
        var copy: (URL, URL) throws -> Void = DirectorySynchronizer.copyLeavingOwnArtifactsOut
        var remove: (URL) -> String? = DirectorySynchronizer.removeStagedCopy
    }
    /// Read chunk size for SHA-256 in deep mode: 1 MB balances throughput and
    /// cancellation latency, as in `DirectoryComparator`.
    private static let hashChunkSize = 1024 * 1024

    // MARK: Scan

    private struct Node {
        let url: URL
        let revision: SyncItemRevision
        var kind: SyncEntry.Kind { revision.metadata.kind }
        var size: Int64 { revision.metadata.size }
        var modificationDate: Date? { revision.metadata.modificationDate }
    }

    /// Take type, size, date and preview identity from the same lstat result.
    /// Include hidden entries and never follow a final link.
    private static func list(_ dir: URL) throws -> [String: Node] {
        let urls = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        var result: [String: Node] = [:]
        for url in urls where !isOwnArtifact(named: url.lastPathComponent) {
            try Task.checkCancellation()
            result[url.lastPathComponent] = Node(url: url, revision: try SyncItemRevision(at: url))
        }
        return result
    }

    /// Hex digits of the token in the executor's sibling names (`.sync-tmp-1A2B3C4D-name`).
    private static let siblingTokenLength = 8

    /// Whether `name` is one of SudoCommander's own staging or backup entries.
    ///
    /// A crash, or a volume whose Trash refuses (SMB, NFS), leaves them next to
    /// the user's files; a kept backup is named in the failure list. The scan
    /// skips them on both sides. Otherwise a kept backup would be copied to the
    /// other side or, when mirroring, offered for deletion.
    /// - `.sync-tmp-` and `.sync-backup-` with the token and a `-`: this
    ///   executor's siblings (`sibling(of:prefix:)`). The token keeps a user's
    ///   own `.sync-backup-notes.txt` in the sync.
    /// - `.sudocommander-`: the copy engine's in-progress siblings, the Trash
    ///   staging folder, and archive and remote transaction leftovers.
    static func isOwnArtifact(named name: String) -> Bool {
        if name.hasPrefix(".sudocommander-") { return true }
        guard let prefix = [".sync-tmp-", ".sync-backup-"].first(where: { name.hasPrefix($0) }) else { return false }
        let token = name.dropFirst(prefix.count).prefix(siblingTokenLength + 1)
        return token.count == siblingTokenLength + 1 && token.last == "-"
            && token.dropLast().allSatisfy(\.isHexDigit)
    }

    private static func rejectSpecialFile(_ node: Node) throws {
        if node.kind == .special {
            throw FileOperationError(message: String(localized:
                "Special file “\(node.url.lastPathComponent)” is excluded from synchronization."))
        }
    }

    /// Reading an existing folder before deleting it does not map its names to another volume.
    /// Copying a whole folder does, including when the destination rule is unknown.
    private enum TreePurpose {
        case inspect
        case copy(targetSensitive: Bool?)
    }

    /// Capture the contents of a whole folder in the same pass that counts its bytes.
    ///
    /// Links count 0 and are not followed. A special file anywhere in the tree fails
    /// the whole subtree, which then ends in the warnings.
    ///
    /// - Throws: `CancellationError` when the task is cancelled; `FileOperationError`
    ///   for a special file in the tree; the read error of a folder in it.
    private static func inspect(_ item: Node, for purpose: TreePurpose = .inspect) throws -> (bytes: Int64, revision: SyncItemRevision) {
        try rejectSpecialFile(item)
        guard item.kind == .directory else { return (item.kind == .file ? item.size : 0, item.revision) }
        let root = item.url
        var revision = item.revision
        var total: Int64 = 0
        try Task.checkCancellation()
        let nodes = try list(root)
        if case let .copy(sensitive) = purpose, sensitive != true {
            let collisions = VolumeNameRules.collisions(Array(nodes.keys), caseSensitive: sensitive)
            if !collisions.isEmpty {
                let messages = collisions.map(VolumeNameRules.collisionMessage).joined(separator: "\n")
                throw FileOperationError(message: "\(root.lastPathComponent): \(messages)")
            }
        }
        for (name, node) in nodes {
            try Task.checkCancellation()
            let child = try inspect(node, for: purpose)
            revision.children[name] = child.revision
            total += child.bytes
        }
        return (total, revision)
    }

    /// Returns the `copyNew` entry for a node, with the aggregated size of a folder.
    ///
    /// - Throws: `FileOperationError` for a special file; the errors of
    ///   `inspect(_:for:)` for a folder.
    private static func copyNewEntry(
        for node: Node,
        at rel: String,
        direction: SyncDirection,
        targetSensitive: Bool?
    ) throws -> SyncEntry {
        let item = try inspect(node, for: .copy(targetSensitive: targetSensitive))
        let fromLeft = direction == .leftToRight
        return SyncEntry(
            relativePath: rel,
            action: .copyNew,
            isDirectory: node.kind == .directory,
            byteCount: item.bytes,
            detail: node.kind == .directory
                ? String(localized: "new folder")
                : String(localized: "new"),
            isSelected: true,
            leftItem: fromLeft ? item.revision : nil,
            rightItem: fromLeft ? nil : item.revision,
            direction: direction
        )
    }

    /// Compares one pair and returns the planned entry, or `nil` if the pair is identical.
    ///
    /// The caller recurses into a pair of folders. One way, a difference becomes a
    /// `replace`; two ways (`asConflict`), a deselected `conflict`. A replace starts
    /// deselected when it would remove a destination folder or overwrite a newer
    /// destination file (ADR 0020).
    ///
    /// - Throws: `FileOperationError` for a special file; `CancellationError` when
    ///   the task is cancelled; the read or hash error of the pair or of a folder tree.
    private static func comparePair(
        source srcNode: Node,
        target dstNode: Node,
        rel: String,
        caseOnlyMateName: String?,
        naming: (source: Bool?, target: Bool?),
        mode: SyncCompareMode,
        asConflict: Bool,
        direction: SyncDirection,
        progressNote: (@MainActor @Sendable (String) -> Void)?
    ) async throws -> SyncEntry? {
        try rejectSpecialFile(srcNode)
        try rejectSpecialFile(dstNode)
        let fromLeft = direction == .leftToRight
        var sourceRevision = srcNode.revision
        var targetRevision = dstNode.revision
        func differenceEntry(_ detail: String, bytes: Int64, isDir: Bool = false,
                             overwritesNewerFile: Bool = false,
                             leftBytes: Int64? = nil, rightBytes: Int64? = nil) -> SyncEntry {
            var entry = SyncEntry(
                relativePath: rel,
                action: asConflict ? .conflict : .replace,
                isDirectory: isDir,
                byteCount: bytes,
                detail: detail,
                isSelected: !asConflict,
                leftItem: fromLeft ? sourceRevision : targetRevision,
                rightItem: fromLeft ? targetRevision : sourceRevision,
                direction: direction,
                leftByteCount: leftBytes,
                rightByteCount: rightBytes
            )
            // A replacement that would remove a destination FOLDER (type change)
            // is never preselected: folder protection (METHODOLOGY §8.2, ADR 0003).
            if entry.replacesDestinationFolder { entry.isSelected = false }
            // Nor one that would overwrite a newer destination file: the F5
            // merge asks first there (ADR 0020). "All" still ticks it.
            if overwritesNewerFile { entry.isSelected = false }
            return entry
        }

        if srcNode.kind != dstNode.kind {
            // Read the destination folder first: an unreadable or special entry in it
            // excludes the pair (warning) before a replace that removes it is planned.
            let reverse: TreePurpose = asConflict ? .copy(targetSensitive: naming.source) : .inspect
            let srcBytes: Int64, dstBytes: Int64
            (dstBytes, targetRevision) = try inspect(dstNode, for: reverse)
            (srcBytes, sourceRevision) = try inspect(srcNode, for: .copy(targetSensitive: naming.target))
            return differenceEntry(
                String(localized: "Type differs"),
                bytes: srcBytes,
                isDir: srcNode.kind == .directory,
                leftBytes: fromLeft ? srcBytes : dstBytes,
                rightBytes: fromLeft ? dstBytes : srcBytes
            )
        }
        let contentNote = try await contentDifference(source: srcNode, target: dstNode, rel: rel, mode: mode,
                                                      asConflict: asConflict, direction: direction,
                                                      progressNote: progressNote)
        let srcBytes = srcNode.kind == .file ? srcNode.size : 0
        let dstBytes = dstNode.kind == .file ? dstNode.size : 0
        let leftBytes = fromLeft ? srcBytes : dstBytes
        let rightBytes = fromLeft ? dstBytes : srcBytes
        // One way, a file pair whose destination is the newer side by more than
        // the date tolerance — the same rule as the merge's newer-file question.
        let overwritesNewer = !asConflict && srcNode.kind == .file && dstNode.kind == .file
            && FileOperationService.isNewer(dstNode.modificationDate, than: srcNode.modificationDate)
        guard let mateName = caseOnlyMateName else {
            return contentNote.map {
                differenceEntry($0, bytes: srcBytes, overwritesNewerFile: overwritesNewer,
                                leftBytes: leftBytes, rightBytes: rightBytes)
            }
        }
        // The spelling differs. One way: one replace entry that adopts the source
        // spelling, even with identical content, so the sync aligns the names.
        // Two ways there is no source spelling to adopt: the same content counts
        // as identical. A conflict over the spelling alone would come back after
        // every run from right to left, which keeps the left spelling, and each
        // run would move one more version to the Trash.
        if asConflict && contentNote == nil { return nil }
        // Different content, two ways: a conflict. Either direction ends in the
        // same content, so the next scan finds the pair identical.
        // The content is compared as for any pair, so a newer
        // destination is still noted after the spelling note.
        let spellingNote = String(localized: "Spelling differs (“\(mateName)”)")
        // Same bytes, but the replacement still trashes the newer destination
        // file: the note says so, and the entry starts unticked as well.
        let newerNote = overwritesNewer ? String(localized: " · destination is newer") : ""
        return differenceEntry(contentNote.map { spellingNote + " · " + $0 } ?? spellingNote + newerNote, bytes: srcBytes,
                               overwritesNewerFile: overwritesNewer,
                               leftBytes: leftBytes, rightBytes: rightBytes)
    }

    /// Returns the content note for a pair of two files or two links, or `nil` if the pair counts as identical.
    ///
    /// Links compare their targets. Files compare the size first; at the same
    /// size deep mode decides by hash alone, quick mode by the modification date
    /// (ADR 0019). A file note also names the newer side (`newerSideNote`); one
    /// way, a replacement over the newer file starts unticked (ADR 0020).
    ///
    /// - Throws: `CancellationError` when the task is cancelled; in deep mode the
    ///   error of opening or reading a file while hashing it.
    private static func contentDifference(
        source srcNode: Node,
        target dstNode: Node,
        rel: String,
        mode: SyncCompareMode,
        asConflict: Bool,
        direction: SyncDirection,
        progressNote: (@MainActor @Sendable (String) -> Void)?
    ) async throws -> String? {
        if srcNode.kind == .symlink {
            let sDest = try POSIXFileSystem.linkTargetBytes(at: srcNode.url)
            let dDest = try POSIXFileSystem.linkTargetBytes(at: dstNode.url)
            return sDest == dDest ? nil : String(localized: "Symlink target differs")
        }
        func withNewerSideNote(_ detail: String) -> String {
            guard let sourceDate = srcNode.modificationDate, let destinationDate = dstNode.modificationDate else {
                return detail
            }
            return detail + newerSideNote(source: sourceDate, destination: destinationDate,
                                          bothWays: asConflict, direction: direction)
        }
        if srcNode.size != dstNode.size {
            return withNewerSideNote(String(localized: "Size differs"))
        }
        if mode == .deep {
            // Same size: the hash alone decides, whatever the dates say.
            await progressNote?(String(localized: "Checking content … \(rel)"))
            let srcHash = try await sha256(of: srcNode.url)
            let dstHash = try await sha256(of: dstNode.url)
            return srcHash == dstHash ? nil : withNewerSideNote(String(localized: "Content differs"))
        }
        // Quick mode, same size: the modification date decides (ADR 0019).
        if UnchangedFileCheck.isUnchanged(sourceSize: srcNode.size, sourceDate: srcNode.modificationDate,
                                          destinationSize: dstNode.size, destinationDate: dstNode.modificationDate) {
            return nil
        }
        return withNewerSideNote(String(localized: "Modified date differs"))
    }

    /// Returns the note that names the newer side of a file pair, or "" when there is nothing to say.
    ///
    /// One way, the note is " · destination is newer" when the replacement would
    /// overwrite the newer file. Two ways, no destination is chosen yet, so the note
    /// names the newer side: " · left is newer" or " · right is newer". Dates within
    /// the tolerance of the merge's newer-file question
    /// (``FileOperationService/isNewer(_:than:)``) give "".
    ///
    /// - Parameters:
    ///   - source: Modification date of the scan's source file.
    ///   - destination: Modification date of the scan's destination file.
    ///   - bothWays: Whether the scan runs both ways.
    ///   - direction: The scan direction; it maps source and destination to left and right.
    static func newerSideNote(source: Date, destination: Date, bothWays: Bool, direction: SyncDirection) -> String {
        let destinationIsNewer = FileOperationService.isNewer(destination, than: source)
        guard bothWays else { return destinationIsNewer ? String(localized: " · destination is newer") : "" }
        let sourceIsNewer = FileOperationService.isNewer(source, than: destination)
        guard sourceIsNewer || destinationIsNewer else { return "" }
        let leftIsNewer = direction == .leftToRight ? sourceIsNewer : destinationIsNewer
        return leftIsNewer ? String(localized: " · left is newer") : String(localized: " · right is newer")
    }

    private static func destinationOnlyEntry(
        for node: Node, at relativePath: String, direction: SyncDirection, bidirectional: Bool, reverseTargetSensitive: Bool?
    ) throws -> SyncEntry {
        try rejectSpecialFile(node)
        if bidirectional {
            return try copyNewEntry(for: node, at: relativePath, direction: direction.opposite, targetSensitive: reverseTargetSensitive)
        }
        // Read the folder first: an unreadable or special entry in it excludes the
        // folder (warning) instead of planning its deletion.
        let item = try inspect(node)
        // The node exists only on the destination side of `direction`.
        let rightIsDestination = direction == .leftToRight
        return SyncEntry(relativePath: relativePath, action: .deleteExtra,
                         isDirectory: node.kind == .directory, byteCount: 0,
                         detail: String(localized: "only in destination"), isSelected: false,
                         leftItem: rightIsDestination ? nil : item.revision,
                         rightItem: rightIsDestination ? item.revision : nil,
                         direction: direction)
    }

    /// Maps the scope to the scan's primary/secondary root and the primary direction.
    private static func resolveRoots(
        scope: SyncScope, left: URL, right: URL
    ) -> (primary: URL, secondary: URL, direction: SyncDirection) {
        switch scope {
        case .oneWay(let direction):
            return (direction == .leftToRight ? left : right,
                    direction == .leftToRight ? right : left,
                    direction)
        case .both:
            return (left, right, .leftToRight)
        }
    }

    /// Builds the synchronization plan.
    ///
    /// - One way (`scope == .oneWay`): `copyNew` and `replace` in the direction, and
    ///   `deleteExtra` for destination-only entries. The planner always plans them
    ///   deselected; the sheet hides them behind a toggle.
    /// - Two ways (`scope == .both`): `copyNew` toward the side that lacks an entry,
    ///   deselected `conflict` entries for differences, no `deleteExtra` (see
    ///   ``SyncScope``).
    ///
    /// Read errors in subtrees do not abort the scan: the affected subtree is
    /// excluded completely and listed as a warning. Only an error at the root level
    /// throws. `includeSubdirectories: false` compares only the top level: shared
    /// folders are neither entered nor touched.
    ///
    /// - Parameters:
    ///   - left: The folder of the left panel.
    ///   - right: The folder of the right panel.
    ///   - scope: One direction or both directions.
    ///   - mode: Quick (kind, size, modification date) or deep (SHA-256 decides same-size files).
    ///   - includeSubdirectories: Whether shared subfolders are compared recursively.
    ///   - caseSensitiveNames: Whether a name that differs only in case is left out
    ///     with a warning; `nil` asks the volumes of both folders. Tests pass a value.
    ///   - progressNote: Optional status text callback, called on the MainActor.
    /// - Returns: The plan; every entry carries the root snapshot taken at scan start.
    /// - Throws: `CancellationError` when the task is cancelled. The error of
    ///   ``SyncRootSnapshot`` if a root cannot be captured, and `FileOperationError` if
    ///   a root changed during the scan. Read errors of a root folder itself are rethrown.
    static func makePlan(
        left: URL,
        right: URL,
        scope: SyncScope,
        mode: SyncCompareMode,
        includeSubdirectories: Bool = true,
        caseSensitiveNames: Bool? = nil,
        progressNote: (@MainActor @Sendable (String) -> Void)? = nil
    ) async throws -> SyncPlan {
        // The diff always runs from primary to secondary. One way, the primary
        // root is the source of the chosen direction. Two ways, it is the left
        // root, and the reverse direction comes from the secondary-only branch.
        let roots = try SyncRootSnapshot(left: left, right: right)
        let (primary, secondary, primaryDirection) = Self.resolveRoots(scope: scope, left: roots.left.url, right: roots.right.url)
        let bidirectional = scope == .both
        var entries: [SyncEntry] = []
        var identical = 0
        var warnings: [String] = []
        var skippedDirs = 0
        var visited = 0

        func note() async {
            visited += 1
            if visited % 50 == 0 {
                let count = visited
                await progressNote?(String(localized: "Comparing … \(count) entries checked"))
            }
        }

        // An entry that cannot be built (unreadable or special subtree) goes to the
        // warnings and does not abort the scan; a CancellationError still propagates.
        func appendTolerant(_ rel: String, parents: SyncParentPair, _ make: () throws -> SyncEntry) throws {
            do {
                var entry = try make()
                entry.parents = parents
                entries.append(entry)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                warnings.append("\(rel): \(error.localizedDescription)")
            }
        }

        func diff(relPrefix: String, srcDir: URL, dstDir: URL) async throws {
            try Task.checkCancellation()
            var src: [String: Node], dst: [String: Node]
            let parents: SyncParentPair
            do {
                parents = try primaryDirection == .leftToRight
                    ? SyncParentPair(left: srcDir, right: dstDir)
                    : SyncParentPair(left: dstDir, right: srcDir)
                src = try list(srcDir)
                dst = try list(dstDir)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard !relPrefix.isEmpty else { throw error }
                // An unreadable subtree yields no actions (see SyncPlan), only a
                // warning.
                warnings.append("\(relPrefix): \(error.localizedDescription)")
                return
            }
            let srcRule = caseSensitiveNames ?? VolumeNameRules.caseSensitive(at: srcDir)
            let dstRule = caseSensitiveNames ?? VolumeNameRules.caseSensitive(at: dstDir)
            let excluded = syncNameExclusions(source: Set(src.keys), target: Set(dst.keys),
                                              sourceSensitive: srcRule, targetSensitive: dstRule, prefix: relPrefix)
            for name in excluded.names { src.removeValue(forKey: name); dst.removeValue(forKey: name) }
            warnings += excluded.warnings

            let dstByFolded = foldedNames(in: dst, when: srcRule == false && dstRule == false)
            /// Destination names matched to a source name by case folding; they must
            /// not count as destination-only below.
            var caseMatchedDstNames: Set<String> = []

            for name in Self.orderedNames(src) {
                try Task.checkCancellation()
                await note()
                let srcNode = src[name]!
                let rel = relPrefix + name

                // Exact match first; otherwise case-insensitive partner.
                var mate = dst[name]
                var caseOnlyMateName: String?
                if mate == nil, let folded = dstByFolded[VolumeNameRules.folded(name)] {
                    mate = dst[folded]
                    caseOnlyMateName = folded
                    caseMatchedDstNames.insert(folded)
                }

                guard let dstNode = mate else {
                    try appendTolerant(rel, parents: parents) {
                        try Self.copyNewEntry(for: srcNode, at: rel, direction: primaryDirection, targetSensitive: dstRule)
                    }
                    continue
                }

                if srcNode.kind == .directory && dstNode.kind == .directory {
                    if includeSubdirectories {
                        // Two folders: recurse, even when their names differ only in
                        // case. The contents are synced; the folder keeps the
                        // destination's spelling.
                        try await diff(relPrefix: rel + "/", srcDir: srcNode.url, dstDir: dstNode.url)
                    } else {
                        // Without subdirectories: neither enter nor touch the
                        // shared folder; only count it for the summary.
                        skippedDirs += 1
                    }
                    continue
                }

                do {
                    if var pairEntry = try await Self.comparePair(
                        source: srcNode, target: dstNode, rel: rel,
                        caseOnlyMateName: caseOnlyMateName, naming: (srcRule, dstRule),
                        mode: mode, asConflict: bidirectional,
                        direction: primaryDirection,
                        progressNote: progressNote
                    ) {
                        pairEntry.parents = parents
                        entries.append(pairEntry)
                    } else {
                        identical += 1
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // An unreadable or special pair (hash or tree scan failed):
                    // exclude it and warn instead of failing the plan.
                    warnings.append("\(rel): \(error.localizedDescription)")
                }
            }

            for name in Self.orderedNames(dst) {
                guard src[name] == nil, !caseMatchedDstNames.contains(name) else { continue }
                try Task.checkCancellation()
                await note()
                let dstNode = dst[name]!
                try appendTolerant(relPrefix + name, parents: parents) {
                    try Self.destinationOnlyEntry(for: dstNode, at: relPrefix + name,
                                                  direction: primaryDirection, bidirectional: bidirectional,
                                                  reverseTargetSensitive: srcRule)
                }
            }
        }

        try await diff(relPrefix: "", srcDir: primary, dstDir: secondary)
        try roots.validate(left: left, right: right)
        for index in entries.indices { entries[index].rootSnapshot = roots }
        return SyncPlan(
            entries: entries,
            identicalCount: identical,
            readWarnings: warnings,
            skippedDirectoryCount: skippedDirs
        )
    }

    /// Drops whole ambiguous groups on mixed or unknown volumes. On two sensitive
    /// volumes exact partners belong together, and an unmatched sibling with
    /// no unmatched partner is a genuinely one-sided entry.
    static func syncNameExclusions(source: Set<String>, target: Set<String>,
                                   sourceSensitive: Bool?, targetSensitive: Bool?,
                                   prefix: String) -> (names: Set<String>, warnings: [String]) {
        let left = Dictionary(grouping: source, by: VolumeNameRules.folded)
        let right = Dictionary(grouping: target, by: VolumeNameRules.folded)
        var excluded: Set<String> = []
        var warnings: [String] = []
        for key in Set(left.keys).union(right.keys).sorted() {
            let src = Set(left[key] ?? []), dst = Set(right[key] ?? [])
            let group: Set<String>
            if (src.count > 1 || dst.count > 1) && !(sourceSensitive == true && targetSensitive == true) {
                group = src.union(dst)
            } else {
                if sourceSensitive == false && targetSensitive == false { continue }
                let srcOnly = src.subtracting(dst), dstOnly = dst.subtracting(src)
                guard !srcOnly.isEmpty, !dstOnly.isEmpty else { continue }
                group = srcOnly.union(dstOnly)
                if srcOnly.count == 1, dstOnly.count == 1, let name = srcOnly.first, let other = dstOnly.first {
                    // swiftlint:disable:next line_length
                    warnings.append("\(prefix + name): " + String(localized: "The other side spells this name “\(other)”. The two spellings cannot be matched safely; rename one side first."))
                    excluded.formUnion(group)
                    continue
                }
            }
            excluded.formUnion(group)
            let list = group.sorted().map { prefix + $0 }.joined(separator: ", ")
            warnings.append(String(localized: "These names cannot be matched safely and were left out of synchronization: \(list)."))
        }
        return (excluded, warnings)
    }

    // MARK: Execute

    private static func sibling(of url: URL, prefix: String) -> URL {
        let token = UUID().uuidString.prefix(siblingTokenLength)
        // Keep the combined name within NAME_MAX (255 bytes).
        let head = ".\(prefix)-\(token)-"
        let budget = max(0, 255 - head.utf8.count)
        let tail = FileOperationService.truncateToUTF8Bytes(url.lastPathComponent, budget)
        return url.deletingLastPathComponent().appendingPathComponent(head + tail)
    }

    /// Fold only when both directories address either spelling identically.
    private static func foldedNames(in nodes: [String: Node], when enabled: Bool) -> [String: String] {
        guard enabled else { return [:] }
        var result: [String: String] = [:]
        for name in nodes.keys { result[VolumeNameRules.folded(name)] = name }
        return result
    }

    /// Orders the names of one folder level as the panels do.
    ///
    /// Folders come first, then Finder order (case-insensitive, numbers by value),
    /// not code-point order with capitals first.
    private static func orderedNames(_ nodes: [String: Node]) -> [String] {
        nodes.keys.sorted { lhs, rhs in
            let lhsDir = nodes[lhs]?.kind == .directory, rhsDir = nodes[rhs]?.kind == .directory
            if lhsDir != rhsDir { return lhsDir }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    /// Executes the given plan entries; the caller passes only the selected ones.
    ///
    /// Each entry carries its direction; its source and destination come from the
    /// entry's root snapshot. A selected `conflict` runs as a replace in the chosen
    /// direction.
    ///
    /// Data-loss protection:
    /// - `copyNew`, `replace` and `conflict` first copy to a temp sibling in the
    ///   destination folder and then publish it with an exclusive rename under the
    ///   source's own name bytes (``POSIXFileSystem/publishStaged(_:in:as:rename:)``).
    ///   So no partial tree appears at the final name, no entry created meanwhile is
    ///   replaced, and a Finder lock or "deny delete" ACL the copy took over is
    ///   lifted for the rename and put back. A temp copy that is not published is
    ///   removed, lock or not.
    /// - A replace moves the old destination to a backup sibling before publishing.
    ///   If the publish fails, the backup gets its own name back. If that rename
    ///   fails too, the old version stays as a hidden `.sync-backup-…` sibling,
    ///   and the entry's failure names it. Only after a
    ///   successful publish does the backup go to the Trash. The old version always
    ///   exists on disk, under its own name or as the backup sibling.
    /// - Revalidate both sides of each preview entry before applying it, including
    ///   the children of whole folders and the absent side of a mirror deletion.
    /// - `deleteExtra` goes through the `trash` closure (default: the Trash, never a
    ///   hard delete; injectable for tests).
    ///
    /// Errors on individual entries are collected, the rest run.
    ///
    /// - Parameters:
    ///   - entries: The entries to apply, each with its direction and root snapshot.
    ///   - left: The folder of the left panel.
    ///   - right: The folder of the right panel.
    ///   - trash: Moves an item to the Trash; injectable for tests.
    ///   - stagingIO: Copies to and removes this executor's temporary staging paths.
    ///   - progress: Optional callback with done count, total count, bytes done and the current path.
    /// - Returns: Applied entries and recovery notes, including a partial result
    ///   on cancellation when there is progress or a recovery path to report.
    /// - Throws: `FileOperationError` if `SyncGuard` rejects the folder pair;
    ///   `CancellationError` on cancellation with no progress or recovery notes. Other errors are
    ///   reported per entry in the result.
    static func execute(
        entries: [SyncEntry],
        left: URL,
        right: URL,
        trash: @escaping (URL) throws -> Void = { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        },
        stagingIO: StagingIO = StagingIO(),
        progress: (@MainActor @Sendable (_ done: Int, _ total: Int, _ bytesDone: Int64, _ current: String) -> Void)? = nil
    ) async throws -> SyncRunResult {
        if let message = SyncGuard.validate(source: left, destination: right) {
            throw FileOperationError(message: message)
        }
        // Publish under the source's stored name bytes; FileManager would write
        // decomposed (NFD) names.
        let names = StoredNameCache()
        var failures: [(String, String)] = []
        var done = 0
        var bytesDone: Int64 = 0
        let total = entries.count

        for entry in entries {
            // Only this entry's temp, never a published destination or previous backup.
            var staging: URL?
            do {
                try Task.checkCancellation()
                await progress?(done, total, bytesDone, entry.relativePath)
                try Task.checkCancellation()
                let run = try EntryRun(entry, left: left, right: right)
                switch entry.action {
                case .copyNew, .replace, .conflict:
                    let temp = sibling(of: run.dstURL, prefix: "sync-tmp")
                    staging = temp
                    let notes = try entry.action == .copyNew
                        ? copyNew(run, staging: temp, names: names, copy: stagingIO.copy)
                        : replace(run, staging: temp, names: names, trash: trash, copy: stagingIO.copy)
                    failures += notes.map { (entry.relativePath, $0) }
                case .deleteExtra:
                    try run.revalidate()
                    try trash(run.dstURL)
                }
                done += 1
                bytesDone += entry.byteCount
            } catch is CancellationError {
                if let staging, let leftover = stagingIO.remove(staging) {
                    failures.append((entry.relativePath, leftover))
                }
                guard done > 0 || !failures.isEmpty else { throw CancellationError() }
                return SyncRunResult(doneCount: done, failures: failures, wasCancelled: true)
            } catch {
                if let staging, let leftover = stagingIO.remove(staging) {
                    failures.append((entry.relativePath, leftover))
                }
                failures.append((entry.relativePath, error.localizedDescription))
                if Task.isCancelled { return SyncRunResult(doneCount: done, failures: failures, wasCancelled: true) }
            }
        }

        await progress?(done, total, bytesDone, "")
        return SyncRunResult(doneCount: done, failures: failures)
    }

    /// One entry's run: its roots and URLs, validated once, shared by its steps.
    private struct EntryRun {
        let entry: SyncEntry
        let roots: SyncRootSnapshot
        let left: URL
        let right: URL
        let srcURL: URL
        let dstURL: URL
        let sourceRoot: URL
        let targetRoot: URL

        /// Validates the entry's roots and both folder chains as the scan saw them.
        ///
        /// - Throws: `CocoaError(.fileReadUnknown)` for an entry without a root snapshot;
        ///   `FileOperationError` if a root or a folder chain changed since the scan or
        ///   the path is invalid; the error of reading a parent folder's attributes.
        init(_ entry: SyncEntry, left: URL, right: URL) throws {
            guard let roots = entry.rootSnapshot else { throw CocoaError(.fileReadUnknown) }
            try roots.validate(left: left, right: right)
            sourceRoot = entry.direction == .leftToRight ? roots.left.url : roots.right.url
            let target = entry.direction == .leftToRight ? roots.right.url : roots.left.url
            self.entry = entry
            self.roots = roots
            self.left = left
            self.right = right
            srcURL = sourceRoot.appendingPathComponent(entry.relativePath)
            dstURL = target.appendingPathComponent(entry.relativePath)
            targetRoot = target
            try revalidate(recursive: false)
            // Validate the entire source tree before copying even a single unreviewed
            // descendant onto another volume. Preserve the more specific collision error.
            if entry.scannedSourceKind == .directory {
                let rule = VolumeNameRules.caseSensitive(at: dstURL.deletingLastPathComponent())
                let node = Node(url: srcURL, revision: try SyncItemRevision(at: srcURL))
                let expected = entry.direction == .leftToRight ? entry.leftItem : entry.rightItem
                guard try DirectorySynchronizer.inspect(node, for: .copy(targetSensitive: rule)).revision == expected else {
                    throw changedFolder
                }
                try Task.checkCancellation()
            }
        }

        /// Recheck both paths before copying and immediately before publishing or trashing.
        /// Resolve the direction here so a conflict selected in reverse protects the left item.
        func revalidate(recursive: Bool = true) throws {
            try Task.checkCancellation()
            try roots.validate(left: left, right: right)
            try DirectorySynchronizer.validateHierarchy(relativePath: entry.relativePath, root: sourceRoot)
            try DirectorySynchronizer.validateHierarchy(relativePath: entry.relativePath, root: targetRoot)
            let fromLeft = entry.direction == .leftToRight
            let srcParent = srcURL.deletingLastPathComponent()
            let dstParent = dstURL.deletingLastPathComponent()
            let parents = try SyncParentPair(left: fromLeft ? srcParent : dstParent, right: fromLeft ? dstParent : srcParent)
            guard parents == entry.parents else { throw changedFolder }
            let source = fromLeft ? entry.leftItem : entry.rightItem
            let target = fromLeft ? entry.rightItem : entry.leftItem
            try validate(source, at: srcURL, recursive: recursive)
            try validate(target, at: dstURL, recursive: recursive)
            if recursive && (source?.metadata.kind == .directory || target?.metadata.kind == .directory) {
                // A long walk can outlast the other side's initial check, including
                // the absence of a counterpart before a mirror deletion.
                try revalidate(recursive: false)
            }
            try Task.checkCancellation()
        }

        /// Localize a confirmed source read denial only at the copy step, never for publishing or trashing.
        func stage(to staging: URL, copy: (URL, URL) throws -> Void) throws {
            do { try copy(srcURL, staging) } catch { throw entry.copyError(error, source: srcURL) }
        }

        private var changedFolder: FileOperationError {
            FileOperationError(message: String(localized:
                "Folder changed since comparison: \(entry.relativePath). Compare again before synchronizing."))
        }

        private func validate(_ expected: SyncItemRevision?, at url: URL, recursive: Bool) throws {
            if let expected {
                if try expected.matches(url, recursive: recursive) { return }
                if expected.metadata.kind == .directory || (try? SyncItemRevision.Metadata(at: url).kind) == .directory {
                    throw changedFolder
                }
            } else if POSIXFileSystem.isConfirmedAbsent(url) {
                return
            }
            throw FileOperationError(message: String(localized:
                "Item changed since comparison: \(entry.relativePath). Compare again before synchronizing."))
        }
    }

    /// Applies a `copyNew`: copies into the temp sibling `staging` and publishes it under the source's own name.
    ///
    /// The publish is exclusive, so an entry created meanwhile is never replaced.
    ///
    /// - Returns: Notes for the failure list of an entry that still succeeded.
    /// - Throws: The error of the copy (including
    ///   `removeOwnArtifacts(inCopy:)`); `CancellationError` or `FileOperationError`
    ///   from `revalidate()`; a `POSIXFileSystemError` if the publish fails, e.g.
    ///   because the name was taken meanwhile.
    private static func copyNew(_ run: EntryRun, staging: URL, names: StoredNameCache, copy: (URL, URL) throws -> Void) throws -> [String] {
        let parent = run.dstURL.deletingLastPathComponent()
        try run.stage(to: staging, copy: copy)
        let name = names.storedName(of: run.srcURL)
        try run.revalidate()
        let restored = try POSIXFileSystem.publishStaged(staging, in: parent, as: name)
        return restored ? [] : [unrestoredProtectionNote]
    }

    /// Applies a `replace` or a chosen `conflict`: copies into `staging` and swaps the copy in.
    ///
    /// It moves the old destination aside, publishes the copy under the source's own
    /// name and trashes the old version under its own name. A failed publish gives
    /// the old version its name back; if that fails too, the error names the
    /// backup sibling (see `execute`).
    ///
    /// - Returns: Notes for the failure list of an entry that still succeeded.
    /// - Throws: The error of the copy (including `removeOwnArtifacts(inCopy:)`);
    ///   `CancellationError` or `FileOperationError` from `revalidate()` and the kind
    ///   check; the error of moving the old version aside; a `POSIXFileSystemError`
    ///   if the publish fails, or a `FileOperationError` naming the backup sibling
    ///   if the old version could not get its name back either.
    private static func replace(_ run: EntryRun, staging: URL, names: StoredNameCache,
                                trash: (URL) throws -> Void, copy: (URL, URL) throws -> Void) throws -> [String] {
        let fm = FileManager.default
        let parent = run.dstURL.deletingLastPathComponent()
        let backupURL = sibling(of: run.dstURL, prefix: "sync-backup")
        try run.stage(to: staging, copy: copy)
        // Resolve stored spellings before the final check. Enumerating a large parent
        // directory must not delay the move after we have validated its contents.
        let oldName = StoredNameCache().storedNameIgnoringCase(of: run.dstURL)
        let newName = names.storedName(of: run.srcURL)
        try run.revalidate()
        try fm.moveItem(at: run.dstURL, to: backupURL)
        let restored: Bool
        do {
            restored = try POSIXFileSystem.publishStaged(staging, in: parent, as: newName)
        } catch let publishError {
            // The publish failed: give the old destination its own name back.
            do {
                try POSIXFileSystem.rename(backupURL, toParent: parent, name: oldName)
            } catch {
                // Neither published nor rolled back: the old version exists
                // only under the hidden backup name.
                throw FileOperationError(message: publishError.localizedDescription + "\n"
                    + String(localized: "The old destination is preserved at “\(backupURL.path)”."))
            }
            throw publishError
        }
        var notes = restored ? [] : [unrestoredProtectionNote]
        do {
            // Trash it under its real name, not under the hidden backup name, which
            // the Finder would not show in the Trash.
            try FileOperationService.trashUnderOriginalName(
                backupURL, originalName: oldName, fileManager: fm, rename: POSIXFileSystem.rename, trash: trash)
        } catch {
            // The new version is in place; only report the leftover backup sibling.
            // swiftlint:disable:next line_length
            notes.append(String(localized: "Synchronized, but the old version still remains alongside as “\(backupURL.lastPathComponent)” (Trash not reachable: \(error.localizedDescription))"))
        }
        return notes
    }

    /// The note for an entry that was synchronized but whose lock or delete
    /// denial could not be put back on the copy.
    private static var unrestoredProtectionNote: String {
        String(localized: "Synchronized, but its protection (lock, access rule) could not be restored")
    }

    /// Removes this executor's own temp copy, also when it carries a lock or delete denials taken over from the source.
    ///
    /// `removeItem` alone refuses such a copy and would leave a hidden, locked
    /// `.sync-tmp-…` behind. Only for the executor's own temp siblings.
    ///
    /// - Returns: A note naming a copy that still could not be removed; `nil`
    ///   when it is gone or was never created (or was published meanwhile).
    private static func removeStagedCopy(_ url: URL) -> String? {
        let fm = FileManager.default
        // Only ENOENT/ENOTDIR count as gone, as in the copy engine: a copy that
        // cannot be checked is reported, not assumed away.
        guard !POSIXFileSystem.isConfirmedAbsent(url) else { return nil }
        if (try? fm.removeItem(at: url)) != nil { return nil }
        POSIXFileSystem.makeRemovable(url)
        do {
            try fm.removeItem(at: url)
            return nil
        } catch {
            guard !POSIXFileSystem.isConfirmedAbsent(url) else { return nil }
            return String(localized:
                "An incomplete copy could not be removed and remains as “\(url.path)”: \(error.localizedDescription)")
        }
    }

    /// Copies `source` to this executor's temp sibling `copy`, without the app's own
    /// staging and backup entries inside it.
    ///
    /// The scan never offers such entries (``isOwnArtifact(named:)``), but a folder
    /// copied as a whole would take a kept backup along to the other side.
    ///
    /// - Throws: The error of `FileManager.copyItem(at:to:)` or of
    ///   `removeOwnArtifacts(inCopy:)`.
    private static func copyLeavingOwnArtifactsOut(_ source: URL, to copy: URL) throws {
        let manager = FileManager.default
        let folder = try manager.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeDirectory
        try manager.copyItem(at: source, to: copy)
        try removeOwnArtifacts(inCopy: copy)
        if folder { try verifyStagedNames(source: source, copy: copy) }
    }

    /// Do not publish a staging tree whose directory entries differ from the source,
    /// even when the destination's actual naming rules differ from Foundation's fold.
    /// Uses lstat-style kinds from `list` and never follows a link into another tree.
    private static func verifyStagedNames(source: URL, copy: URL) throws {
        try Task.checkCancellation()
        let from = try list(source), staged = try list(copy)
        guard from.mapValues(\.kind) == staged.mapValues(\.kind) else {
            throw FileOperationError(message: String(localized:
                "Folder changed since comparison: \(source.lastPathComponent). Compare again before synchronizing."))
        }
        for (name, child) in from where child.kind == .directory {
            if let stagedChild = staged[name] { try verifyStagedNames(source: child.url, copy: stagedChild.url) }
        }
    }

    /// Removes the app's own staging and backup entries inside the folder `copy`, this executor's temp copy only.
    ///
    /// Links are not followed. A copy whose kind or contents cannot be read fails
    /// the entry instead of being skipped, because it could hold such an entry; so
    /// does a failed removal.
    ///
    /// - Throws: The error of reading `copy`'s attributes; `CocoaError(.fileReadUnknown)`
    ///   if its kind is unknown or it cannot be enumerated; the first enumeration
    ///   error; the error of a removal.
    static func removeOwnArtifacts(inCopy copy: URL) throws {
        let fm = FileManager.default
        guard let kind = try fm.attributesOfItem(atPath: copy.path)[.type] as? FileAttributeType else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: copy.path])
        }
        guard kind == .typeDirectory else { return }
        var readError: Error?
        let entries = fm.enumerator(at: copy, includingPropertiesForKeys: [.isDirectoryKey], options: [],
                                    errorHandler: { _, error in readError = error; return false })
        guard let entries else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: copy.path]) }
        for case let url as URL in entries where isOwnArtifact(named: url.lastPathComponent) {
            // `skipDescendants()` acts on the next folder the enumerator enters.
            // After a file or a link it would skip an unrelated folder (see
            // the matching-link note in `DirectoryLister`).
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                entries.skipDescendants()
            }
            POSIXFileSystem.makeRemovable(url)
            try fm.removeItem(at: url)
        }
        if let readError { throw readError }
    }

    /// Checks that every folder on the entry's path below `root` is still a folder, not a link or a file.
    ///
    /// The scan never descends through links, and the plan may have been previewed
    /// for minutes. The final entry may itself be a link: copying or trashing that
    /// link is safe. A missing parent invalidates the plan as well.
    ///
    /// - Throws: `FileOperationError` for an invalid relative path or a parent that
    ///   is no longer a folder, or the error of reading a parent's attributes.
    private static func validateHierarchy(relativePath: String, root: URL) throws {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard root.isFileURL, !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw FileOperationError(message: String(localized: "Invalid synchronization path: \(relativePath)"))
        }
        var ancestor = root
        for component in components.dropLast() {
            ancestor.appendPathComponent(String(component))
            let attributes = try FileManager.default.attributesOfItem(atPath: ancestor.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw FileOperationError(message: String(localized:
                    "Folder changed since comparison: \(relativePath). Compare again before synchronizing."))
            }
        }
    }

    // MARK: Hash

    /// Hashes a file chunk by chunk in a detached task, as `DirectoryComparator` does.
    ///
    /// A detached task does not inherit the caller's cancellation, so
    /// `withTaskCancellationHandler` forwards it.
    ///
    /// - Throws: `CancellationError` when the task is cancelled; the error of opening
    ///   or reading the file.
    private static func sha256(of url: URL) async throws -> Data {
        let task = Task.detached(priority: .userInitiated) { () throws -> Data in
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                try Task.checkCancellation()
                let chunk = try handle.read(upToCount: hashChunkSize) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            return Data(hasher.finalize())
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
